package billing

import "base:runtime"
import "core:strings"
import "core:sync"
import "core:time"
import domain "odin_test:hub/domain"
import platform "odin_test:hub/platform"
import budget "odin_test:lib/budget"

ENTITLEMENTS_TTL_SECONDS :: 30
// Budget accounts ask once per owner per TTL (budgets Q0 12.3: raised from 256).
ENTITLEMENTS_CACHE_CAPACITY :: 4096

// One fill serves both the six fixed entitlements and the budget quota rows,
// so a quota change obeys the same rules: within 30 s, at once after a webhook,
// never past a past_due grace deadline. All strings are heap-owned.
Entitlement_Cache_Entry :: struct {
	entitlements: domain.User_Entitlements,
	plan_label: string,
	loaded_at: i64,
	expires_at: i64,
	// The fill ran with plan limits enabled (entitlements and label are valid).
	plan_limits: bool,
	quotas: []domain.Quota_Row,
	quotas_loaded: bool,
}

// Enforcement is independent of checkout readiness. Partial Paddle setup still
// enables limits; an explicit operator override always wins. The default sandbox
// environment and grace duration alone do not count as a Paddle integration.
plan_limits_enabled :: proc(config: Config) -> bool {
	if enforce, explicit := config.enforce_plan_limits.?; explicit do return enforce
	return config.api_key != "" || config.client_token != "" ||
		config.webhook_secret != "" || config.hobbyist_price_id != ""
}

// Serialize fills and invalidations so an in-flight read cannot repopulate an
// obsolete entry after a webhook or an application override invalidates it.
// A hit touches no repository; a miss runs read-only queries. Keys use the heap,
// never request arenas.
effective_entitlements :: proc(service: ^Service, user_id: string) -> (domain.User_Entitlements, domain.Domain_Error) {
	parameters, _, err := effective_entitlements_with_label(service, user_id)
	return parameters, err
}

// Return a request-owned label, so concurrent webhook invalidation cannot free it.
effective_entitlements_with_label :: proc(service: ^Service, user_id: string) -> (domain.User_Entitlements, string, domain.Domain_Error) {
	if service == nil do return domain.unlimited_entitlements(), "Current", {}
	if !plan_limits_enabled(service.config) do return domain.unlimited_entitlements(), "Current", {}
	sync.mutex_lock(&service.entitlements_mutex)
	defer sync.mutex_unlock(&service.entitlements_mutex)
	entry, _, err := entitlements_entry_locked(service, user_id)
	if err.code != .None do return {}, "", err
	return entry.entitlements, strings.clone(entry.plan_label, context.temp_allocator), {}
}

// effective_quotas returns the budget quota rows for user_id (temp-allocated),
// the effective plan label ("" when plan limits are off: there is no plan to
// upgrade) and how long the answer stays valid. Plan rows apply only with plan
// limits enabled; overrides and '*' rows always apply (self-hosted operators can
// tune one user or the whole Hub).
effective_quotas :: proc(service: ^Service, user_id: string) -> (rows: []domain.Quota_Row, plan_label: string, ttl_ns: i64, err: domain.Domain_Error) {
	if service == nil || service.repo == nil || service.repo.list_quota_rows == nil do return nil, "", 0, {}
	sync.mutex_lock(&service.entitlements_mutex)
	defer sync.mutex_unlock(&service.entitlements_mutex)
	entry, remaining, fill_err := entitlements_entry_locked(service, user_id)
	if fill_err.code != .None do return nil, "", 0, fill_err
	if !entry.quotas_loaded do return nil, "", 0, domain.domain_error(.Internal_Error, "quota rows could not be read")
	rows = make([]domain.Quota_Row, len(entry.quotas), context.temp_allocator)
	for row, i in entry.quotas {
		rows[i] = {row.source, strings.clone(row.resource, context.temp_allocator), strings.clone(row.value_json, context.temp_allocator)}
	}
	if entry.plan_limits do plan_label = strings.clone(entry.plan_label, context.temp_allocator)
	return rows, plan_label, remaining * i64(time.Second), {}
}

