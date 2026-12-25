package agent

// C9 (plan task_18f434cd09cee201 rev 2, §2 9.1): the time wake of `ham-ctl agent
// sleep --until`. The reaper calls sweep_sleep_wakes every sweep: each instance
// whose sleep_until has passed is started with reason Event_Wake (if_live Refuse;
// the guard refuses an instance its owner stopped, or whose sleep changed). The
// column stays set until a start launches (the new-run trigger clears it), so a
// wake that fails (bridge offline, a start refused) is retried, backing off 1, 2,
// 4, 8 minutes, then every 15 minutes. The backoff is in memory only: the durable
// column makes the wake survive a hub restart, which simply retries at once.

import "base:runtime"
import "core:fmt"
import "core:strings"
import "core:sync"
import "core:time"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import platform "odin_test:hub/platform"
import iface "odin_test:hub/repository/iface"
import project_service "odin_test:hub/service/project"

SLEEP_WAKE_RETRY_BASE_MS :: i64(60_000)
SLEEP_WAKE_RETRY_MAX_MS  :: i64(15 * 60_000)

Sleep_Wake_Retry :: struct {
	until:    string, // the sleep this backoff belongs to (heap)
	attempts: int,
	next_ms:  i64,
}

// Owned by the reaper thread's sweeps; the mutex keeps a concurrent caller
// (tests, an admin sweep) consistent. Keys and values live on the heap.
Sleep_Wake_Retries :: struct {
	mutex:   sync.Mutex,
	entries: map[string]Sleep_Wake_Retry,
}

// sleep_wake_retry_delay_ms: the wait after the attempts-th failed wake.
sleep_wake_retry_delay_ms :: proc(attempts: int) -> i64 {
	if attempts <= 0 do return 0
	return min(SLEEP_WAKE_RETRY_BASE_MS << uint(min(attempts - 1, 8)), SLEEP_WAKE_RETRY_MAX_MS)
}

sleep_wake_retries_destroy :: proc(service: ^Agent_Service) {
	context.allocator = runtime.heap_allocator()
	sync.mutex_lock(&service.sleep_wakes.mutex); defer sync.mutex_unlock(&service.sleep_wakes.mutex)
	for key, entry in service.sleep_wakes.entries {delete(key); delete(entry.until)}
	delete(service.sleep_wakes.entries)
	service.sleep_wakes.entries = nil
}

// sleep_wake_retry_state: the backoff of one instance's current sleep (zero when
// it never failed).
sleep_wake_retry_state :: proc(service: ^Agent_Service, instance_id: string) -> Sleep_Wake_Retry {
	sync.mutex_lock(&service.sleep_wakes.mutex); defer sync.mutex_unlock(&service.sleep_wakes.mutex)
	return service.sleep_wakes.entries[instance_id]
}

@(private = "file")
sleep_wake_forget_locked :: proc(r: ^Sleep_Wake_Retries, instance_id: string) {
	context.allocator = runtime.heap_allocator()
	if key, entry, found := sleep_wake_take(r, instance_id); found {delete(key); delete(entry.until)}
}

@(private = "file")
sleep_wake_take :: proc(r: ^Sleep_Wake_Retries, instance_id: string) -> (key: string, entry: Sleep_Wake_Retry, found: bool) {
	if instance_id not_in r.entries do return
	key, entry = delete_key(&r.entries, instance_id)
	return key, entry, true
}

