package agent

import "core:strings"
import "core:testing"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"

// apply_bridge_token_usage (T3r): canonical snapshot write, final -> totals,
// invalid members ignored. The SQLite de-dup itself is covered in
// repository/sqlite/agent_token_usage_repo_test.odin.

@(private = "file")
Tok_Fake :: struct {
	snapshots: [dynamic]string,
	finals:    [dynamic][5]i64, // run, ctx, est, out, consumption total (-1 = none)
	costs:     [dynamic]i64,
	last_run:  int,
	bridge_id: string, // pinned bridge reported by get_instance
}

@(private = "file")
tok_fake_update :: proc(ctx: rawptr, instance_id, bridge_id, usage_json, updated_at: string) -> (bool, domain.Domain_Error) {
	f := (^Tok_Fake)(ctx)
	append(&f.snapshots, strings.clone(usage_json, context.temp_allocator))
	return true, {}
}

// Mirrors the sqlite guard: a run is added only when newer than the last one.
@(private = "file")
tok_fake_add :: proc(ctx: rawptr, instance_id, bridge_id: string, run_count: int, r: domain.Agent_Token_Run_Totals) -> (bool, domain.Domain_Error) {
	f := (^Tok_Fake)(ctx)
	if run_count <= f.last_run do return false, {}
	f.last_run = run_count
	consumed := i64(-1)
	if r.has_consumption do consumed = domain.agent_token_consumption_total(r.consumption)
	append(&f.finals, [5]i64{i64(run_count), r.context_tokens, r.est_tool_tokens, r.output_tokens, consumed})
	append(&f.costs, r.consumption.cost_usd_micros)
	return true, {}
}

// The stored row: the last saved snapshot and the counted-run watermark.
@(private = "file")
tok_fake_get :: proc(ctx: rawptr, instance_id: string) -> (domain.Agent_Instance, bool, domain.Domain_Error) {
	f := (^Tok_Fake)(ctx)
	inst := domain.Agent_Instance{agent_instance_id = instance_id, bridge_id = f.bridge_id, has_token_totals = f.last_run > 0, token_totals_last_run = f.last_run}
	if len(f.snapshots) > 0 do inst.token_usage_json = f.snapshots[len(f.snapshots) - 1]
	return domain.agent_instance_clone(inst), true, {}
}

@(private = "file")
tok_fake_new :: proc() -> Tok_Fake {
	return Tok_Fake{
		snapshots = make([dynamic]string, context.temp_allocator),
		finals = make([dynamic][5]i64, context.temp_allocator),
		costs = make([dynamic]i64, context.temp_allocator),
		bridge_id = "brg",
	}
}

@(test)
test_apply_bridge_token_usage_snapshot_and_final :: proc(t: ^testing.T) {
	fake := tok_fake_new()
	repo := iface.Agent_Repository{ctx = &fake, update_token_usage = tok_fake_update, add_token_totals = tok_fake_add}
	svc := Agent_Service{agents = &repo}

	live := `{"tool_calls":2,"est_tokens_total":40,"context_window":200000,"window_source":"default","run_count":4,"compactions":0,"updated_at_ms":9}`
	final := `{"tool_calls":9,"est_tokens_total":700,"context_tokens":160000,"context_window":200000,"window_source":"config","output_tokens_total":321,"run_count":3,"compactions":0,"updated_at_ms":8}`
	res, err := apply_bridge_token_usage(&svc, "brg", "inst", live, final)
	testing.expect_value(t, err.code, domain.Error_Code.None)
	testing.expect(t, res.snapshot_saved && res.totals_added)
	testing.expect_value(t, len(fake.snapshots), 1)
	testing.expect_value(t, fake.snapshots[0], live)
	testing.expect_value(t, fake.finals[0], [5]i64{3, 160000, 700, 321, -1})

	// The same final on the next frame (stop retry / replay) is not re-added.
	res, _ = apply_bridge_token_usage(&svc, "brg", "inst", "", final)
	testing.expect(t, !res.snapshot_saved && !res.totals_added)
	testing.expect_value(t, len(fake.finals), 1)

	// A final without a run (older bridge) or an invalid object is ignored.
	res, _ = apply_bridge_token_usage(&svc, "brg", "inst", `{"tool_calls":"x"}`, `{"tool_calls":1,"est_tokens_total":1}`)
	testing.expect(t, !res.snapshot_saved && !res.totals_added)
	// A final with no context/output reported counts zero for those.
	res, _ = apply_bridge_token_usage(&svc, "brg", "inst", "", `{"tool_calls":1,"est_tokens_total":5,"run_count":4}`)
	testing.expect(t, res.totals_added)
	testing.expect_value(t, fake.finals[1], [5]i64{4, 0, 5, 0, -1})
}

