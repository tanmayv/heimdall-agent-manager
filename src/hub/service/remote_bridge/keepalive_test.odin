package remote_bridge

// E8-F1: the hub keepalive. Real SQLite; a fake Worker through the C1.2 send seam that
// counts status reads per owner (path segment 2).

import "core:fmt"
import "core:sync"
import "core:testing"
import domain "odin_test:hub/domain"
import sqlite "odin_test:hub/repository/sqlite"
import httpc "odin_test:lib/httpc"

@(private = "file")
Ka_Worker :: struct {
	mu:    sync.Mutex,
	reads: map[string]int, // owner -> status reads
	other: int,            // calls that were not status reads
	down:  bool,           // every call fails (503)
	sends: int,            // every exchange, including failed ones
	max_timeout: int,      // the largest timeout_ms seen
}

@(private = "file")
ka_send :: proc(ctx: rawptr, req: httpc.Request) -> (int, string, bool, httpc.Error) {
	w := (^Ka_Worker)(ctx)
	sync.mutex_lock(&w.mu)
	defer sync.mutex_unlock(&w.mu)
	w.sends += 1
	w.max_timeout = max(w.max_timeout, req.timeout_ms)
	if w.down do return 503, `{"error":"unavailable"}`, true, .None
	if req.path[len(req.path) - 1] != "status" {
		w.other += 1
		return 200, `{"state":"stopped"}`, true, .None
	}
	w.reads[req.path[2]] += 1
	return 200, `{"state":"running","start_id":"s1","boot_verifier":"v","enrolled":true,"state_lost":false,"last_restore":"none","generation":1}`, true, .None
}

@(private = "file")
ka_no_sleep :: proc(ctx: rawptr, ms: int) {}

@(private = "file")
Ka_Env :: struct {
	f:    ^Fixture,
	fake: Ka_Worker,
	w:    Worker_Client,
}

@(private = "file")
KA_CONNECTED :: domain.User_ID("usr_ka_connected")
@(private = "file")
KA_STARTING :: domain.User_ID("usr_ka_starting")
@(private = "file")
KA_SLEEPING :: domain.User_ID("usr_ka_sleeping")
@(private = "file")
KA_DRAINING :: domain.User_ID("usr_ka_draining")

// ka_env: four enrolled owners, one in each active state.
@(private = "file")
ka_env :: proc(t: ^testing.T) -> ^Ka_Env {
	e := new(Ka_Env)
	e.f = fixture(t)
	e.fake.reads = make(map[string]int)
	paths := [4]struct {
		owner: domain.User_ID,
		steps: []domain.Remote_Bridge_State,
	}{
		{KA_CONNECTED, {.Connected}},
		{KA_STARTING, {.Starting}},
		{KA_SLEEPING, {}},
		{KA_DRAINING, {.Connected, .Draining}},
	}
	for p, i in paths {
		bridge_id := fmt.tprintf("brg_ka%d", i)
		q := fmt.tprintf("INSERT INTO bridges (bridge_id, owner_user_id, label, hub_url, status, bridge_token_hash, created_at, updated_at) VALUES ('%s', '%s', 'box', 'https://hub', 'offline', 'h', 't', 't');", bridge_id, string(p.owner))
		testing.expect(t, sqlite.exec(&e.f.conn, q), "insert bridge")
		testing.expect_value(t, on_enrolled(&e.f.svc, p.owner, bridge_id).code, domain.Error_Code.None)
		for to in p.steps {
			_, err := transition(&e.f.svc, {owner = p.owner, to = to, reason = "setup", actor_kind = .System})
			testing.expect_value(t, err.code, domain.Error_Code.None)
		}
	}
	e.w = new_worker_client("https://rb.example.test", "hubkey-0123456789abcdef0123456789abcdef")
	e.w.send, e.w.send_ctx, e.w.sleep = ka_send, &e.fake, ka_no_sleep
	return e
}

@(private = "file")
ka_env_destroy :: proc(e: ^Ka_Env) {
	keepalive_state_destroy(&e.f.svc)
	status_state_destroy(&e.f.svc)
	worker_client_destroy(&e.w)
	delete(e.fake.reads)
	sqlite.close(&e.f.conn)
	free(e)
}

// ka_at sets the clock to T0 (08:00:00Z) + secs (within the same day).
@(private = "file")
ka_at :: proc(e: ^Ka_Env, secs: int) {
	s := 8 * 3600 + secs
	e.f.now = fmt.tprintf("2026-12-22T%02d:%02d:%02dZ", s / 3600, (s / 60) % 60, s % 60)
}

@(private = "file")
ka_reads :: proc(e: ^Ka_Env, owner: domain.User_ID) -> int {
	return e.fake.reads[string(owner)]
}

// A connected or starting bridge is read every 5 min across a reaper cadence of 20 s;
// a sleeping or draining one never (the keepalive must not keep an unwanted container).
@(test)
test_keepalive_reads_connected_and_starting_bridges_every_5_minutes :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	e := ka_env(t)
	defer ka_env_destroy(e)
	last_read := [2]int{-1, -1}
	max_gap := [2]int{}
	owners := [2]domain.User_ID{KA_CONNECTED, KA_STARTING}
	for secs := 0; secs <= 2 * 3600; secs += 20 {
		ka_at(e, secs)
		before := [2]int{ka_reads(e, owners[0]), ka_reads(e, owners[1])}
		_, err := keepalive_all(&e.f.svc, &e.w)
		testing.expect_value(t, err.code, domain.Error_Code.None)
		for o, i in owners {
			if ka_reads(e, o) == before[i] do continue
			if last_read[i] >= 0 do max_gap[i] = max(max_gap[i], secs - last_read[i])
			last_read[i] = secs
		}
	}
	for o, i in owners {
		testing.expectf(t, ka_reads(e, o) == 25, "%s: one read at the start, then every 5 min for 2 h (got %d)", o, ka_reads(e, o))
		testing.expectf(t, max_gap[i] <= 5 * 60, "%s: at most 5 min between reads (got %d s)", o, max_gap[i])
	}
	testing.expect_value(t, ka_reads(e, KA_SLEEPING), 0)
	testing.expect_value(t, ka_reads(e, KA_DRAINING), 0)
	testing.expect_value(t, e.fake.other, 0) // only status reads, never start or stop
}