// entitlements_entry_locked returns the cached entry, filling it on a miss.
// The returned entry's strings stay valid only while the mutex is held.
// remaining is the entry's time to live in seconds (0 when it was not cached).
// A fill has no write side effects: launch gates call this inside the main
// write UoW. Bridge suspensions are reconciled by startup, webhooks and the reaper.
@(private)
entitlements_entry_locked :: proc(service: ^Service, user_id: string) -> (entry: Entitlement_Cache_Entry, remaining: i64, err: domain.Domain_Error) {
	enabled := plan_limits_enabled(service.config)
	now := platform.clock_now(service.clock)
	if now == "" do now = platform.real_clock_now(nil)
	parsed, valid_time := platform.parse_rfc3339_utc(now)
	seconds := time.to_unix_seconds(parsed)
	if cached, found := service.entitlements_cache[user_id]; valid_time && found && seconds >= cached.loaded_at && seconds < cached.expires_at && cached.plan_limits == enabled {
		return cached, cached.expires_at - seconds, {}
	}
	if service.repo == nil do return {}, 0, domain.domain_error(.Internal_Error, "billing repository is not configured")
	fill: Entitlement_Cache_Entry
	fill.plan_limits = enabled
	plan_id := ""
	expires := seconds + ENTITLEMENTS_TTL_SECONDS
	if enabled {
		if service.repo.get_account == nil || service.repo.list_plans == nil do return {}, 0, domain.domain_error(.Internal_Error, "billing repository is not configured")
		account, account_err := service.repo.get_account(service.repo.ctx, user_id, now)
		if account_err.code != .None do return {}, 0, account_err // Do not cache failures or grant access on storage failure.
		plans, plan_err := service.repo.list_plans(service.repo.ctx)
		if plan_err.code != .None do return {}, 0, plan_err
		fill.entitlements = account.entitlements
		fill.plan_label = effective_plan_label(account, plans, now)
		plan_id = effective_plan_id(account, now)
		// A cached paid grant must not outlive its past_due grace boundary.
		if account.status == "past_due" {
			if grace, ok := platform.parse_rfc3339_utc(account.grace_until); ok {
				grace_seconds := time.to_unix_seconds(grace)
				if grace_seconds > seconds && grace_seconds < expires do expires = grace_seconds
			}
		}
	}
	// A quota read failure never fails the entitlement lookup: the entry is
	// cached without quotas and effective_quotas reports the failure.
	if service.repo.list_quota_rows != nil {
		if rows, rows_err := service.repo.list_quota_rows(service.repo.ctx, user_id, plan_id); rows_err.code == .None {
			fill.quotas = rows
			fill.quotas_loaded = true
		}
	}
	if !valid_time do return fill, 0, {}
	if len(service.entitlements_cache) >= ENTITLEMENTS_CACHE_CAPACITY do clear_entitlements_locked(service)
	if service.entitlements_cache == nil do service.entitlements_cache = make(map[string]Entitlement_Cache_Entry, runtime.heap_allocator())
	// Scan only to reuse the heap-owned key when replacing an expired entry.
	cache_key := ""
	for key in service.entitlements_cache {
		if key == user_id {
			cache_key = key
			entry_free(service.entitlements_cache[key])
			break
		}
	}
	if cache_key == "" do cache_key = strings.clone(user_id, runtime.heap_allocator())
	stored := fill
	stored.loaded_at, stored.expires_at = seconds, expires
	stored.plan_label = strings.clone(fill.plan_label, runtime.heap_allocator())
	stored.quotas = make([]domain.Quota_Row, len(fill.quotas), runtime.heap_allocator())
	for row, i in fill.quotas {
		stored.quotas[i] = {row.source, strings.clone(row.resource, runtime.heap_allocator()), strings.clone(row.value_json, runtime.heap_allocator())}
	}
	service.entitlements_cache[cache_key] = stored
	return stored, expires - seconds, {}
}

