package sqlite

// REQ-TTU-2: task-level token usage recording (agent_apply_token_frame_sqlite,
// migration task_token_usage_001). Plan sections 4.1, 4.3 and 5.

import "core:fmt"
import "core:strings"
import "core:testing"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"

@(private = "file")
TTF_CHAIN :: "chain_ttf"

@(private = "file")
Ttf :: struct {
	conn: Conn,
	impl: Agent_Repo_SQLite,
	repo: iface.Agent_Repository,
	clock: int,
}

@(private = "file")
ttf_setup :: proc(t: ^testing.T, f: ^Ttf, instances: ..string) -> bool {
	opened, ok := tmpl_clone_migrated(t)
	f.conn = opened
	if !ok do return false
	f.repo = new_agent_repository(&f.impl, &f.conn)
	for id in instances do if !ttf_instance(t, f, id) do return false
	return true
}

@(private = "file")
ttf_instance :: proc(t: ^testing.T, f: ^Ttf, id: string, run_count := 1000) -> bool {
	saved, stored, err := iface.agent_save_instance(&f.repo, domain.Agent_Instance{agent_instance_id = id, owner_user_id = "owner", agent_id = fmt.tprintf("agt_%s", id), bridge_id = "brg_ttf",
		provider = "claude", model = "opus", chain_id = TTF_CHAIN, runtime_status = "running", run_count = run_count, created_at = "2026-12-23T10:00:00Z", updated_at = "2026-12-23T10:00:00Z"})
	testing.expect(t, stored, err.message)
	// The saved row borrows the input; only the defaulted transport is allocated.
	if saved.runtime_transport != "" do delete(saved.runtime_transport)
	return stored
}

// ttf_usage is a run's cumulative usage with consumption: total tokens split
// over uncached input and cache read; cost = total micro-USD.
@(private = "file")
ttf_usage :: proc(run: int, total: i64, epoch := "ep1", tools: i64 = 0) -> domain.Agent_Token_Usage {
	raw := fmt.tprintf(`{{"tool_calls":%d,"est_tokens_total":0,"run_count":%d,"consumption":{{"input":%d,"cache_read":%d,"cache_write":0,"output":0,"reasoning":0,"requests":1,"cost_usd_micros":%d,"epoch":"%s"}}}}`,
		tools, run, total - total / 4, total / 4, total, epoch)
	u, ok := domain.agent_token_usage_from_json(raw)
	assert(ok, raw)
	return u
}

// ttf_legacy is a run's usage from a bridge that reports no consumption.
@(private = "file")
ttf_legacy :: proc(run: int, context_tokens, output: i64) -> domain.Agent_Token_Usage {
	raw := fmt.tprintf(`{{"tool_calls":1,"est_tokens_total":0,"context_tokens":%d,"output_tokens_total":%d,"run_count":%d}}`, context_tokens, output, run)
	u, ok := domain.agent_token_usage_from_json(raw)
	assert(ok, raw)
	return u
}

@(private = "file")
ttf_claim :: proc(task: string, attempt := 1, kind := "work") -> Maybe(domain.Task_Token_Claim) {
	return domain.Task_Token_Claim{task_id = task, attempt_no = attempt, kind = kind}
}

@(private = "file")
Ttf_Frame_Opts :: struct {
	snapshot:    Maybe(domain.Agent_Token_Usage),
	final:       Maybe(domain.Agent_Token_Usage),
	claim:       Maybe(domain.Task_Token_Claim),
	coordinator: bool,
	activity:    string,
}

@(private = "file")
ttf_frame :: proc(f: ^Ttf, instance_id: string, o: Ttf_Frame_Opts) -> iface.Agent_Token_Frame {
	f.clock += 1
	frame := iface.Agent_Token_Frame{instance_id = instance_id, bridge_id = "brg_ttf", claim = o.claim, coordinator = o.coordinator,
		activity_status = o.activity if o.activity != "" else "busy", now = fmt.tprintf("2026-12-23T11:%02d:%02dZ", (f.clock / 60) % 60, f.clock % 60)}
	if s, ok := o.snapshot.?; ok {
		frame.has_snapshot, frame.snapshot = true, s
		frame.snapshot_json = domain.agent_token_usage_json(s, context.temp_allocator)
	}
	if fin, ok := o.final.?; ok && fin.run_count > 0 do frame.has_final, frame.final = true, fin
	return frame
}

@(private = "file")
ttf_apply :: proc(t: ^testing.T, f: ^Ttf, instance_id: string, o: Ttf_Frame_Opts, loc := #caller_location) -> iface.Agent_Token_Frame_Result {
	res, err := iface.agent_apply_token_frame(&f.repo, ttf_frame(f, instance_id, o))
	testing.expect(t, err.code == .None, err.message, loc = loc)
	return res
}

@(private = "file")
ttf_int :: proc(f: ^Ttf, query: string) -> i64 {
	stmt: sqlite3_stmt
	if sqlite3_prepare_v2(f.conn.db, strings.clone_to_cstring(query, context.temp_allocator), -1, &stmt, nil) != SQLITE_OK do return -999_999
	defer sqlite3_finalize(stmt)
	if sqlite3_step(stmt) != SQLITE_ROW do return -999_998
	return sqlite3_column_int64(stmt, 0)
}

