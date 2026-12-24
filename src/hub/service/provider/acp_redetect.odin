package provider

import "base:runtime"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"

// G5: installing or upgrading a provider CLI, adapter, Node.js or npm is picked
// up without a bridge restart or a manual Re-check. When the Hub reads a
// report that cannot be trusted as current, it asks the online bridge to
// re-detect that one provider, without waiting for the answer:
//   - the launch/reconfiguration gate (require_acp_ready) finds a non-ready
//     report: the launch still fails with its current error, and a retry sees
//     the fresh report;
//   - a provider-status read finds a report older than ACP_STATUS_STALE_AFTER.
// A not-ready System runtime gets the probe Re-check (install_acp_adapter,
// which also re-reports the provider); everything else gets a provider-scoped
// discover. Requests for the same bridge + provider are deduplicated for
// ACP_REDETECT_MIN_INTERVAL, so reads and launch retries never spam the bridge.
ACP_REDETECT_MIN_INTERVAL :: 30 * time.Second
// REQ-ACP-AUTO-1: how long an automatic install (acp_auto_install) is not
// repeated for the same bridge + provider. A failed npm install is retried
// after it, on the next provider report; the user's own install never waits.
ACP_AUTO_INSTALL_RETRY :: 30 * time.Minute
ACP_STATUS_STALE_AFTER :: 10 * time.Minute
// A re-detection without a result after this long is treated as lost: it no
// longer suppresses new requests, and a lost Re-check the redetector itself
// started is failed. It exceeds the bridge's install_acp_adapter deadline plus
// queueing headroom, so a live Re-check is never failed and duplicated.
ACP_REDETECT_QUEUE_HEADROOM :: 2 * time.Minute
ACP_REDETECT_INFLIGHT_TTL :: time.Duration(contracts.ACP_INSTALL_COMMAND_TIMEOUT_MS) * time.Millisecond + ACP_REDETECT_QUEUE_HEADROOM

// One re-detection in flight for a bridge + provider. Discover requests are
// never persisted: their command id lives only here until the report arrives.
ACP_Redetect_Pending :: struct {
	command_id: string, // heap
	kind: ACP_Redetect_Kind,
	sent_at: time.Time,
	owned: bool, // the redetector created this command (not a user's install)
}

ACP_Redetect_Kind :: enum u8 { Discover, Recheck }

// Creates and sends the command (the transport layer). It runs on a worker
// thread the redetector owns, never on the gate or read that asked.
ACP_Redetect_Dispatcher :: proc(ctx: rawptr, bridge_id, provider: string, kind: ACP_Redetect_Kind)

// ACP_Redetector owns the dispatcher and the dedupe window. It lives on the
// Hub graph (or a test) and is shared by pointer: Provider_Service.redetector
// and Agent_Service.acp_redetector. There is no process-wide state, so
// parallel services and tests never share a window or a dispatcher.
ACP_Redetector :: struct {
	mutex: sync.Mutex,
	dispatch: ACP_Redetect_Dispatcher,
	ctx: rawptr,
	last: map[string]time.Time, // bridge \x1f provider [\x1f install] -> last request (heap)
	installing: map[string]time.Time, // bridge \x1f provider -> automatic install in flight (heap)
	pending: map[string]ACP_Redetect_Pending, // bridge \x1f provider -> in flight (heap)
	// Every dispatch runs on a worker counted here; destroy joins them all, so
	// no worker outlives the handlers it uses. inline runs dispatches on the
	// caller instead (unit tests).
	workers: sync.Wait_Group,
	inline: bool,
	// Test seam: starts a worker thread; nil uses core:thread. Returns false
	// when no thread could be created.
	start_worker: proc(data: rawptr, fn: proc(data: rawptr)) -> bool,
}

@(private = "file")
acp_redetect_start_thread :: proc(data: rawptr, fn: proc(data: rawptr)) -> bool {
	context.allocator = runtime.heap_allocator() // the Thread record must outlive a per-request arena
	return thread.create_and_start_with_data(data, fn, self_cleanup = true) != nil
}

@(private = "file")
ACP_Redetect_Job :: struct {
	r: ^ACP_Redetector,
	dispatch: ACP_Redetect_Dispatcher,
	ctx: rawptr,
	bridge_id, provider: string,
	kind: ACP_Redetect_Kind,
}