// effective_plan_id mirrors effective_plan_label: paid plans apply while
// active, trialing, custom, or past_due inside grace; otherwise 'free'.
effective_plan_id :: proc(account: domain.Account_Billing, now: string) -> string {
	entitled := account.status == "active" || account.status == "trialing" || account.status == "custom" || (account.status == "past_due" && account.grace_until > now)
	return account.plan_id if entitled && account.plan_id != "" else "free"
}

@(private)
entry_free :: proc(entry: Entitlement_Cache_Entry) {
	delete(entry.plan_label, runtime.heap_allocator())
	for row in entry.quotas {
		delete(row.resource, runtime.heap_allocator())
		delete(row.value_json, runtime.heap_allocator())
	}
	delete(entry.quotas, runtime.heap_allocator())
}

// user_id="" clears all users, useful when a webhook has only a subscription ID.
// Call after application override writes; manual SQL changes are observed by TTL.
invalidate_entitlements :: proc(service: ^Service, user_id := "") {
	if service == nil do return
	// Budget accounts keep their own copy of the quotas; drop it too, after
	// the billing mutex is released (budget locks are never held around a lookup).
	defer if service.on_quotas_invalidated != nil do service.on_quotas_invalidated(service.quotas_invalidated_ctx, user_id)
	sync.mutex_lock(&service.entitlements_mutex)
	defer sync.mutex_unlock(&service.entitlements_mutex)
	if user_id == "" {
		clear_entitlements_locked(service)
		return
	}
	// Delete the owned key, not the caller's temporary user_id.
	for key in service.entitlements_cache {
		if key == user_id {
			entry_free(service.entitlements_cache[key])
			delete_key(&service.entitlements_cache, key)
			delete(key, runtime.heap_allocator())
			break
		}
	}
}

@(private)
clear_entitlements_locked :: proc(service: ^Service) {
	for key, entry in service.entitlements_cache {
		entry_free(entry)
		delete(key, runtime.heap_allocator())
	}
	delete(service.entitlements_cache)
	service.entitlements_cache = nil
}

// Call once consumers have stopped during graph shutdown.
service_free :: proc(service: ^Service) {
	invalidate_entitlements(service)
}

entitlement_lookup :: proc(service: ^Service) -> domain.Entitlement_Lookup {
	return {ctx = service, lookup = entitlement_lookup_callback, limit_error = entitlement_limit_error_callback}
}

@(private)
entitlement_lookup_callback :: proc(ctx: rawptr, user_id: string) -> (domain.User_Entitlements, domain.Domain_Error) {
	return effective_entitlements((^Service)(ctx), user_id)
}

@(private)
entitlement_limit_error_callback :: proc(ctx: rawptr, user_id, limit: string, allowed, current: int) -> domain.Domain_Error {
	_, label, err := effective_entitlements_with_label((^Service)(ctx), user_id)
	if err.code != .None do return err
	return domain.plan_limit_error(limit, allowed, current, label)
}

// budget_limit_lookup is the Limit_Lookup seam lib/budget asks for an owner's
// quotas (section 8.3). A failed read answers ok=false: the account keeps its
// last quotas (or the built-in defaults) and asks again shortly.
budget_limit_lookup :: proc(service: ^Service) -> budget.Limit_Lookup {
	return {ctx = service, lookup = budget_limit_lookup_callback}
}

@(private)
budget_limit_lookup_callback :: proc(ctx: rawptr, owner: string) -> (rows: []budget.Quota_Row, plan_label: string, ttl_ns: i64, ok: bool) {
	domain_rows, label, ttl, err := effective_quotas((^Service)(ctx), owner)
	if err.code != .None do return nil, "", 0, false
	rows = make([]budget.Quota_Row, len(domain_rows), context.temp_allocator)
	for row, i in domain_rows do rows[i] = {budget.Quota_Source(row.source), row.resource, row.value_json}
	return rows, label, ttl, true
}
