package main

import "core:encoding/json"
import "core:os"
import "core:strconv"
import "core:thread"
import "core:time"
import "core:sync"
import contracts "odin_test:contracts"
import httpc "odin_test:lib/httpc"
import platform "odin_test:hub/platform"

bridge_memory_archive_next_ns: i64
bridge_memory_archive_running: bool

// The heartbeat only starts the sweep. HTTP runs off the socket thread; a
// disconnect can fail a sweep without blocking messages or agent launch.
bridge_memory_archive_tick :: proc(now_ns: i64) {
	if bridge_hub_is_enroll_only_runtime() || now_ns < sync.atomic_load(&bridge_memory_archive_next_ns) do return
	if _, ok := sync.atomic_compare_exchange_strong(&bridge_memory_archive_running, false, true); !ok do return
	if thread.create_and_start(bridge_memory_archive_worker, self_cleanup = true) == nil {
		sync.atomic_store(&bridge_memory_archive_running, false)
	}
}

bridge_memory_archive_eligible :: proc(m: contracts.Memory_Archive_Metadata, now: time.Time, unused_days: int) -> bool {
	if m.status == "superseded" do return true
	if m.status != "active" || m.retrieved != 0 || m.cited != 0 do return false
	created, valid := platform.parse_rfc3339_utc(m.created_at)
	return valid && time.diff(created, now) >= time.Duration(clamp(unused_days, 1, 3650)) * 24 * time.Hour
}

bridge_memory_archive_worker :: proc() {
	defer sync.atomic_store(&bridge_memory_archive_running, false)
	credential := bridge_credential_snapshot()
	defer delete(credential)
	now := time.now()
	// Transient failures retry on a later heartbeat, never per socket tick.
	next := time.time_add(now, time.Hour)
	defer sync.atomic_store(&bridge_memory_archive_next_ns, time.to_unix_nanoseconds(next))
	if credential == "" do return
	days := contracts.MEMORY_ARCHIVE_DEFAULT_DAYS
	if raw, exists := os.lookup_env("HEIMDALL_MEMORY_ARCHIVE_UNUSED_DAYS", context.temp_allocator); exists {
		if n, ok := strconv.parse_i64(raw, 10); ok && n >= 1 && n <= 3650 do days = int(n)
	}
	if bridge_memory_archive_sweep(now, days, credential) do next = time.time_add(now, 24 * time.Hour)
}

bridge_memory_archive_sweep :: proc(now: time.Time, days: int, credential: string, fetch: Bridge_Hub_Fetch = bridge_hub_http_send) -> bool {
	after := ""
	for {
		req := httpc.Request{method = .GET, url = bridge_hub_url(), path = {"api", "v1", "bridge", "memory-archive-suggestions"},
			query = {{"after_id", after}}, headers = {httpc.bearer(credential)}, timeout_ms = 5_000}
		resp, err := fetch(req)
		defer httpc.response_destroy(&resp)
		if err != .None || resp.status != 200 do return false
		envelope: struct {data: contracts.Memory_Archive_Page}
		if json.unmarshal_string(httpc.text(resp), &envelope, allocator = context.temp_allocator) != nil do return false
		picked := make([dynamic]contracts.Memory_Archive_Metadata, context.temp_allocator)
		for m in envelope.data.memories {
			if !bridge_memory_archive_eligible(m, now, days) do continue
			append(&picked, contracts.Memory_Archive_Metadata{memory_id = m.memory_id, status = m.status, updated_at = m.updated_at})
		}
		if len(picked) > 0 {
			req.method = .POST
			req.query = nil
			req.body = httpc.json_body(contracts.Memory_Archive_Suggestions{memories = picked[:]})
			post, post_err := fetch(req)
			defer httpc.response_destroy(&post)
			if post_err != .None || post.status != 200 do return false
		}
		if envelope.data.next_id == "" do return true
		if envelope.data.next_id <= after do return false
		after = envelope.data.next_id
	}
}
