package providergroup

import "core:fmt"
import "core:mem"
import "core:strings"
import "core:sync"
import "core:time"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"

// Provider_Group_Health is the Hub's in-memory record of provider choices that
// recently failed on a bridge with an auth or quota fault (REQ-DET-5), so
// selection skips them instead of failing over straight back onto them.
//
// No table and no loop: cooldowns live only as long as the Hub process (a
// restart forgets them, and the first launch re-detects the fault), expiry is
// checked lazily against the caller's clock, and the provider discovery and
// user-retry paths clear them explicitly (health_clear). Same pattern as the
// Bridge_Runtime_Registry and ACP_Redetector.
//
// A cooldown is keyed by (bridge_id, provider[, provider_profile[, model]]) at
// the fault's scope: Entry blocks one model of one profile, Profile every model
// of that login, Provider every profile of the provider on that bridge.
Provider_Group_Health :: struct {
	mutex:     sync.Mutex,
	cooldowns: map[string]Cooldown, // keys and reason codes owned by allocator
	allocator: mem.Allocator,
}

Cooldown :: struct {
	scope:       contracts.Provider_Fault_Scope,
	kind:        contracts.Provider_Fault_Kind,
	reason_code: string,
	until:       time.Time,
	// until is the provider's stated reset (Provider_Fault.reset_known), not
	// a default duration; a user retry keeps such a quota cooldown.
	reset_known: bool,
}

// Default cooldowns when the fault carries no retry hint (Open Decision #4).
// Auth has no natural expiry: it lasts until cleared by a healthy discovery
// report or a user retry, with this safety probe so a fixed login is retried
// even if neither happens.
AUTH_COOLDOWN :: 60 * time.Minute
QUOTA_COOLDOWN :: 15 * time.Minute
MODEL_UNAVAILABLE_COOLDOWN :: 10 * time.Minute

health_init :: proc(h: ^Provider_Group_Health, allocator := context.allocator) {
	h.allocator = allocator
	h.cooldowns = make(map[string]Cooldown, allocator)
}

health_destroy :: proc(h: ^Provider_Group_Health) {
	sync.mutex_lock(&h.mutex)
	defer sync.mutex_unlock(&h.mutex)
	for key, value in h.cooldowns {delete(key, h.allocator); delete(value.reason_code, h.allocator)}
	delete(h.cooldowns)
	h.cooldowns = nil
}

// health_key is the map key of one cooldown; profile is normalized to its
// effective id so "" and the provider id (the default profile) agree.
@(private)
health_key :: proc(scope: contracts.Provider_Fault_Scope, bridge_id, provider, profile, model: string, allocator := context.temp_allocator) -> string {
	p := domain.profile_effective_id(provider, profile)
	switch scope {
	case .Provider: return fmt.aprintf("P\x00%s\x00%s", bridge_id, provider, allocator = allocator)
	case .Profile:  return fmt.aprintf("A\x00%s\x00%s\x00%s", bridge_id, provider, p, allocator = allocator)
	case .Entry:    return fmt.aprintf("E\x00%s\x00%s\x00%s\x00%s", bridge_id, provider, p, model, allocator = allocator)
	}
	return ""
}

// fault_cooldown is how long a fault blocks its scope; ok is false for faults
// that do not cool a choice down (none, transient, fatal: the existing retry
// and hold handling owns those). reset_known is true when the duration is the
// fault's provider-stated hint (never for auth, which ignores hints).
fault_cooldown :: proc(fault: contracts.Provider_Fault) -> (duration: time.Duration, ok: bool, reset_known: bool) {
	hint := time.Duration(fault.retry_after_ms) * time.Millisecond
	known := fault.reset_known && fault.retry_after_ms > 0
	#partial switch fault.kind {
	case .Auth_Required:
		return AUTH_COOLDOWN, true, false
	case .Quota_Exhausted, .Rate_Limited:
		return hint if fault.retry_after_ms > 0 else QUOTA_COOLDOWN, true, known
	case .Model_Unavailable:
		return hint if fault.retry_after_ms > 0 else MODEL_UNAVAILABLE_COOLDOWN, true, known
	}
	return 0, false, false
}

