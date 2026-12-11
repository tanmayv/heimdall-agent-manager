package main

import "base:runtime"
import "core:strings"
import "core:sync"
import "core:time"
import contracts "odin_test:contracts"
import ws "odin_test:lib/ws"

// Cancellation for sealed task-chain search relays (palette recall above all).
//
// A relayed search waits on the bridge's interactive dispatch queue. When the UI
// aborts it (the user kept typing, left the Recall tab or closed the palette), the
// Hub forwards task_chain_search_cancel. That frame runs inline on the reader, so it
// is not stuck behind the searches it cancels, and records {owner, request_id}
// here. A queued search checks the record when it is taken and answers
// `cancelled` without opening the envelope or querying the index; a recall that
// is already running checks again once its query embedding is ready, before it
// takes the index lock. A query already inside SQLite runs to the end.
TASK_CHAIN_SEARCH_CANCEL_MAX :: 256

@(private = "file")
Task_Chain_Search_Cancel :: struct {
	key: string,
	at_ms: i64,
}

@(private = "file")
task_chain_search_cancel_mu: sync.Mutex
@(private = "file")
task_chain_search_cancels: [dynamic]Task_Chain_Search_Cancel

@(private = "file")
task_chain_search_cancel_now_ms :: proc() -> i64 {
	return time.to_unix_nanoseconds(time.now()) / 1_000_000
}

// Owner and request id joined by NUL, which neither can contain.
task_chain_search_cancel_key :: proc(owner_user_id, request_id: string, allocator := context.temp_allocator) -> string {
	if owner_user_id == "" || request_id == "" do return ""
	return strings.concatenate({owner_user_id, "\x00", request_id}, allocator)
}

@(private = "file")
task_chain_search_cancel_prune_locked :: proc(now_ms: i64) {
	for i := 0; i < len(task_chain_search_cancels); {
		if now_ms - task_chain_search_cancels[i].at_ms > contracts.TASK_CHAIN_SEARCH_CANCEL_TTL_MS {
			delete(task_chain_search_cancels[i].key, runtime.default_allocator())
			ordered_remove(&task_chain_search_cancels, i)
		} else {
			i += 1
		}
	}
}

task_chain_search_cancel_note :: proc(owner_user_id, request_id: string, now_ms: i64 = 0) {
	key := task_chain_search_cancel_key(owner_user_id, request_id)
	if key == "" do return
	now := now_ms if now_ms != 0 else task_chain_search_cancel_now_ms()
	sync.mutex_lock(&task_chain_search_cancel_mu)
	defer sync.mutex_unlock(&task_chain_search_cancel_mu)
	task_chain_search_cancel_prune_locked(now)
	for entry in task_chain_search_cancels do if entry.key == key do return
	if task_chain_search_cancels.allocator.procedure == nil do task_chain_search_cancels.allocator = runtime.default_allocator()
	if len(task_chain_search_cancels) >= TASK_CHAIN_SEARCH_CANCEL_MAX {
		delete(task_chain_search_cancels[0].key, runtime.default_allocator())
		ordered_remove(&task_chain_search_cancels, 0)
	}
	append(&task_chain_search_cancels, Task_Chain_Search_Cancel{key = strings.clone(key, runtime.default_allocator()), at_ms = now})
}

task_chain_search_cancel_requested :: proc(owner_user_id, request_id: string, now_ms: i64 = 0) -> bool {
	key := task_chain_search_cancel_key(owner_user_id, request_id)
	if key == "" do return false
	now := now_ms if now_ms != 0 else task_chain_search_cancel_now_ms()
	sync.mutex_lock(&task_chain_search_cancel_mu)
	defer sync.mutex_unlock(&task_chain_search_cancel_mu)
	task_chain_search_cancel_prune_locked(now)
	for entry in task_chain_search_cancels do if entry.key == key do return true
	return false
}

// For tests.
task_chain_search_cancel_reset :: proc() {
	sync.mutex_lock(&task_chain_search_cancel_mu)
	defer sync.mutex_unlock(&task_chain_search_cancel_mu)
	for entry in task_chain_search_cancels do delete(entry.key, runtime.default_allocator())
	clear(&task_chain_search_cancels)
}

// Inline on the reader. No reply: the cancelled search answers for itself.
bridge_task_chain_search_handle_cancel :: proc(conn: ^ws.Connection, text: string) {
	request_id := extract_json_string(text, "request_id", ""); defer delete(request_id)
	owner_user_id := extract_json_string(text, "owner_user_id", ""); defer delete(owner_user_id)
	bridge_id := extract_json_string(text, "bridge_id", ""); defer delete(bridge_id)
	if request_id == "" || len(request_id) > 128 || owner_user_id == "" || bridge_id != bridge_config.daemon_id do return
	task_chain_search_cancel_note(owner_user_id, request_id)
}