@(private = "file")
acp_redetect_worker :: proc(data: rawptr) {
	job := (^ACP_Redetect_Job)(data)
	heap := runtime.heap_allocator()
	defer {
		r := job.r
		delete(job.bridge_id, heap); delete(job.provider, heap); free(job, heap)
		free_all(context.temp_allocator)
		sync.wait_group_done(&r.workers)
	}
	job.dispatch(job.ctx, job.bridge_id, job.provider, job.kind)
}

acp_redetector_init :: proc(r: ^ACP_Redetector, dispatch: ACP_Redetect_Dispatcher, ctx: rawptr) {
	sync.mutex_lock(&r.mutex); defer sync.mutex_unlock(&r.mutex)
	r.dispatch, r.ctx = dispatch, ctx
}

// acp_redetector_destroy stops new dispatches, joins the workers in flight,
// then frees the window. Call it before the dispatcher's context goes away.
acp_redetector_destroy :: proc(r: ^ACP_Redetector) {
	if r == nil do return
	sync.mutex_lock(&r.mutex)
	r.dispatch, r.ctx = nil, nil
	sync.mutex_unlock(&r.mutex)
	sync.wait_group_wait(&r.workers)
	sync.mutex_lock(&r.mutex); defer sync.mutex_unlock(&r.mutex)
	for key in r.last do delete(key, runtime.default_allocator())
	delete(r.last); r.last = nil
	for key in r.installing do delete(key, runtime.default_allocator())
	delete(r.installing); r.installing = nil
	for key, p in r.pending { delete(key, runtime.default_allocator()); delete(p.command_id, runtime.default_allocator()) }
	delete(r.pending); r.pending = nil
}

@(private = "file")
acp_redetect_key :: proc(bridge_id, provider: string) -> string {
	return strings.concatenate({bridge_id, "\x1f", provider}, context.temp_allocator)
}

// Caller holds r.mutex.
@(private = "file")
acp_redetect_pending_remove_locked :: proc(r: ^ACP_Redetector, key: string) {
	if _, present := r.pending[key]; !present do return
	old_key, old := delete_key(&r.pending, key)
	delete(old_key, runtime.default_allocator()); delete(old.command_id, runtime.default_allocator())
}

// acp_redetect_pending_set records the command now in flight for a provider.
acp_redetect_pending_set :: proc(r: ^ACP_Redetector, bridge_id, provider, command_id: string, kind: ACP_Redetect_Kind, now: time.Time, owned := true) {
	if r == nil do return
	sync.mutex_lock(&r.mutex); defer sync.mutex_unlock(&r.mutex)
	if r.pending == nil do r.pending = make(map[string]ACP_Redetect_Pending, allocator = runtime.default_allocator())
	key := acp_redetect_key(bridge_id, provider)
	acp_redetect_pending_remove_locked(r, key)
	r.pending[strings.clone(key, runtime.default_allocator())] = {command_id = strings.clone(command_id, runtime.default_allocator()), kind = kind, sent_at = now, owned = owned}
}

// acp_redetect_pending_clear ends whatever is in flight for a provider (its
// result arrived, or sending failed).
acp_redetect_pending_clear :: proc(r: ^ACP_Redetector, bridge_id, provider: string) {
	if r == nil do return
	sync.mutex_lock(&r.mutex); defer sync.mutex_unlock(&r.mutex)
	key := acp_redetect_key(bridge_id, provider)
	acp_redetect_pending_remove_locked(r, key)
	acp_installing_remove_locked(r, key)
}

// Caller holds r.mutex.
@(private = "file")
acp_installing_remove_locked :: proc(r: ^ACP_Redetector, key: string) {
	if _, present := r.installing[key]; !present do return
	old, _ := delete_key(&r.installing, key)
	delete(old, runtime.default_allocator())
}

// acp_installing_busy_locked: an automatic install is in flight on this bridge.
// Caller holds r.mutex.
@(private = "file")
acp_installing_busy_locked :: proc(r: ^ACP_Redetector, bridge_id: string, now: time.Time) -> bool {
	prefix := strings.concatenate({bridge_id, "\x1f"}, context.temp_allocator)
	for key, at in r.installing do if strings.has_prefix(key, prefix) && time.diff(at, now) < ACP_REDETECT_INFLIGHT_TTL do return true
	return false
}