// sweep_sleep_wakes wakes every instance whose sleep_until has passed and whose
// backoff allows an attempt now. now_ms 0 = the wall clock.
sweep_sleep_wakes :: proc(service: ^Agent_Service, now_ms: i64 = 0) -> (woken: int) {
	if service == nil || service.agents == nil do return 0
	now_ms := now_ms
	if now_ms <= 0 do now_ms = project_service.bridge_runtime_wall_ms()
	now := platform.format_rfc3339_utc(time.unix(0, now_ms * 1_000_000))
	rows, err := iface.agent_list_sleep_due(service.agents, now)
	defer {for &row in rows do iface.agent_sleep_destroy(&row); delete(rows)}
	if err.code != .None {
		fmt.eprintfln("agent sleep: listing due wakes failed: %s", err.message)
		return 0
	}
	retries := &service.sleep_wakes
	{
		// Backoffs of sleeps that ended (woken, user-stopped, replaced) go.
		sync.mutex_lock(&retries.mutex); defer sync.mutex_unlock(&retries.mutex)
		gone := make([dynamic]string, 0, len(retries.entries), context.temp_allocator)
		for key, entry in retries.entries {
			current := false
			for row in rows do if row.agent_instance_id == key && row.until == entry.until do current = true
			if !current do append(&gone, key)
		}
		for key in gone do sleep_wake_forget_locked(retries, key)
	}
	for row in rows {
		state := sleep_wake_retry_state(service, row.agent_instance_id)
		if state.attempts > 0 && now_ms < state.next_ms do continue
		woke, wake_err := sleep_wake_one(service, row)
		if !woke && strings.contains(wake_err.details_json, `"stopped_by_user"`) {
			// A user stop is final: drop the wake rather than retry it.
			_, _ = iface.agent_clear_sleep_if(service.agents, row.agent_instance_id, row.wake_on, row.until)
			continue
		}
		sync.mutex_lock(&retries.mutex)
		if woke {
			sleep_wake_forget_locked(retries, row.agent_instance_id)
		} else {
			context.allocator = runtime.heap_allocator()
			if retries.entries == nil do retries.entries = make(map[string]Sleep_Wake_Retry)
			key, prior, found := sleep_wake_take(retries, row.agent_instance_id)
			if !found do key = strings.clone(row.agent_instance_id)
			attempts := prior.attempts + 1
			delete(prior.until)
			retries.entries[key] = {until = strings.clone(row.until), attempts = attempts, next_ms = now_ms + sleep_wake_retry_delay_ms(attempts)}
			fmt.eprintfln("agent sleep: wake of %s failed (attempt %d): %s; retrying in %d min", row.agent_instance_id, attempts, wake_err.message, sleep_wake_retry_delay_ms(attempts) / 60_000)
		}
		sync.mutex_unlock(&retries.mutex)
		if woke do woken += 1
	}
	return woken
}

Sleep_Wake_Guard :: struct {
	service:     ^Agent_Service,
	instance_id: string,
	until:       string,
}

// sleep_wake_guard runs under reconfiguration_mutex (inside start_begin), the
// same mutex as stop_instance: a time wake never clears a user stop, nor wakes a
// sleep that changed since the sweep listed it.
sleep_wake_guard :: proc(ctx: rawptr) -> domain.Domain_Error {
	guard := (^Sleep_Wake_Guard)(ctx)
	inst, found, err := iface.agent_get_instance(guard.service.agents, guard.instance_id)
	defer domain.agent_instance_destroy(&inst)
	if err.code != .None && !found do return err
	if !found do return domain.domain_error(.Not_Found, "sleeping instance no longer exists")
	if inst.stopped_by != "" do return domain.domain_error(.Conflict, "the instance was stopped by its owner", `{"code":"stopped_by_user"}`)
	current, _, sleep_err := iface.agent_get_sleep(guard.service.agents, guard.instance_id)
	defer iface.agent_sleep_destroy(&current)
	if sleep_err.code != .None do return sleep_err
	if current.until != guard.until do return domain.domain_error(.Conflict, "the sleep changed before its wake", `{"code":"sleep_superseded"}`)
	return {}
}

@(private = "file")
sleep_wake_one :: proc(service: ^Agent_Service, row: iface.Agent_Sleep) -> (bool, domain.Domain_Error) {
	guard := Sleep_Wake_Guard{service = service, instance_id = row.agent_instance_id, until = row.until}
	inst, _, ok, err := start(service, contracts.Auth_Context{kind = .Internal_User, user_id = string(row.owner_user_id)}, row.agent_instance_id,
		{if_live = .Refuse, reason = .Event_Wake, guard_ctx = &guard, guard = sleep_wake_guard})
	defer domain.agent_instance_destroy(&inst)
	if ok do fmt.eprintfln("agent sleep: %s woke at %s (sleep_until)", row.agent_instance_id, row.until)
	return ok, err
}