// A bridge that stops being wanted is no longer read; one that comes back is read at once.
@(test)
test_keepalive_ends_when_a_bridge_leaves_connected_and_restarts_when_it_returns :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	e := ka_env(t)
	defer ka_env_destroy(e)
	ka_at(e, 0)
	keepalive_all(&e.f.svc, &e.w)
	testing.expect_value(t, ka_reads(e, KA_CONNECTED), 1)
	_, err := transition(&e.f.svc, {owner = KA_CONNECTED, to = .Sleeping, reason = "test", actor_kind = .System})
	testing.expect_value(t, err.code, domain.Error_Code.None)
	for secs := 20; secs <= 3600; secs += 20 {
		ka_at(e, secs)
		keepalive_all(&e.f.svc, &e.w)
	}
	testing.expect_value(t, ka_reads(e, KA_CONNECTED), 1) // an hour asleep: no reads
	_, err = transition(&e.f.svc, {owner = KA_CONNECTED, to = .Connected, reason = "test", actor_kind = .System})
	testing.expect_value(t, err.code, domain.Error_Code.None)
	ka_at(e, 3620)
	keepalive_all(&e.f.svc, &e.w)
	testing.expect_value(t, ka_reads(e, KA_CONNECTED), 2) // read at once after coming back
}

// A keepalive read that the shared status limit refuses is retried on the next sweep,
// not 5 min later; a disabled Worker client makes no calls.
@(test)
test_keepalive_retries_after_the_status_limit_and_skips_a_disabled_worker :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	e := ka_env(t)
	defer ka_env_destroy(e)
	ka_at(e, 0)
	_, ok, limited := read_status(&e.f.svc, KA_CONNECTED, &e.w, .Report) // another purpose read just now
	testing.expect(t, ok && !limited, "report read made")
	n, _ := keepalive_all(&e.f.svc, &e.w)
	testing.expect_value(t, n, 1) // only the starting owner: the connected one is rate limited
	testing.expect_value(t, ka_reads(e, KA_CONNECTED), 1)
	ka_at(e, 20)
	keepalive_all(&e.f.svc, &e.w)
	testing.expect_value(t, ka_reads(e, KA_CONNECTED), 2) // retried on the next sweep

	off := new_worker_client("", "")
	defer worker_client_destroy(&off)
	ka_at(e, 3600)
	n, _ = keepalive_all(&e.f.svc, &off)
	testing.expect_value(t, n, 0)
}

// A Worker outage costs the reaper little: each keepalive read is one attempt with a
// short timeout, a sweep stops after 2 unanswered reads, and the owners it skipped are
// read on the following sweeps (E8-F1 review).
@(test)
test_keepalive_bounds_the_cost_of_a_worker_outage_per_sweep :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	e := ka_env(t)
	defer ka_env_destroy(e)
	extra := [4]domain.User_ID{"usr_ka_x0", "usr_ka_x1", "usr_ka_x2", "usr_ka_x3"}
	for o, i in extra {
		bridge_id := fmt.tprintf("brg_kax%d", i)
		q := fmt.tprintf("INSERT INTO bridges (bridge_id, owner_user_id, label, hub_url, status, bridge_token_hash, created_at, updated_at) VALUES ('%s', '%s', 'box', 'https://hub', 'offline', 'h', 't', 't');", bridge_id, string(o))
		testing.expect(t, sqlite.exec(&e.f.conn, q), "insert bridge")
		testing.expect_value(t, on_enrolled(&e.f.svc, o, bridge_id).code, domain.Error_Code.None)
		_, err := transition(&e.f.svc, {owner = o, to = .Connected, reason = "setup", actor_kind = .System})
		testing.expect_value(t, err.code, domain.Error_Code.None)
	}
	e.fake.down = true
	// Six owners are due (connected + starting + 4 extra). Each sweep makes at most 2
	// single-attempt exchanges, so all six are tried within three sweeps.
	for sweep in 0 ..< 3 {
		ka_at(e, sweep * 20)
		before := e.fake.sends
		n, _ := keepalive_all(&e.f.svc, &e.w)
		testing.expectf(t, e.fake.sends - before == 2 && n == 2, "sweep %d: 2 exchanges (got %d)", sweep, e.fake.sends - before)
	}
	ka_at(e, 60)
	n, _ := keepalive_all(&e.f.svc, &e.w)
	testing.expect_value(t, n, 0) // every owner was tried; the next reads are 5 min out
	testing.expect_value(t, e.fake.max_timeout, KEEPALIVE_TIMEOUT_MS)
	testing.expect_value(t, e.w.max_attempts, WORKER_MAX_ATTEMPTS) // the shared client is untouched
	// The Worker comes back: the next round reads everyone again.
	e.fake.down = false
	ka_at(e, 5 * 60 + 40)
	n, _ = keepalive_all(&e.f.svc, &e.w)
	testing.expect_value(t, n, 6)
}