// acp_redetect_pending_take matches a Discover report to its request: only an
// id this redetector sent to this bridge, then forgets it. Returns the
// provider (temp) that was re-detected.
acp_redetect_pending_take :: proc(r: ^ACP_Redetector, bridge_id, command_id: string) -> (string, bool) {
	if r == nil || command_id == "" do return "", false
	sync.mutex_lock(&r.mutex); defer sync.mutex_unlock(&r.mutex)
	prefix := strings.concatenate({bridge_id, "\x1f"}, context.temp_allocator)
	for key, p in r.pending {
		if p.kind != .Discover || p.command_id != command_id || !strings.has_prefix(key, prefix) do continue
		provider := strings.clone(key[len(prefix):], context.temp_allocator)
		acp_redetect_pending_remove_locked(r, key)
		return provider, true
	}
	return "", false
}

// acp_redetect_pending_expired is the id of a command the redetector itself
// started for this provider that got no result within
// ACP_REDETECT_INFLIGHT_TTL (temp), "" otherwise. A user's install it merely
// joined is never reported, so it is never failed.
acp_redetect_pending_expired :: proc(r: ^ACP_Redetector, bridge_id, provider: string, now: time.Time) -> string {
	if r == nil do return ""
	sync.mutex_lock(&r.mutex); defer sync.mutex_unlock(&r.mutex)
	p, present := r.pending[acp_redetect_key(bridge_id, provider)]
	if !present || !p.owned || time.diff(p.sent_at, now) < ACP_REDETECT_INFLIGHT_TTL do return ""
	return strings.clone(p.command_id, context.temp_allocator)
}

// acp_redetector_clear_window forgets the dedupe window (tests; a request
// after it behaves as if the window had passed).
acp_redetector_clear_window :: proc(r: ^ACP_Redetector) {
	sync.mutex_lock(&r.mutex); defer sync.mutex_unlock(&r.mutex)
	for key in r.last do delete(key, runtime.default_allocator())
	clear(&r.last)
}

// acp_redetect_kind picks the request for a provider's current report.
acp_redetect_kind :: proc(provider, adapter_json: string) -> ACP_Redetect_Kind {
	d, known := contracts.acp_provider_descriptor(provider)
	if known && d.launch == .System && acp_adapter_state(adapter_json) != "ready" do return .Recheck
	return .Discover
}

// acp_request_redetect dispatches one re-detection unless one was requested
// for this bridge + provider within ACP_REDETECT_MIN_INTERVAL. Returns whether
// it dispatched. A nil redetector (no wiring) never dispatches.
acp_request_redetect :: proc(r: ^ACP_Redetector, bridge_id, provider: string, kind: ACP_Redetect_Kind, now: time.Time) -> bool {
	return acp_request_dispatch(r, bridge_id, provider, kind, now, acp_redetect_key(bridge_id, provider), ACP_REDETECT_MIN_INTERVAL)
}

// acp_request_dispatch is acp_request_redetect with its dedupe window: at most
// one request per window_key within interval. Whatever the window, nothing is
// sent while a request for this bridge + provider is in flight. install marks an
// automatic install: one at a time per bridge, because each holds one of the
// bridge's few background workers, which terminal attaches also need.
@(private = "file")
acp_request_dispatch :: proc(r: ^ACP_Redetector, bridge_id, provider: string, kind: ACP_Redetect_Kind, now: time.Time, window_key: string, interval: time.Duration, install := false) -> bool {
	if r == nil do return false
	sync.mutex_lock(&r.mutex)
	dispatch, ctx := r.dispatch, r.ctx
	if dispatch == nil { sync.mutex_unlock(&r.mutex); return false }
	if r.last == nil do r.last = make(map[string]time.Time, allocator = runtime.default_allocator())
	key := window_key
	// One re-detection in flight per provider, until its result or the TTL.
	if p, busy := r.pending[acp_redetect_key(bridge_id, provider)]; busy && time.diff(p.sent_at, now) < ACP_REDETECT_INFLIGHT_TTL { sync.mutex_unlock(&r.mutex); return false }
	if install && acp_installing_busy_locked(r, bridge_id, now) { sync.mutex_unlock(&r.mutex); return false }
	if last, seen := r.last[key]; seen {
		if time.diff(last, now) < interval { sync.mutex_unlock(&r.mutex); return false }
		old, _ := delete_key(&r.last, key)
		delete(old, runtime.default_allocator())
	}
	r.last[strings.clone(key, runtime.default_allocator())] = now
	if install {
		if r.installing == nil do r.installing = make(map[string]time.Time, allocator = runtime.default_allocator())
		slot := acp_redetect_key(bridge_id, provider)
		acp_installing_remove_locked(r, slot)
		r.installing[strings.clone(slot, runtime.default_allocator())] = now
	}
	inline := r.inline
	// Counted under the lock, so destroy cannot miss a worker being started.
	if !inline do sync.wait_group_add(&r.workers, 1)
	sync.mutex_unlock(&r.mutex)
	if inline { dispatch(ctx, bridge_id, provider, kind); return true }
	heap := runtime.heap_allocator()
	job := new(ACP_Redetect_Job, heap)
	job^ = {r = r, dispatch = dispatch, ctx = ctx, bridge_id = strings.clone(bridge_id, heap), provider = strings.clone(provider, heap), kind = kind}
	context.allocator = heap // the Thread record must outlive a per-request arena
	start := r.start_worker if r.start_worker != nil else acp_redetect_start_thread
	if !start(rawptr(job), acp_redetect_worker) {
		// No worker: undo the count so destroy never waits for it, and free the job.
		delete(job.bridge_id, heap); delete(job.provider, heap); free(job, heap)
		sync.wait_group_done(&r.workers)
		if install {
			sync.mutex_lock(&r.mutex)
			acp_installing_remove_locked(r, acp_redetect_key(bridge_id, provider))
			sync.mutex_unlock(&r.mutex)
		}
		return false
	}
	return true
}