// health_record cools down the fault's scope for (bridge, provider, profile,
// model) from now. A longer existing cooldown on the same key is kept. Returns
// false when the fault kind does not cool down.
health_record :: proc(h: ^Provider_Group_Health, bridge_id, provider, profile, model: string, fault: contracts.Provider_Fault, now: time.Time) -> bool {
	if h == nil || bridge_id == "" || provider == "" do return false
	duration, cools, known := fault_cooldown(fault)
	if !cools do return false
	until := time.time_add(now, duration)
	key := health_key(fault.scope, bridge_id, provider, profile, model)
	sync.mutex_lock(&h.mutex)
	defer sync.mutex_unlock(&h.mutex)
	if h.cooldowns == nil do h.cooldowns = make(map[string]Cooldown, h.allocator)
	if existing, found := h.cooldowns[key]; found {
		if time.diff(existing.until, until) <= 0 do return true
		delete(existing.reason_code, h.allocator)
		h.cooldowns[key] = Cooldown{scope = fault.scope, kind = fault.kind, reason_code = strings.clone(fault.reason_code, h.allocator), until = until, reset_known = known}
		return true
	}
	h.cooldowns[strings.clone(key, h.allocator)] = Cooldown{scope = fault.scope, kind = fault.kind, reason_code = strings.clone(fault.reason_code, h.allocator), until = until, reset_known = known}
	return true
}

// health_cooling reports the cooldown that currently blocks (bridge, provider,
// profile, model), checking the Entry, Profile and Provider scopes; expired
// cooldowns are dropped on the way. The returned reason_code is a temp clone.
health_cooling :: proc(h: ^Provider_Group_Health, bridge_id, provider, profile, model: string, now: time.Time) -> (Cooldown, bool) {
	if h == nil do return {}, false
	sync.mutex_lock(&h.mutex)
	defer sync.mutex_unlock(&h.mutex)
	if h.cooldowns == nil do return {}, false
	for scope in ([3]contracts.Provider_Fault_Scope{.Entry, .Profile, .Provider}) {
		key := health_key(scope, bridge_id, provider, profile, model)
		value, found := h.cooldowns[key]
		if !found do continue
		if time.diff(now, value.until) <= 0 {
			stored_key, _ := delete_key(&h.cooldowns, key)
			delete(stored_key, h.allocator); delete(value.reason_code, h.allocator)
			continue
		}
		out := value
		out.reason_code = strings.clone(value.reason_code, context.temp_allocator)
		return out, true
	}
	return {}, false
}

// health_clear drops cooldowns on bridge_id: every one when provider is "",
// else that provider's (all scopes), narrowed to one profile when profile is
// set (its Profile and Entry cooldowns; a Provider-scope cooldown is kept,
// since it was not about that profile). With keep_known_quota_until set (a
// user Start/Restart passes now, REQ-AGYQ-8), a Quota_Exhausted cooldown with
// a provider-stated reset still in the future at that time is kept too; auth,
// model, rate-limit and default-duration quota cooldowns go as before. The
// manual clear (clear_cooldowns) leaves it unset and drops everything matched.
// Returns how many were dropped.
health_clear :: proc(h: ^Provider_Group_Health, bridge_id: string, provider := "", profile := "", keep_known_quota_until := time.Time{}) -> int {
	if h == nil do return 0
	sync.mutex_lock(&h.mutex)
	defer sync.mutex_unlock(&h.mutex)
	if h.cooldowns == nil do return 0
	doomed := make([dynamic]string, context.temp_allocator)
	for key in h.cooldowns {
		parts := strings.split(key, "\x00", context.temp_allocator)
		if len(parts) < 3 || parts[1] != bridge_id do continue
		if provider != "" && parts[2] != provider do continue
		if provider != "" && profile != "" {
			if parts[0] == "P" || len(parts) < 4 || parts[3] != domain.profile_effective_id(provider, profile) do continue
		}
		if cooldown_keeps_on_user_retry(h.cooldowns[key], keep_known_quota_until) do continue
		append(&doomed, key)
	}
	for key in doomed {
		stored_key, value := delete_key(&h.cooldowns, key)
		delete(value.reason_code, h.allocator)
		delete(stored_key, h.allocator)
	}
	return len(doomed)
}