@(private = "file")
TTF_BUCKET_TOKENS :: "COALESCE(SUM(input_uncached + cache_read + cache_write + consumed_output + legacy_tokens), 0)"

// ttf_bucket is a bucket's total tokens (0 when the row does not exist).
@(private = "file")
ttf_bucket :: proc(f: ^Ttf, task: string, attempt: int, role: string, instance_id: string) -> i64 {
	return ttf_int(f, fmt.tprintf("SELECT %s FROM task_token_usage WHERE task_id = '%s' AND attempt_no = %d AND role = '%s' AND agent_instance_id = '%s';", TTF_BUCKET_TOKENS, task, attempt, role, instance_id))
}

@(private = "file")
ttf_rows :: proc(f: ^Ttf, where_ := "1") -> i64 {
	return ttf_int(f, fmt.tprintf("SELECT count(*) FROM task_token_usage WHERE %s;", where_))
}

@(private = "file")
ttf_instance_buckets :: proc(f: ^Ttf, instance_id: string) -> i64 {
	return ttf_int(f, fmt.tprintf("SELECT %s FROM task_token_usage WHERE agent_instance_id = '%s';", TTF_BUCKET_TOKENS, instance_id))
}

// ttf_reset_excess: the instance's total plus its open readings (tokens), the
// figure REQ-TTU-3 reports as reconciliation.reset_excess.
@(private = "file")
ttf_reset_excess :: proc(f: ^Ttf, instance_id: string) -> i64 {
	inst := ttf_int(f, fmt.tprintf("SELECT token_reset_excess_input_uncached + token_reset_excess_cache_read + token_reset_excess_cache_write + token_reset_excess_consumed_output FROM agent_instances WHERE agent_instance_id = '%s';", instance_id))
	open := ttf_int(f, fmt.tprintf("SELECT COALESCE(SUM(reset_input_uncached + reset_cache_read + reset_cache_write + reset_consumed_output), 0) FROM agent_token_readings WHERE agent_instance_id = '%s';", instance_id))
	return inst + open
}

@(private = "file")
ttf_lifetime :: proc(t: ^testing.T, f: ^Ttf, instance_id: string) -> domain.Task_Token_Figures {
	inst, found, err := iface.agent_get_instance(&f.repo, instance_id)
	testing.expect(t, found, err.message)
	defer domain.agent_instance_destroy(&inst)
	return domain.task_token_figures_from_chain(domain.chain_token_instance_from(inst).lifetime)
}

@(private = "file")
ttf_counted :: proc(t: ^testing.T, f: ^Ttf, instance_id: string) -> (has: bool, last_run: int) {
	inst, found, err := iface.agent_get_instance(&f.repo, instance_id)
	testing.expect(t, found, err.message)
	defer domain.agent_instance_destroy(&inst)
	return inst.has_token_totals, inst.token_totals_last_run
}

@(private = "file")
ttf_reading_exists :: proc(f: ^Ttf, instance_id: string, run: int) -> bool {
	return ttf_int(f, fmt.tprintf("SELECT count(*) FROM agent_token_readings WHERE agent_instance_id = '%s' AND run_count = %d;", instance_id, run)) == 1
}

@(test)
test_ttf_one_run_across_two_claims_splits :: proc(t: ^testing.T) {
	f: Ttf
	if !ttf_setup(t, &f, "inst_w") do return
	defer close(&f.conn)
	ttf_apply(t, &f, "inst_w", {snapshot = ttf_usage(1, 100), claim = ttf_claim("task_a")})
	// The same process is granted the next task (a nudge in the same run).
	ttf_apply(t, &f, "inst_w", {snapshot = ttf_usage(1, 250), claim = ttf_claim("task_b")})
	ttf_apply(t, &f, "inst_w", {snapshot = ttf_usage(1, 300), claim = ttf_claim("task_b")})
	testing.expect_value(t, ttf_bucket(&f, "task_a", 1, "work", "inst_w"), 100)
	testing.expect_value(t, ttf_bucket(&f, "task_b", 1, "work", "inst_w"), 200)
	// Rework raises the attempt: a new bucket for the same task.
	ttf_apply(t, &f, "inst_w", {snapshot = ttf_usage(1, 340), claim = ttf_claim("task_b", 2)})
	testing.expect_value(t, ttf_bucket(&f, "task_b", 2, "work", "inst_w"), 40)
	testing.expect_value(t, ttf_bucket(&f, "task_b", 1, "work", "inst_w"), 200)
	// Every bucket carries the instance's chain, owner and agent.
	testing.expect_value(t, ttf_rows(&f, "chain_id = 'chain_ttf' AND owner_user_id = 'owner' AND agent_id = 'agt_inst_w'"), 3)
	// Cost and the channels follow the tokens.
	testing.expect_value(t, ttf_int(&f, "SELECT SUM(cost_usd_micros) FROM task_token_usage;"), 340)
	testing.expect_value(t, ttf_int(&f, "SELECT SUM(cache_read) FROM task_token_usage WHERE task_id = 'task_a';"), 25)
}

