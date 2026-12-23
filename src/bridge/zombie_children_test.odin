#+build darwin, linux
package main

import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:testing"
import "core:time"
import contracts "odin_test:contracts"

// Serializes tests that create, or assert on, children of the test process
// (the zombie fixture below, RT1's no-new-children check).
bridge_test_children_mutex: sync.Mutex

@(private = "file")
zombie_test_sample_has :: proc(z: Zombie_Children, pid: posix.pid_t) -> bool {
	for i in 0 ..< z.sample_len do if z.sample[i].pid == i32(pid) do return true
	return false
}

// REQ-ZL-2: a child that exited and was deliberately not waited for is counted
// as a zombie of this process, and stops being one once its exact pid is reaped.
// The counter itself forks nothing and reaps nothing.
@(test)
test_zombie_children_count_sees_known_zombie :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_children_mutex)
	defer sync.mutex_unlock(&bridge_test_children_mutex)

	pid := posix.fork()
	if pid == 0 do posix._exit(0)
	if !testing.expect(t, pid > 0, "fork") do return
	reaped := false
	defer if !reaped {
		status: i32
		for posix.waitpid(pid, &status, {}) == -1 && posix.errno() == .EINTR {}
	}

	// The child exits on its own; poll until it is a zombie (bounded).
	seen: Zombie_Children
	ok := false
	deadline := time.tick_now()._nsec + i64(5 * time.Second)
	for time.tick_now()._nsec < deadline {
		seen, ok = bridge_zombie_children_count(context.temp_allocator)
		if !ok || zombie_test_sample_has(seen, pid) do break
		time.sleep(10 * time.Millisecond)
	}
	testing.expect(t, ok, "zombie children listed")
	testing.expectf(t, zombie_test_sample_has(seen, pid), "zombie child %d counted (count %d, sample %d)", pid, seen.count, seen.sample_len)
	testing.expect(t, seen.count >= 1, "count includes the zombie")

	// The stats tick reports it as a field.
	st: Heartbeat_Stats
	limiter: Zombie_Warn_Limiter
	heartbeat_stats_collect_zombies(&st, time.tick_now()._nsec, context.temp_allocator, &limiter)
	testing.expect(t, st.has_zombie_children, "stats carry zombie_children")
	testing.expect(t, st.zombie_children >= 1, "stats count the zombie")
	w := Bridge_Telemetry_Window{start = contracts.BRIDGE_TELEMETRY_WINDOW_MS * 100}
	st.ok = true
	bridge_telemetry_add_resources(&w, st)
	found_row := false
	for row in w.rows[:w.length] {
		if row.metric != "resource.zombie_children" do continue
		found_row = true
		testing.expect(t, row.max >= 1, "row carries the count")
		testing.expect(t, contracts.telemetry_bridge_row_valid(row), "row passes the Hub's bounds")
	}
	testing.expect(t, found_row, "resource.zombie_children row added")

	// Reap exactly the pid this test started; it is no longer counted.
	status: i32
	for posix.waitpid(pid, &status, {}) == -1 && posix.errno() == .EINTR {}
	reaped = true
	after, after_ok := bridge_zombie_children_count(context.temp_allocator)
	testing.expect(t, after_ok, "listed after reap")
	// Other tests' short-lived children may come and go, so only this pid is asserted.
	testing.expect(t, !zombie_test_sample_has(after, pid), "reaped child no longer counted")
}

// REQ-ZL-2: the warning fires only above the threshold, at most once per
// interval, names only the count on the wire, and lists pids locally.
@(test)
test_zombie_children_warning_rate_limited :: proc(t: ^testing.T) {
	limiter: Zombie_Warn_Limiter
	t0 := i64(1_000_000_000)
	testing.expect(t, !zombie_children_warn_due(&limiter, BRIDGE_ZOMBIE_CHILDREN_WARN_THRESHOLD, t0), "at the threshold: no warning")
	testing.expect(t, zombie_children_warn_due(&limiter, BRIDGE_ZOMBIE_CHILDREN_WARN_THRESHOLD + 1, t0), "over the threshold: warns")
	testing.expect(t, !zombie_children_warn_due(&limiter, 500, t0 + i64(time.Minute)), "within the interval: silent")
	testing.expect(t, !zombie_children_warn_due(&limiter, 500, t0 + i64(BRIDGE_ZOMBIE_CHILDREN_WARN_INTERVAL) - 1), "just before the interval ends: silent")
	testing.expect(t, zombie_children_warn_due(&limiter, 17, t0 + i64(BRIDGE_ZOMBIE_CHILDREN_WARN_INTERVAL)), "after the interval: warns again")
	testing.expect(t, !zombie_children_warn_due(&limiter, 0, t0 + 10 * i64(BRIDGE_ZOMBIE_CHILDREN_WARN_INTERVAL)), "no zombies: never warns")

	z: Zombie_Children
	for i in 0 ..< 20 do zombie_children_note(&z, i32(4000 + i), transmute([]u8)string("ps"))
	testing.expect_value(t, z.count, 20)
	testing.expect_value(t, z.sample_len, BRIDGE_ZOMBIE_CHILDREN_DETAIL_MAX)
	detail := zombie_children_detail(z, context.temp_allocator)
	testing.expect(t, strings.has_prefix(detail, "children=4000(ps),4001(ps),"), detail)
	testing.expect(t, strings.has_suffix(detail, "4007(ps) +12 more"), detail)

	// The warning goes through blog: one entry, code + count only.
	sync.mutex_lock(&bridge_test_config_mutex)
	defer sync.mutex_unlock(&bridge_test_config_mutex)
	prev := bridge_heartbeat_stats_enabled()
	defer bridge_heartbeat_stats_set_enabled(prev)
	bridge_heartbeat_stats_set_enabled(true)
	blog_reset(&blog_ring)
	defer blog_reset(&blog_ring)

	warn_limiter: Zombie_Warn_Limiter
	quiet := Zombie_Children{count = BRIDGE_ZOMBIE_CHILDREN_WARN_THRESHOLD}
	testing.expect(t, !bridge_zombie_children_check(quiet, t0, &warn_limiter), "threshold sample does not warn")
	testing.expect_value(t, blog_pending_count(&blog_ring), 0)
	testing.expect(t, bridge_zombie_children_check(z, t0, &warn_limiter), "leak sample warns")
	testing.expect(t, !bridge_zombie_children_check(z, t0 + i64(time.Second), &warn_limiter), "repeat is rate-limited")
	batch, dropped := blog_take_batch(&blog_ring, context.temp_allocator)
	testing.expect_value(t, dropped, u32(0))
	if !testing.expect_value(t, len(batch), 1) do return
	e := batch[0]
	testing.expect_value(t, e.level, Blog_Level.Warn)
	testing.expect_value(t, e.code, Blog_Code.zombie_children_high)
	testing.expect_value(t, e.count, u32(1))
	testing.expect_value(t, e.n_fields, u8(1))
	testing.expect_value(t, e.fields[0].key, Blog_Key.zombies)
	testing.expect_value(t, e.fields[0].int_value, i64(20))
	testing.expect_value(t, contracts.bridge_log_code_name(e.code), "zombie_children_high")
}