// A final carrying consumption adds it (and its cost) on the same guarded add;
// a replay of that final is not counted again.
@(test)
test_apply_bridge_token_usage_final_consumption_once :: proc(t: ^testing.T) {
	fake := tok_fake_new()
	repo := iface.Agent_Repository{ctx = &fake, update_token_usage = tok_fake_update, add_token_totals = tok_fake_add, get_instance = tok_fake_get}
	svc := Agent_Service{agents = &repo}
	final := `{"tool_calls":1,"est_tokens_total":10,"context_tokens":5000,"output_tokens_total":40,"run_count":1,"consumption":{"input":100,"cache_read":4000,"cache_write":900,"output":40,"reasoning":10,"requests":3,"cost_usd_micros":12345,"cost_source":"estimate","priced_all":true,"epoch":"00ff00ff00ff00ff"},"compactions":0,"updated_at_ms":1}`
	res, err := apply_bridge_token_usage(&svc, "brg", "inst", "", final)
	testing.expect_value(t, err.code, domain.Error_Code.None)
	testing.expect(t, res.totals_added)
	testing.expect_value(t, fake.finals[0], [5]i64{1, 5000, 10, 40, 5040})
	testing.expect_value(t, fake.costs[0], i64(12345))
	res, _ = apply_bridge_token_usage(&svc, "brg", "inst", "", final)
	testing.expect(t, !res.totals_added, "a replayed final counts once")
	testing.expect_value(t, len(fake.finals), 1)
}

// Unclean exit: run 1 never sent a final. When run 2's first snapshot arrives,
// the stored run-1 snapshot is promoted to run 1's final exactly once, before
// it is overwritten. A late final for run 1 is then a no-op.
@(test)
test_apply_bridge_token_usage_promotes_stale_snapshot_once :: proc(t: ^testing.T) {
	fake := tok_fake_new()
	repo := iface.Agent_Repository{ctx = &fake, update_token_usage = tok_fake_update, add_token_totals = tok_fake_add, get_instance = tok_fake_get}
	svc := Agent_Service{agents = &repo}
	run1 := `{"tool_calls":1,"est_tokens_total":7,"context_tokens":9000,"output_tokens_total":70,"run_count":1,"consumption":{"input":10,"cache_read":8000,"cache_write":990,"output":70,"reasoning":0,"requests":2,"cost_usd_micros":500,"cost_source":"reported","priced_all":true},"compactions":0,"updated_at_ms":1}`
	res, _ := apply_bridge_token_usage(&svc, "brg", "inst", run1, "")
	testing.expect(t, res.snapshot_saved && !res.totals_added, "a live snapshot is not counted")
	// The same run's later snapshot does not promote it either.
	res, _ = apply_bridge_token_usage(&svc, "brg", "inst", run1, "")
	testing.expect(t, !res.totals_added)
	testing.expect_value(t, len(fake.finals), 0)

	run2 := `{"tool_calls":0,"est_tokens_total":0,"run_count":2,"compactions":0,"updated_at_ms":2}`
	res, _ = apply_bridge_token_usage(&svc, "brg", "inst", run2, "")
	testing.expect(t, res.snapshot_saved && res.totals_added, "run 1 promoted")
	testing.expect_value(t, len(fake.finals), 1)
	testing.expect_value(t, fake.finals[0], [5]i64{1, 9000, 7, 70, 9070})
	testing.expect_value(t, fake.costs[0], i64(500))
	// Again (frame repeat) and a late run-1 final: nothing more is counted.
	res, _ = apply_bridge_token_usage(&svc, "brg", "inst", run2, run1)
	testing.expect(t, !res.totals_added)
	testing.expect_value(t, len(fake.finals), 1)

	// A frame carrying run 2's final and run 3's snapshot counts run 2 from its
	// final (accurate), and the stale run-2 snapshot is not promoted on top.
	final2 := `{"tool_calls":4,"est_tokens_total":44,"context_tokens":1000,"output_tokens_total":5,"run_count":2,"compactions":0,"updated_at_ms":3}`
	run3 := `{"tool_calls":0,"est_tokens_total":0,"run_count":3,"compactions":0,"updated_at_ms":4}`
	res, _ = apply_bridge_token_usage(&svc, "brg", "inst", run3, final2)
	testing.expect(t, res.totals_added)
	testing.expect_value(t, len(fake.finals), 2)
	testing.expect_value(t, fake.finals[1], [5]i64{2, 1000, 44, 5, -1})
}