@(test)
test_ttf_worker_then_reviewer_lands_in_work_and_review_rows :: proc(t: ^testing.T) {
	f: Ttf
	if !ttf_setup(t, &f, "inst_w") do return
	defer close(&f.conn)
	ttf_apply(t, &f, "inst_w", {snapshot = ttf_usage(1, 100), claim = ttf_claim("task_1")})
	ttf_apply(t, &f, "inst_w", {snapshot = ttf_usage(1, 160), claim = ttf_claim("task_2", 3, "review")})
	testing.expect_value(t, ttf_bucket(&f, "task_1", 1, "work", "inst_w"), 100)
	testing.expect_value(t, ttf_bucket(&f, "task_2", 3, "review", "inst_w"), 60)
	testing.expect_value(t, ttf_rows(&f, "task_id = 'task_2' AND role = 'work'"), 0)
	testing.expect_value(t, ttf_rows(&f, "task_id = 'task_1' AND role = 'review'"), 0)
}

@(test)
test_ttf_two_reviewers_of_one_attempt_get_separate_rows :: proc(t: ^testing.T) {
	f: Ttf
	if !ttf_setup(t, &f, "inst_r1", "inst_r2") do return
	defer close(&f.conn)
	ttf_apply(t, &f, "inst_r1", {snapshot = ttf_usage(1, 70), claim = ttf_claim("task_x", 2, "review")})
	ttf_apply(t, &f, "inst_r2", {snapshot = ttf_usage(4, 30), claim = ttf_claim("task_x", 2, "review")})
	testing.expect_value(t, ttf_rows(&f, "task_id = 'task_x' AND attempt_no = 2 AND role = 'review'"), 2)
	testing.expect_value(t, ttf_bucket(&f, "task_x", 2, "review", "inst_r1"), 70)
	testing.expect_value(t, ttf_bucket(&f, "task_x", 2, "review", "inst_r2"), 30)
	testing.expect_value(t, ttf_int(&f, "SELECT count(DISTINCT agent_id) FROM task_token_usage WHERE task_id = 'task_x';"), 2)
}

@(test)
test_ttf_replayed_frame_adds_nothing :: proc(t: ^testing.T) {
	f: Ttf
	if !ttf_setup(t, &f, "inst_w") do return
	defer close(&f.conn)
	frame := Ttf_Frame_Opts{snapshot = ttf_usage(1, 100), claim = ttf_claim("task_a")}
	first := ttf_apply(t, &f, "inst_w", frame)
	testing.expect(t, first.snapshot_saved && first.attributed)
	for _ in 0 ..< 3 {
		again := ttf_apply(t, &f, "inst_w", frame)
		testing.expect(t, !again.snapshot_saved && !again.attributed, "a replay writes nothing")
	}
	testing.expect_value(t, ttf_bucket(&f, "task_a", 1, "work", "inst_w"), 100)
	// A replayed final (and a stop retry) counts once.
	fin := Ttf_Frame_Opts{final = ttf_usage(1, 130), claim = ttf_claim("task_a")}
	testing.expect(t, ttf_apply(t, &f, "inst_w", fin).totals_added)
	testing.expect(t, !ttf_apply(t, &f, "inst_w", fin).totals_added)
	testing.expect_value(t, ttf_bucket(&f, "task_a", 1, "work", "inst_w"), 130)
	testing.expect_value(t, ttf_lifetime(t, &f, "inst_w").consumed_input + ttf_lifetime(t, &f, "inst_w").consumed_cache_read, 130)
}

@(test)
test_ttf_final_and_next_run_snapshot_in_one_frame :: proc(t: ^testing.T) {
	f: Ttf
	if !ttf_setup(t, &f, "inst_w") do return
	defer close(&f.conn)
	ttf_apply(t, &f, "inst_w", {snapshot = ttf_usage(1, 100), claim = ttf_claim("task_a")})
	// The hub restarted the agent: run 1's final and run 2's first snapshot in
	// one frame, with the claim on task_b now.
	res := ttf_apply(t, &f, "inst_w", {final = ttf_usage(1, 130), snapshot = ttf_usage(2, 20, "ep2"), claim = ttf_claim("task_b")})
	testing.expect(t, res.totals_added && res.snapshot_saved && res.attributed)
	testing.expect_value(t, ttf_bucket(&f, "task_a", 1, "work", "inst_w"), 130)
	testing.expect_value(t, ttf_bucket(&f, "task_b", 1, "work", "inst_w"), 20)
	testing.expect(t, !ttf_reading_exists(&f, "inst_w", 1), "a counted run's reading is closed")
	testing.expect(t, ttf_reading_exists(&f, "inst_w", 2))
	has, last := ttf_counted(t, &f, "inst_w")
	testing.expect(t, has && last == 1)
	life := domain.task_token_figures_total(ttf_lifetime(t, &f, "inst_w"))
	testing.expect_value(t, life, 150)
	testing.expect_value(t, ttf_instance_buckets(&f, "inst_w"), 150)
}