// cooldown_keeps_on_user_retry: a quota cooldown whose reset the provider
// stated outlives a user retry at `at` until that reset (a zero `at` keeps
// nothing).
@(private)
cooldown_keeps_on_user_retry :: proc(c: Cooldown, at: time.Time) -> bool {
	if at == {} do return false
	return c.kind == .Quota_Exhausted && c.reset_known && time.diff(at, c.until) > 0
}

// health_clear_entry drops the Entry-scope cooldown of one choice (a user
// retry of exactly that entry).
health_clear_entry :: proc(h: ^Provider_Group_Health, bridge_id, provider, profile, model: string) -> bool {
	if h == nil do return false
	sync.mutex_lock(&h.mutex)
	defer sync.mutex_unlock(&h.mutex)
	key := health_key(.Entry, bridge_id, provider, profile, model)
	if key not_in h.cooldowns do return false
	stored_key, value := delete_key(&h.cooldowns, key)
	delete(stored_key, h.allocator); delete(value.reason_code, h.allocator)
	return true
}

// health_clear_auth drops the Auth_Required cooldowns a healthy discovery of
// (bridge_id, provider, profile) answers: that profile's Profile and Entry
// auth cooldowns and the provider's Provider-scope auth cooldown on the
// bridge. Quota and rate cooldowns stay: presence says nothing about a quota.
// Returns how many were dropped.
health_clear_auth :: proc(s: ^Service, bridge_id, provider, profile: string) -> int {
	if s == nil || bridge_id == "" || provider == "" do return 0
	h := &s.health
	sync.mutex_lock(&h.mutex)
	defer sync.mutex_unlock(&h.mutex)
	if h.cooldowns == nil do return 0
	effective := domain.profile_effective_id(provider, profile)
	doomed := make([dynamic]string, context.temp_allocator)
	for key, value in h.cooldowns {
		if value.kind != .Auth_Required do continue
		parts := strings.split(key, "\x00", context.temp_allocator)
		if len(parts) < 3 || parts[1] != bridge_id || parts[2] != provider do continue
		if parts[0] != "P" && (len(parts) < 4 || parts[3] != effective) do continue
		append(&doomed, key)
	}
	for key in doomed {
		stored_key, value := delete_key(&h.cooldowns, key)
		delete(value.reason_code, h.allocator)
		delete(stored_key, h.allocator)
	}
	return len(doomed)
}

// clear_cooldowns is the user's manual retry (POST
// /api/v1/provider-groups/cooldowns/clear): it drops cooldowns on one of the
// owner's bridges. With model set (provider required) only that choice's
// Entry cooldown goes; otherwise health_clear's narrowing applies (every
// cooldown on the bridge, a provider's, or one profile's). The bridge need not
// be online: clearing is Hub state only. Returns how many were dropped.
clear_cooldowns :: proc(s: ^Service, owner, bridge_id, provider_id, profile, model: string) -> (int, domain.Domain_Error) {
	if s == nil || s.placement == nil do return 0, unavailable_error()
	bridge_id, provider_id, profile, model := strings.trim_space(bridge_id), strings.trim_space(provider_id), strings.trim_space(profile), strings.trim_space(model)
	if bridge_id == "" do return 0, detail_error(.Validation_Failed, "bridge_required", "bridge_id is required")
	if provider_id == "" && (profile != "" || model != "") do return 0, detail_error(.Validation_Failed, "provider_required", "provider is required with provider_profile or model")
	b, found, err := iface.bridge_get_bridge(s.placement.bridges, bridge_id)
	if err.code != .None && err.code != .Not_Found do return 0, err
	defer if found do domain.bridge_destroy(&b)
	if !found || string(b.owner_user_id) != owner do return 0, domain.domain_error(.Not_Found, "bridge not found")
	if model != "" do return 1 if health_clear_entry(&s.health, bridge_id, provider_id, profile, model) else 0, {}
	return health_clear(&s.health, bridge_id, provider_id, profile), {}
}