// The stored snapshot is not promoted when it belongs to another bridge's pin,
// has no run generation (pre-T3r bridge), or the instance cannot be read.
@(test)
test_apply_bridge_token_usage_promotion_guards :: proc(t: ^testing.T) {
	fake := tok_fake_new()
	repo := iface.Agent_Repository{ctx = &fake, update_token_usage = tok_fake_update, add_token_totals = tok_fake_add, get_instance = tok_fake_get}
	svc := Agent_Service{agents = &repo}
	append(&fake.snapshots, `{"tool_calls":1,"est_tokens_total":1,"context_tokens":10,"compactions":0,"updated_at_ms":1}`)
	res, _ := apply_bridge_token_usage(&svc, "brg", "inst", `{"tool_calls":0,"est_tokens_total":0,"run_count":2,"compactions":0,"updated_at_ms":2}`, "")
	testing.expect(t, !res.totals_added, "run_count 0 snapshot is never promoted")

	fake.bridge_id = "brg_other"
	append(&fake.snapshots, `{"tool_calls":1,"est_tokens_total":1,"context_tokens":10,"run_count":2,"compactions":0,"updated_at_ms":1}`)
	res, _ = apply_bridge_token_usage(&svc, "brg", "inst", `{"tool_calls":0,"est_tokens_total":0,"run_count":3,"compactions":0,"updated_at_ms":2}`, "")
	testing.expect(t, !res.totals_added, "another bridge's pin is not promoted")
	testing.expect_value(t, len(fake.finals), 0)
}

// REQ-TTU-2: with apply_token_frame the whole frame, plus the attribution read
// by the caller, goes to the repository in one call (one transaction).
@(private = "file")
Tok_Frame_Fake :: struct {
	calls: int,
	frame: iface.Agent_Token_Frame,
	json:  string,
}

@(private = "file")
tok_fake_frame :: proc(ctx: rawptr, frame: iface.Agent_Token_Frame) -> (iface.Agent_Token_Frame_Result, domain.Domain_Error) {
	f := (^Tok_Frame_Fake)(ctx)
	f.calls += 1
	f.frame = frame
	f.json = strings.clone(frame.snapshot_json, context.temp_allocator)
	return iface.Agent_Token_Frame_Result{snapshot_saved = frame.has_snapshot, totals_added = frame.has_final, attributed = true}, {}
}

@(private = "file")
tok_fail_update :: proc(ctx: rawptr, instance_id, bridge_id, usage_json, updated_at: string) -> (bool, domain.Domain_Error) {
	return false, domain.domain_error(.Internal_Error, "the three-call path must not run")
}

@(test)
test_apply_bridge_token_usage_uses_one_frame_call_with_attribution :: proc(t: ^testing.T) {
	fake: Tok_Frame_Fake
	repo := iface.Agent_Repository{ctx = &fake, apply_token_frame = tok_fake_frame, update_token_usage = tok_fail_update}
	svc := Agent_Service{agents = &repo}
	live := `{"tool_calls":2,"est_tokens_total":40,"run_count":4,"consumption":{"input":10,"output":5},"compactions":0,"updated_at_ms":9}`
	final := `{"tool_calls":9,"est_tokens_total":700,"run_count":3,"compactions":0,"updated_at_ms":8}`
	claim := domain.Task_Token_Claim{task_id = "task_1", attempt_no = 2, kind = "review"}
	res, err := apply_bridge_token_usage(&svc, "brg", "inst", live, final, Token_Usage_Attribution{claim = claim, activity_status = "idle"})
	testing.expect_value(t, err.code, domain.Error_Code.None)
	testing.expect(t, res.snapshot_saved && res.totals_added && res.attributed)
	testing.expect_value(t, fake.calls, 1)
	testing.expect(t, fake.frame.has_snapshot && fake.frame.has_final)
	testing.expect_value(t, fake.frame.final.run_count, 3)
	testing.expect_value(t, fake.frame.snapshot.consumption.input, i64(10))
	testing.expect(t, strings.contains(fake.json, `"run_count":4`), "the canonical snapshot JSON is passed")
	got, has := fake.frame.claim.?
	testing.expect(t, has && got == claim)
	testing.expect_value(t, fake.frame.activity_status, "idle")
	testing.expect(t, !fake.frame.coordinator)

	// A final of unknown generation and an invalid snapshot are dropped; a
	// frame with nothing left makes no call.
	res, err = apply_bridge_token_usage(&svc, "brg", "inst", `{"nope":1}`, `{"tool_calls":1,"est_tokens_total":1,"compactions":0,"updated_at_ms":1}`)
	testing.expect(t, err.code == .None && res == (Token_Usage_Apply_Result{}))
	testing.expect_value(t, fake.calls, 1)
}