@(test)
test_ttf_promotion_adds_zero_and_replayed_final_after_it_adds_nothing :: proc(t: ^testing.T) {
	f: Ttf
	if !ttf_setup(t, &f, "inst_w") do return
	defer close(&f.conn)
	ttf_apply(t, &f, "inst_w", {snapshot = ttf_usage(1, 100), claim = ttf_claim("task_a")})
	// Run 1 ended without a final; run 2's snapshot promotes it.
	res := ttf_apply(t, &f, "inst_w", {snapshot = ttf_usage(2, 15, "ep2"), claim = ttf_claim("task_a")})
	testing.expect(t, res.totals_added, "the stale snapshot is promoted")
	testing.expect_value(t, ttf_bucket(&f, "task_a", 1, "work", "inst_w"), 115)
	testing.expect(t, !ttf_reading_exists(&f, "inst_w", 1))
	// A late final for the promoted run is refused by the totals guard.
	late := ttf_apply(t, &f, "inst_w", {final = ttf_usage(1, 999), claim = ttf_claim("task_b")})
	testing.expect(t, !late.totals_added && !late.attributed)
	testing.expect_value(t, ttf_bucket(&f, "task_a", 1, "work", "inst_w"), 115)
	testing.expect_value(t, ttf_rows(&f, "task_id = 'task_b'"), 0)
	testing.expect_value(t, domain.task_token_figures_total(ttf_lifetime(t, &f, "inst_w")), 115)
}

@(test)
test_ttf_replayed_final_after_reading_deletion_adds_nothing :: proc(t: ^testing.T) {
	f: Ttf
	if !ttf_setup(t, &f, "inst_w") do return
	defer close(&f.conn)
	ttf_apply(t, &f, "inst_w", {snapshot = ttf_usage(1, 100), claim = ttf_claim("task_a")})
	ttf_apply(t, &f, "inst_w", {final = ttf_usage(1, 120), claim = ttf_claim("task_a")})
	testing.expect(t, !ttf_reading_exists(&f, "inst_w", 1), "the reading is deleted when its run is counted")
	// Prune anything left for the run, then replay the final and an old snapshot.
	testing.expect(t, exec(&f.conn, "DELETE FROM agent_token_readings WHERE agent_instance_id = 'inst_w';"))
	testing.expect(t, !ttf_apply(t, &f, "inst_w", {final = ttf_usage(1, 120), claim = ttf_claim("task_a")}).attributed)
	testing.expect(t, !ttf_apply(t, &f, "inst_w", {snapshot = ttf_usage(1, 120), claim = ttf_claim("task_a")}).attributed, "a counted run's snapshot is never a first reading")
	testing.expect_value(t, ttf_bucket(&f, "task_a", 1, "work", "inst_w"), 120)
	testing.expect(t, !ttf_reading_exists(&f, "inst_w", 1))
}

@(test)
test_ttf_late_final_goes_to_its_runs_last_bucket :: proc(t: ^testing.T) {
	f: Ttf
	if !ttf_setup(t, &f, "inst_w") do return
	defer close(&f.conn)
	ttf_apply(t, &f, "inst_w", {snapshot = ttf_usage(1, 100), claim = ttf_claim("task_a")})
	// The final arrives after the instance was granted task_c: it belongs to
	// run 1, whose last delta went to task_a.
	res := ttf_apply(t, &f, "inst_w", {final = ttf_usage(1, 140), claim = ttf_claim("task_c")})
	testing.expect(t, res.totals_added && res.attributed)
	testing.expect_value(t, ttf_bucket(&f, "task_a", 1, "work", "inst_w"), 140)
	testing.expect_value(t, ttf_rows(&f, "task_id = 'task_c'"), 0)
}

@(test)
test_ttf_usage_after_review_post_and_handoff_stays_on_released_task :: proc(t: ^testing.T) {
	f: Ttf
	if !ttf_setup(t, &f, "inst_r", "inst_w") do return
	defer close(&f.conn)
	// review post deletes the reviewer's claim mid-turn; the rest of the run
	// (comment, chat reply) is the review's tail.
	ttf_apply(t, &f, "inst_r", {snapshot = ttf_usage(1, 100), claim = ttf_claim("task_r", 2, "review")})
	ttf_apply(t, &f, "inst_r", {snapshot = ttf_usage(1, 140)})
	ttf_apply(t, &f, "inst_r", {snapshot = ttf_usage(1, 150), activity = "idle"})
	testing.expect_value(t, ttf_bucket(&f, "task_r", 2, "review", "inst_r"), 150)
	ttf_apply(t, &f, "inst_r", {final = ttf_usage(1, 155)})
	testing.expect_value(t, ttf_bucket(&f, "task_r", 2, "review", "inst_r"), 155)
	// lease handoff deletes a worker's claim the same way.
	ttf_apply(t, &f, "inst_w", {snapshot = ttf_usage(3, 200), claim = ttf_claim("task_w", 1, "work")})
	ttf_apply(t, &f, "inst_w", {snapshot = ttf_usage(3, 260), activity = "idle"})
	testing.expect_value(t, ttf_bucket(&f, "task_w", 1, "work", "inst_w"), 260)
	// The next run of the same instance without a claim is not the tail.
	ttf_apply(t, &f, "inst_w", {final = ttf_usage(3, 260), snapshot = ttf_usage(4, 30, "ep4")})
	testing.expect_value(t, ttf_bucket(&f, "task_w", 1, "work", "inst_w"), 260)
	testing.expect_value(t, ttf_instance_buckets(&f, "inst_w"), 260)
}