// acp_gate_redetect is the launch/reconfiguration gate's request: a report the
// bridge could act on that is not ready is re-detected.
acp_gate_redetect :: proc(r: ^ACP_Redetector, bridge: domain.Bridge, provider, adapter_json: string, verdict: contracts.ACP_Availability, now: time.Time) -> bool {
	if bridge.status != .Online do return false
	switch verdict.reason {
	case .Ready, .No_Recipe, .Unsupported_Bridge, .Installing: return false
	case .Adapter_Missing, .Adapter_Outdated, .Adapter_Missing_Node, .Adapter_Missing_Npm, .Adapter_Error, .Not_Checked:
	}
	return acp_request_redetect(r, bridge.bridge_id, provider, acp_redetect_kind(provider, adapter_json), now)
}

// acp_report_stale is true for a report the Hub received more than
// ACP_STATUS_STALE_AFTER ago, judged by received_at (the Hub's clock, set on
// upsert), never the bridge-reported checked_at, which can be skewed. A report
// with no receipt time (stored before it was recorded, or unreadable) is
// stale. No report is not stale: provider scans create the first one.
acp_report_stale :: proc(adapter_json, received_at: string, now: time.Time) -> bool {
	if adapter_json == "" do return false
	at, consumed := time.rfc3339_to_time_utc(received_at)
	if consumed == 0 do return true
	return time.diff(at, now) > ACP_STATUS_STALE_AFTER
}

// acp_read_redetect is the provider-status read's request for one provider
// row: an ACP-capable, online bridge with a stale report is re-detected.
acp_read_redetect :: proc(r: ^ACP_Redetector, bridge: domain.Bridge, provider, transports_json, recipe_json, adapter_json, received_at: string, now: time.Time) -> bool {
	if bridge.status != .Online || !contracts.bridge_supports_acp_runtime(bridge.capabilities_json) do return false
	if !contracts.provider_supports_transport(transports_json, "acp") || !contracts.acp_provider_recipe_valid(provider, recipe_json) do return false
	if !acp_report_stale(adapter_json, received_at, now) do return false
	return acp_request_redetect(r, bridge.bridge_id, provider, acp_redetect_kind(provider, adapter_json), now)
}

// ---- automatic adapter install (REQ-ACP-AUTO-1) ----------------------------
//
// ACP is the catalog default for every provider that offers it, but a launch
// only uses it once the bridge reports the runtime ready; until then it falls
// back to PTY. So when a bridge reports such a provider's CLI, the Hub makes the
// runtime ready by itself: it installs the pinned npm adapter (Claude), or runs
// the initialize probe a user-installed CLI needs (Antigravity, Codex, ...),
// with the same tracked install_acp_adapter command the user's button sends.

@(private = "file")
acp_auto_install_key :: proc(bridge_id, provider: string) -> string {
	return strings.concatenate({acp_redetect_key(bridge_id, provider), "\x1finstall"}, context.temp_allocator)
}