@(test)
test_ttf_coordinator_after_submit_stays_until_idle :: proc(t: ^testing.T) {
	f: Ttf
	if !ttf_setup(t, &f, "inst_c") do return
	defer close(&f.conn)
	ttf_apply(t, &f, "inst_c", {snapshot = ttf_usage(1, 100), claim = ttf_claim("task_c"), coordinator = true})
	// Its submit deleted the claim; the turn goes on.
	ttf_apply(t, &f, "inst_c", {snapshot = ttf_usage(1, 130), coordinator = true})
	testing.expect_value(t, ttf_bucket(&f, "task_c", 1, "work", "inst_c"), 130)
	// The frame reporting idle still ends that turn, then the tail is cut.
	ttf_apply(t, &f, "inst_c", {snapshot = ttf_usage(1, 150), coordinator = true, activity = "idle"})
	testing.expect_value(t, ttf_bucket(&f, "task_c", 1, "work", "inst_c"), 150)
	ttf_apply(t, &f, "inst_c", {snapshot = ttf_usage(1, 190), coordinator = true})
	ttf_apply(t, &f, "inst_c", {snapshot = ttf_usage(1, 200), coordinator = true, activity = "idle"})
	testing.expect_value(t, ttf_bucket(&f, "task_c", 1, "work", "inst_c"), 150)
	// Its final's remainder is coordination too: no bucket.
	ttf_apply(t, &f, "inst_c", {final = ttf_usage(1, 230), coordinator = true})
	testing.expect_value(t, ttf_bucket(&f, "task_c", 1, "work", "inst_c"), 150)
	testing.expect_value(t, ttf_rows(&f), 1)
	// Chain (no task) = 230 - 150.
	testing.expect_value(t, domain.task_token_figures_total(ttf_lifetime(t, &f, "inst_c")) - ttf_instance_buckets(&f, "inst_c"), 80)
}

@(test)
test_ttf_instance_without_claim_writes_no_bucket_and_no_empty_task_row :: proc(t: ^testing.T) {
	f: Ttf
	if !ttf_setup(t, &f, "inst_n") do return
	defer close(&f.conn)
	ttf_apply(t, &f, "inst_n", {snapshot = ttf_usage(1, 100)})
	ttf_apply(t, &f, "inst_n", {snapshot = ttf_usage(1, 150), activity = "idle"})
	// A malformed claim (no task id, or an unknown kind) is no claim.
	ttf_apply(t, &f, "inst_n", {snapshot = ttf_usage(1, 170), claim = ttf_claim("")})
	ttf_apply(t, &f, "inst_n", {snapshot = ttf_usage(1, 180), claim = ttf_claim("task_z", 1, "coordinate")})
	ttf_apply(t, &f, "inst_n", {final = ttf_usage(1, 200)})
	testing.expect_value(t, ttf_rows(&f), 0)
	testing.expect(t, !ttf_reading_exists(&f, "inst_n", 1))
	testing.expect_value(t, domain.task_token_figures_total(ttf_lifetime(t, &f, "inst_n")), 200)
	// The table itself refuses an empty task id or an unknown role.
	testing.expect(t, !exec(&f.conn, "INSERT INTO task_token_usage (owner_user_id, chain_id, task_id, attempt_no, role, agent_instance_id, first_at, last_at) VALUES ('owner', 'c', '', 1, 'work', 'i', 'x', 'x');"))
	testing.expect(t, !exec(&f.conn, "INSERT INTO task_token_usage (owner_user_id, chain_id, task_id, attempt_no, role, agent_instance_id, first_at, last_at) VALUES ('owner', 'c', 't', 1, 'coordination', 'i', 'x', 'x');"))
	testing.expect_value(t, ttf_rows(&f, "task_id = ''"), 0)
}

@(test)
test_ttf_ledger_reset_keeps_buckets_and_records_reset_excess :: proc(t: ^testing.T) {
	f: Ttf
	if !ttf_setup(t, &f, "inst_w") do return
	defer close(&f.conn)
	ttf_apply(t, &f, "inst_w", {snapshot = ttf_usage(1, 100, "ep_a"), claim = ttf_claim("task_a")})
	// The bridge lost its ledger: same run, new epoch, lower counters.
	ttf_apply(t, &f, "inst_w", {snapshot = ttf_usage(1, 30, "ep_b"), claim = ttf_claim("task_a")})
	testing.expect_value(t, ttf_bucket(&f, "task_a", 1, "work", "inst_w"), 130)
	testing.expect_value(t, ttf_reset_excess(&f, "inst_w"), 100)
	// A decrease without a new epoch is a reset too.
	ttf_apply(t, &f, "inst_w", {snapshot = ttf_usage(1, 10, "ep_b"), claim = ttf_claim("task_a")})
	testing.expect_value(t, ttf_bucket(&f, "task_a", 1, "work", "inst_w"), 140)
	testing.expect_value(t, ttf_reset_excess(&f, "inst_w"), 130)
	// Counting the run moves the excess onto the instance and deletes the reading.
	ttf_apply(t, &f, "inst_w", {final = ttf_usage(1, 50, "ep_b"), claim = ttf_claim("task_a")})
	testing.expect_value(t, ttf_bucket(&f, "task_a", 1, "work", "inst_w"), 180)
	testing.expect(t, !ttf_reading_exists(&f, "inst_w", 1))
	testing.expect_value(t, ttf_int(&f, "SELECT token_reset_excess_input_uncached + token_reset_excess_cache_read FROM agent_instances WHERE agent_instance_id = 'inst_w';"), 130)
	testing.expect_value(t, ttf_int(&f, "SELECT token_reset_excess_cost_usd_micros FROM agent_instances WHERE agent_instance_id = 'inst_w';"), 130)
	life := domain.task_token_figures_total(ttf_lifetime(t, &f, "inst_w"))
	testing.expect_value(t, life, 50)
	testing.expect_value(t, ttf_instance_buckets(&f, "inst_w") - ttf_reset_excess(&f, "inst_w"), life)
}

@(test)
test_ttf_skipped_run_reading_becomes_reset_excess :: proc(t: ^testing.T) {
	f: Ttf
	if !ttf_setup(t, &f, "inst_w") do return
	defer close(&f.conn)
	// Run 1 is seen, never finalised; run 2's final arrives first (no run-2
	// snapshot), so run 1 can never be counted any more.
	ttf_apply(t, &f, "inst_w", {snapshot = ttf_usage(1, 100), claim = ttf_claim("task_a")})
	ttf_apply(t, &f, "inst_w", {final = ttf_usage(2, 40, "ep2"), claim = ttf_claim("task_a")})
	testing.expect(t, !ttf_reading_exists(&f, "inst_w", 1))
	testing.expect_value(t, ttf_reset_excess(&f, "inst_w"), 100)
	life := domain.task_token_figures_total(ttf_lifetime(t, &f, "inst_w"))
	testing.expect_value(t, life, 40)
	testing.expect_value(t, ttf_instance_buckets(&f, "inst_w") - ttf_reset_excess(&f, "inst_w"), 40)
}

@(test)
test_ttf_legacy_run_is_attributed_once_at_count :: proc(t: ^testing.T) {
	f: Ttf
	if !ttf_setup(t, &f, "inst_l") do return
	defer close(&f.conn)
	ttf_apply(t, &f, "inst_l", {snapshot = ttf_legacy(1, 5000, 100), claim = ttf_claim("task_l")})
	ttf_apply(t, &f, "inst_l", {snapshot = ttf_legacy(1, 7000, 200), claim = ttf_claim("task_l")})
	testing.expect_value(t, ttf_rows(&f), 0)
	ttf_apply(t, &f, "inst_l", {final = ttf_legacy(1, 8000, 300)})
	testing.expect_value(t, ttf_int(&f, "SELECT legacy_tokens FROM task_token_usage WHERE task_id = 'task_l';"), 8300)
	testing.expect_value(t, ttf_int(&f, "SELECT tool_calls FROM task_token_usage WHERE task_id = 'task_l';"), 1)
	testing.expect_value(t, domain.task_token_figures_total(ttf_lifetime(t, &f, "inst_l")), 8300)
}

@(test)
test_ttf_failure_between_totals_and_bucket_rolls_both_back :: proc(t: ^testing.T) {
	f: Ttf
	if !ttf_setup(t, &f, "inst_w") do return
	defer close(&f.conn)
	ttf_apply(t, &f, "inst_w", {snapshot = ttf_usage(1, 100), claim = ttf_claim("task_a")})
	// The bucket write fails after the guarded totals UPDATE succeeded.
	testing.expect(t, exec(&f.conn, "CREATE TRIGGER ttf_fail BEFORE UPDATE ON task_token_usage BEGIN SELECT RAISE(ABORT, 'injected bucket failure'); END;"))
	_, err := iface.agent_apply_token_frame(&f.repo, ttf_frame(&f, "inst_w", {final = ttf_usage(1, 150), snapshot = ttf_usage(2, 5, "ep2"), claim = ttf_claim("task_a")}))
	testing.expect(t, err.code != .None, "the frame fails")
	has, _ := ttf_counted(t, &f, "inst_w")
	testing.expect(t, !has, "the totals update was rolled back")
	testing.expect(t, ttf_reading_exists(&f, "inst_w", 1), "the reading was not closed")
	testing.expect_value(t, ttf_bucket(&f, "task_a", 1, "work", "inst_w"), 100)
	inst, _, _ := iface.agent_get_instance(&f.repo, "inst_w")
	testing.expect(t, strings.contains(inst.token_usage_json, `"run_count":1`), "the snapshot update was rolled back")
	domain.agent_instance_destroy(&inst)
	// After the failure is gone the same frame applies exactly once.
	testing.expect(t, exec(&f.conn, "DROP TRIGGER ttf_fail;"))
	res := ttf_apply(t, &f, "inst_w", {final = ttf_usage(1, 150), snapshot = ttf_usage(2, 5, "ep2"), claim = ttf_claim("task_a")})
	testing.expect(t, res.totals_added)
	testing.expect_value(t, ttf_bucket(&f, "task_a", 1, "work", "inst_w"), 155)
}

@(test)
test_ttf_other_bridge_and_unknown_instance_write_nothing :: proc(t: ^testing.T) {
	f: Ttf
	if !ttf_setup(t, &f, "inst_w") do return
	defer close(&f.conn)
	frame := ttf_frame(&f, "inst_w", {snapshot = ttf_usage(1, 100), final = ttf_usage(1, 100), claim = ttf_claim("task_a")})
	frame.bridge_id = "brg_other"
	res, err := iface.agent_apply_token_frame(&f.repo, frame)
	testing.expect(t, err.code == .None && res == (iface.Agent_Token_Frame_Result{}))
	frame.bridge_id, frame.instance_id = "brg_ttf", "inst_missing"
	res, err = iface.agent_apply_token_frame(&f.repo, frame)
	testing.expect(t, err.code == .None && res == (iface.Agent_Token_Frame_Result{}))
	testing.expect_value(t, ttf_rows(&f), 0)
	testing.expect_value(t, ttf_int(&f, "SELECT count(*) FROM agent_token_readings;"), 0)
}