// acp_auto_install_wanted is true when install_acp_adapter can make this
// provider's runtime ready without the user. What only the user can fix (no
// Node.js or npm, a CLI below the minimum or not runnable, an unsupported
// platform) is left alone: the status row already says what to do.
acp_auto_install_wanted :: proc(entry: domain.Provider_Catalog_Entry, capabilities_json, adapter_json: string) -> bool {
	if entry.state != "active" || !contracts.runtime_transport_capabilities(entry.default_transport).requires_recipe do return false
	d, known := contracts.acp_provider_descriptor(entry.provider)
	if !known do return false
	verdict := classify_acp_availability(entry.provider, entry.acp_recipe_json, capabilities_json, adapter_json)
	switch verdict.reason {
	case .Adapter_Missing: return d.launch == .Adapter
	// A user-installed CLI is outdated when it is too old, unless its "ready"
	// report is only bound to an earlier catalog recipe.
	case .Adapter_Outdated: return d.launch == .Adapter || acp_adapter_state(adapter_json) == "ready"
	case .Adapter_Error:
		if d.launch == .System do return acp_report_installed(adapter_json) // detected, not probed yet
		return !strings.contains(adapter_json, "acp_adapter_unsupported_platform")
	case .Ready, .No_Recipe, .Unsupported_Bridge, .Installing, .Not_Checked, .Adapter_Missing_Node, .Adapter_Missing_Npm:
	}
	return false
}

// acp_auto_install_each calls request for every enabled provider detected on an
// online bridge whose runtime acp_auto_install_wanted. One runtime serves all
// profiles, so only the default profile's row counts.
@(private = "file")
acp_auto_install_each :: proc(service: ^Provider_Service, bridge_id: string, request: proc(r: ^ACP_Redetector, bridge_id, provider: string)) {
	if service == nil || service.redetector == nil || service.bridges == nil do return
	bridge, found, _ := iface.bridge_get_bridge(service.bridges, bridge_id)
	if !found do return
	defer domain.bridge_destroy(&bridge)
	if bridge.status != .Online || !contracts.bridge_supports_acp_runtime(bridge.capabilities_json) do return
	views, err := list_bridge_providers(service, bridge_id)
	if err.code != .None do return
	defer bridge_provider_views_destroy(views)
	for view in views {
		if view.profile_id != view.catalog.provider || !view.enabled || view.detection_state != "present" do continue
		if acp_auto_install_wanted(view.catalog, bridge.capabilities_json, view.acp_adapter_json) do request(service.redetector, bridge_id, view.catalog.provider)
	}
}

// acp_auto_install runs after a provider report was applied and after an install
// finished (acp_auto_install_finished), so providers on one bridge install one after another. It never
// waits: the command is sent from the redetector's worker.
acp_auto_install :: proc(service: ^Provider_Service, bridge_id: string) {
	acp_auto_install_each(service, bridge_id, proc(r: ^ACP_Redetector, bridge_id, provider: string) {
		acp_request_dispatch(r, bridge_id, provider, .Recheck, time.now(), acp_auto_install_key(bridge_id, provider), ACP_AUTO_INSTALL_RETRY, install = true)
	})
}

// acp_auto_install_on_connect asks a bridge that just connected to re-detect
// the providers whose stored report still wants an install (for example after a
// Hub update moved the adapter pin); the fresh report then installs.
acp_auto_install_on_connect :: proc(service: ^Provider_Service, bridge_id: string) {
	acp_auto_install_each(service, bridge_id, proc(r: ^ACP_Redetector, bridge_id, provider: string) {
		acp_request_redetect(r, bridge_id, provider, .Discover, time.now())
	})
}

// acp_auto_install_finished runs when any install_acp_adapter command ended,
// the user's and a launch gate's included: that provider's automatic attempt
// now waits ACP_AUTO_INSTALL_RETRY, and the bridge's next provider gets its turn.
acp_auto_install_finished :: proc(service: ^Provider_Service, bridge_id, provider: string, now: time.Time) {
	r := service.redetector
	if r == nil do return
	{
		sync.mutex_lock(&r.mutex); defer sync.mutex_unlock(&r.mutex)
		if r.last == nil do r.last = make(map[string]time.Time, allocator = runtime.default_allocator())
		key := acp_auto_install_key(bridge_id, provider)
		if _, present := r.last[key]; present do r.last[key] = now
		else do r.last[strings.clone(key, runtime.default_allocator())] = now
	}
	acp_auto_install(service, bridge_id)
}

// acp_auto_install_forget lets the next report install again at once: the
// bridge refused the last command before trying it.
acp_auto_install_forget :: proc(r: ^ACP_Redetector, bridge_id, provider: string) {
	if r == nil do return
	sync.mutex_lock(&r.mutex); defer sync.mutex_unlock(&r.mutex)
	key := acp_auto_install_key(bridge_id, provider)
	if _, present := r.last[key]; !present do return
	old, _ := delete_key(&r.last, key)
	delete(old, runtime.default_allocator())
}