// Migration: in-flight runs are seeded (their history stays in Chain (no
// task)); finished tasks have no rows; re-running is a no-op.
@(test)
test_ttf_migration_seeds_in_flight_runs_and_old_tasks_read_zero :: proc(t: ^testing.T) {
	f: Ttf
	opened: bool
	oerr: domain.Domain_Error
	f.conn, opened, oerr = open(":memory:")
	if !testing.expect(t, opened, oerr.message) do return
	defer close(&f.conn)
	conn := &f.conn
	ok, merr := run_migrations(conn, stop_before = "task_token_usage_001.sql")
	if !testing.expect(t, ok, merr.message) do return
	in_flight := domain.agent_token_usage_json(ttf_usage(3, 1000, "ep_live", 7), context.temp_allocator)
	counted := domain.agent_token_usage_json(ttf_usage(2, 500), context.temp_allocator)
	legacy := domain.agent_token_usage_json(ttf_legacy(5, 900, 10), context.temp_allocator)
	insert :: "INSERT INTO agent_instances (agent_instance_id, owner_user_id, agent_id, bridge_id, display_name, provider, model, chain_id, runtime_status, run_count, kind, created_at, updated_at, token_usage_json, token_usage_updated_at, token_totals_last_run) VALUES ('%s', 'owner', 'agt', 'brg_ttf', 'n', 'claude', 'opus', '%s', 'running', %d, 'agent', 'x', 'x', '%s', '2026-12-01T00:00:00Z', %s);"
	testing.expect(t, exec(conn, fmt.tprintf(insert, "inst_live", TTF_CHAIN, 3, in_flight, "2")))
	testing.expect(t, exec(conn, fmt.tprintf(insert, "inst_done", TTF_CHAIN, 2, counted, "2")))
	testing.expect(t, exec(conn, fmt.tprintf(insert, "inst_legacy", TTF_CHAIN, 5, legacy, "NULL")))
	ok, merr = run_migrations(conn)
	if !testing.expect(t, ok, merr.message) do return
	ok, merr = run_migrations(conn)
	testing.expect(t, ok, merr.message)

	f.repo = new_agent_repository(&f.impl, &f.conn)
	testing.expect_value(t, ttf_rows(&f), 0)
	testing.expect_value(t, ttf_int(&f, "SELECT input_uncached + cache_read FROM agent_token_readings WHERE agent_instance_id = 'inst_live' AND run_count = 3;"), 1000)
	testing.expect_value(t, ttf_int(&f, "SELECT tool_calls FROM agent_token_readings WHERE agent_instance_id = 'inst_live' AND run_count = 3;"), 7)
	testing.expect_value(t, ttf_int(&f, "SELECT count(*) FROM agent_token_readings WHERE agent_instance_id = 'inst_live' AND epoch = 'ep_live' AND tail_open = 0 AND last_task_id = '';"), 1)
	testing.expect(t, !ttf_reading_exists(&f, "inst_done", 2), "a counted run is not seeded")
	testing.expect_value(t, ttf_int(&f, "SELECT input_uncached + tool_calls FROM agent_token_readings WHERE agent_instance_id = 'inst_legacy' AND run_count = 5;"), 0)
	testing.expect_value(t, ttf_int(&f, "SELECT token_reset_excess_input_uncached FROM agent_instances WHERE agent_instance_id = 'inst_live';"), 0)

	// The live run is granted a task after the upgrade: only the increase lands on it.
	ttf_apply(t, &f, "inst_live", {snapshot = ttf_usage(3, 1200, "ep_live", 7), claim = ttf_claim("task_new")})
	testing.expect_value(t, ttf_bucket(&f, "task_new", 1, "work", "inst_live"), 200)
	ttf_apply(t, &f, "inst_live", {final = ttf_usage(3, 1250, "ep_live", 7), claim = ttf_claim("task_new")})
	testing.expect_value(t, ttf_bucket(&f, "task_new", 1, "work", "inst_live"), 250)
	// A legacy run in flight at upgrade that never held a task stays off tasks.
	ttf_apply(t, &f, "inst_legacy", {final = ttf_legacy(5, 950, 10)})
	testing.expect_value(t, ttf_rows(&f, "agent_instance_id = 'inst_legacy'"), 0)
	// The task that finished before the upgrade reads 0.
	testing.expect_value(t, ttf_rows(&f, "task_id = 'task_old'"), 0)
}

// A crash between the migration's COMMIT and its ledger entry is recovered.
@(test)
test_ttf_migration_recovers_commit_before_ledger :: proc(t: ^testing.T) {
	conn, opened, oerr := open(":memory:")
	if !testing.expect(t, opened, oerr.message) do return
	defer close(&conn)
	ok, merr := run_migrations(&conn)
	if !testing.expect(t, ok, merr.message) do return
	testing.expect(t, exec(&conn, "DELETE FROM schema_migrations WHERE version = 'task_token_usage_001.sql';"))
	testing.expect(t, !migration_applied(&conn, "task_token_usage_001.sql"))
	ok, merr = run_migrations(&conn)
	testing.expect(t, ok, merr.message)
	testing.expect(t, migration_applied(&conn, "task_token_usage_001.sql"))
}

// Property (plan 8): for any frame sequence, including replays, late finals,
// skipped runs, ledger resets and pruned readings of counted runs,
// sum(buckets) - reset_excess <= lifetime, for tokens and for cost.
@(private = "file")
Ttf_Rng :: struct { s: u64 }

@(private = "file")
ttf_next :: proc(r: ^Ttf_Rng, n: int) -> int {
	r.s ~= r.s << 13; r.s ~= r.s >> 7; r.s ~= r.s << 17
	return int(r.s % u64(n))
}

@(test)
test_ttf_property_buckets_never_exceed_lifetime :: proc(t: ^testing.T) {
	f: Ttf
	if !ttf_setup(t, &f, "inst_p") do return
	defer close(&f.conn)
	claims := [4]Maybe(domain.Task_Token_Claim){nil, ttf_claim("task_a"), ttf_claim("task_b", 2, "review"), ttf_claim("task_c", 1)}
	for seed in 1 ..= 6 {
		testing.expect(t, exec(&f.conn, "DELETE FROM task_token_usage; DELETE FROM agent_token_readings; DELETE FROM agent_instances;"))
		if !ttf_instance(t, &f, "inst_p") do return
		rng := Ttf_Rng{s = u64(seed) * 0x9E3779B97F4A7C15}
		run, total, epoch := 1, i64(0), 0
		last: Ttf_Frame_Opts
		for step in 0 ..< 220 {
			o := Ttf_Frame_Opts{claim = claims[ttf_next(&rng, 4)], coordinator = ttf_next(&rng, 3) == 0, activity = "idle" if ttf_next(&rng, 4) == 0 else "busy"}
			ep := fmt.tprintf("ep%d", epoch)
			roll := ttf_next(&rng, 100)
			switch {
			case roll < 45:
				total += i64(ttf_next(&rng, 50))
				o.snapshot = ttf_usage(run, total, ep, total / 10)
			case roll < 55:
				o = last
			case roll < 62:
				epoch += 1
				total = i64(ttf_next(&rng, 30))
				o.snapshot = ttf_usage(run, total, fmt.tprintf("ep%d", epoch), total / 10)
			case roll < 74:
				o.final = ttf_usage(run, total + i64(ttf_next(&rng, 10)), ep, total / 10)
				run += 1; total = 0; epoch += 1
				if ttf_next(&rng, 2) == 0 do o.snapshot = ttf_usage(run, 0, fmt.tprintf("ep%d", epoch))
			case roll < 82:
				// The run ends without a final; the next snapshot promotes it.
				run += 1; total = 0; epoch += 1
				o.snapshot = ttf_usage(run, i64(ttf_next(&rng, 20)), fmt.tprintf("ep%d", epoch))
			case roll < 90:
				// A late or replayed final of an older run (sometimes a skipped one).
				old := max(run - 1 - ttf_next(&rng, 3), 1)
				o.final = ttf_usage(old, i64(ttf_next(&rng, 400)), fmt.tprintf("ep%d", ttf_next(&rng, epoch + 1)))
			case roll < 95:
				// A final for a later run arrives before any of its snapshots.
				run += 1; epoch += 1
				o.final = ttf_usage(run, i64(ttf_next(&rng, 60)), fmt.tprintf("ep%d", epoch))
				run += 1; total = 0; epoch += 1
			case:
				// Prune the readings of counted runs.
				_, last_run := ttf_counted(t, &f, "inst_p")
				testing.expect(t, exec(&f.conn, fmt.tprintf("DELETE FROM agent_token_readings WHERE agent_instance_id = 'inst_p' AND run_count > 0 AND run_count <= %d;", last_run)))
				continue
			}
			last = o
			_, err := iface.agent_apply_token_frame(&f.repo, ttf_frame(&f, "inst_p", o))
			testing.expect(t, err.code == .None, err.message)
			life := ttf_lifetime(t, &f, "inst_p")
			buckets := ttf_instance_buckets(&f, "inst_p")
			excess := ttf_reset_excess(&f, "inst_p")
			if !testing.expectf(t, buckets - excess <= domain.task_token_figures_total(life), "seed %d step %d: buckets %d - excess %d > lifetime %d", seed, step, buckets, excess, domain.task_token_figures_total(life)) do return
			cost := ttf_int(&f, "SELECT COALESCE(SUM(cost_usd_micros), 0) FROM task_token_usage;")
			cost_excess := ttf_int(&f, "SELECT token_reset_excess_cost_usd_micros FROM agent_instances WHERE agent_instance_id = 'inst_p';") +
				ttf_int(&f, "SELECT COALESCE(SUM(reset_cost_usd_micros), 0) FROM agent_token_readings WHERE agent_instance_id = 'inst_p';")
			if !testing.expectf(t, cost - cost_excess <= life.cost_usd_micros, "seed %d step %d: cost %d - excess %d > lifetime %d", seed, step, cost, cost_excess, life.cost_usd_micros) do return
			testing.expect_value(t, ttf_rows(&f, "task_id = ''"), 0)
		}
	}
}
