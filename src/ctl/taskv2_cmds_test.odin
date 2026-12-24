package main

import "core:encoding/json"
import "core:os"
import "core:strings"
import "core:testing"
import contracts "odin_test:contracts"
import httpc "odin_test:lib/httpc"

// Task System v2 (M2) ctl surface: the brief param builder behind
// `task create/update` and the per-task rendering of a publish 422
// brief_incomplete (both envelopes). Pure procs, no bridge/hub involved.

@(test)
test_lease_withdraw_cli_requires_task_and_reason :: proc(t: ^testing.T) {
	for c in ([?]struct {task, reason: string}{{"", "Changed scope"}, {"task_plan", " "}}) {
		_, valid := ctl_v2_lease_withdraw_params(c.task, {"--reason", c.reason})
		testing.expect(t, !valid, "omitted task or blank reason is invalid")
	}
	raw, ok := ctl_v2_lease_withdraw_params("task_plan", {"--reason", "  Plan needs \"pilot\" first.  "})
	if !testing.expect(t, ok) do return
	input: contracts.Lease_Withdraw_Input
	err := json.unmarshal(transmute([]u8)raw, &input, allocator = context.temp_allocator)
	testing.expect(t, err == nil)
	testing.expect_value(t, input.task_id, "task_plan")
	testing.expect_value(t, input.reason, "Plan needs \"pilot\" first.")
}

@(test)
test_task_brief_json_from_flags :: proc(t: ^testing.T) {
	args := []string{
		"ham-ctl", "task", "create", "--title", "x",
		"--goal", "Retry transient 5xx",
		"--acceptance", "retries 3x, with backoff", // comma kept: acceptance is prose
		"--acceptance", "unit test covers 503",
		"--input", "#evt_1,facet:t1:1:handoff",
		"--review-focus", "agt_r=retry bounds", "--review-focus", "agt_s=no secrets in logs",
	}
	brief, ok := ctl_task_brief_json(args, "")
	defer delete(brief)
	testing.expect(t, ok, "brief present")
	testing.expect_value(t, brief, `{"goal":"Retry transient 5xx","acceptance":["retries 3x, with backoff","unit test covers 503"],"inputs":["#evt_1","facet:t1:1:handoff"],"review_focus":{"agt_r":"retry bounds","agt_s":"no secrets in logs"}}`)
}

@(test)
test_task_brief_json_file_base_flags_override :: proc(t: ^testing.T) {
	file := `{"goal":"from file","acceptance":["a1","a2"],"inputs":["#e9"],"assignee":"agt_w","reviewers":["agt_r"],"budget":{"max_attempts":3},"output":{"schema":"x"},"unknown":1}`
	// no flags: the whole file is carried; the unknown key is forwarded so the
	// hub rejects it (unknown_brief_fields) instead of ham-ctl dropping it.
	base, ok := ctl_task_brief_json([]string{"ham-ctl"}, file)
	defer delete(base)
	testing.expect(t, ok, "file alone is a brief")
	testing.expect_value(t, base, `{"goal":"from file","acceptance":["a1","a2"],"inputs":["#e9"],"assignee":"agt_w","reviewers":["agt_r"],"budget":{"max_attempts":3},"output":{"schema":"x"},"unknown":1}`)

	// reviewers and explicit nulls from the file survive; --clear-<field> sends null.
	rev, rok := ctl_task_brief_json([]string{"ham-ctl", "--clear-review-focus"}, `{"reviewers":["agt_r"],"budget":null}`)
	defer delete(rev)
	testing.expect(t, rok, "reviewers file is a brief")
	testing.expect_value(t, rev, `{"reviewers":["agt_r"],"review_focus":null,"budget":null}`)

	// flags override field by field; untouched file fields survive
	over, ok2 := ctl_task_brief_json([]string{"ham-ctl", "--goal", "from flag", "--acceptance", "only this"}, file)
	defer delete(over)
	testing.expect(t, ok2, "brief present")
	testing.expect(t, strings.has_prefix(over, `{"goal":"from flag","acceptance":["only this"],"inputs":["#e9"],`), "flags win, file fills the rest")
	testing.expect(t, strings.contains(over, `"reviewers":["agt_r"]`), "file reviewers kept")
}

@(test)
test_task_brief_json_absent :: proc(t: ^testing.T) {
	_, ok := ctl_task_brief_json([]string{"ham-ctl", "task", "update", "t1", "--title", "only title"}, "")
	testing.expect(t, !ok, "no brief flags, no file -> no brief")
	testing.expect(t, !ctl_task_brief_flags_present([]string{"--title", "x", "--priority", "p1"}), "no brief flags")
	testing.expect(t, ctl_task_brief_flags_present([]string{"--goal", "g"}), "goal is a brief flag")
	testing.expect(t, !ctl_task_brief_flags_present([]string{"--verify", "make"}), "verify is no longer a brief flag")
}

// REQ-TV2-4: `--replace-brief` with an explicitly empty `{}` file replaces the
// brief with {}; a verify-only file stays the compatibility no-op.
@(test)
test_task_brief_replace_with_empty_file :: proc(t: ^testing.T) {
	empty, ok := ctl_task_brief_json([]string{"ham-ctl"}, "  {}\n")
	defer delete(empty)
	testing.expect(t, ok, "an explicit {} file is a brief")
	testing.expect_value(t, empty, "{}")
	_, verify_only := ctl_task_brief_json([]string{"ham-ctl"}, `{"verify":"make"}`)
	testing.expect(t, !verify_only, "a verify-only file carries no brief")

	tmp, _ := os.temp_dir(context.temp_allocator)
	path := strings.concatenate({tmp, "/ham_ctl_replace_empty_brief_test.json"}, context.temp_allocator)
	testing.expect(t, os.write_entire_file(path, transmute([]byte)string("{}")) == nil, "write brief file")
	defer os.remove(path)
	field, fok := ctl_task_brief_field([]string{"ham-ctl", "task", "update", "t1", "--brief-file", path, "--replace-brief"})
	testing.expect(t, fok, "replace with {} sends a brief")
	testing.expect_value(t, field, `"brief":{},"replace_brief":true`)

	vpath := strings.concatenate({tmp, "/ham_ctl_replace_verify_only_brief_test.json"}, context.temp_allocator)
	testing.expect(t, os.write_entire_file(vpath, transmute([]byte)string(`{"verify":"make"}`)) == nil, "write verify-only file")
	defer os.remove(vpath)
	_, vok := ctl_task_brief_field([]string{"ham-ctl", "task", "update", "t1", "--brief-file", vpath, "--replace-brief"})
	testing.expect(t, !vok, "verify-only replace stays a no-op")
}

@(test)
test_brief_incomplete_render_agent_envelope :: proc(t: ^testing.T) {
	// Agent mode: the bridge wraps the hub's 422 body as a JSON string in error.message.
	hub := `{"error":{"code":"validation_failed","message":"brief incomplete: ...","details":{"code":"brief_incomplete","tasks":[{"task_id":"task_a","missing":["goal","verify"]},{"task_id":"task_b","missing":["review_role:security"]}]}},"meta":{"request_id":"r1"}}`
	b := strings.builder_make()
	defer strings.builder_destroy(&b)
	strings.write_string(&b, `{"v":1,"id":"ham-ctl-agent","ok":false,"error":{"code":"hub_error","message":"`)
	json_write_string(&b, hub)
	strings.write_string(&b, `"}}`)
	text, found := ctl_brief_incomplete_render(strings.to_string(b))
	defer delete(text)
	testing.expect(t, found, "brief_incomplete detected through the bridge envelope")
	testing.expect(t, strings.contains(text, "task_a: missing goal, verify\n"), "per-task line a")
	testing.expect(t, strings.contains(text, "task_b: missing review_role:security\n"), "per-task line b")
	testing.expect(t, strings.has_prefix(text, "publish refused: brief incomplete\n"), "header")
}

@(test)
test_brief_incomplete_render_user_envelope_and_negative :: proc(t: ^testing.T) {
	// User mode: the hub body IS the response.
	hub := `{"error":{"code":"validation_failed","message":"brief incomplete","details":{"code":"brief_incomplete","tasks":[{"task_id":"task_z","missing":["acceptance"]}]}},"meta":{}}`
	text, found := ctl_brief_incomplete_render(hub)
	defer delete(text)
	testing.expect(t, found, "detected in the plain hub envelope")
	testing.expect(t, strings.contains(text, "task_z: missing acceptance\n"), "rendered")

	_, other := ctl_brief_incomplete_render(`{"error":{"code":"validation_failed","message":"x","details":{"code":"other"}}}`)
	testing.expect(t, !other, "a different 422 is not rendered as brief_incomplete")
	_, success := ctl_brief_incomplete_render(`{"v":1,"ok":true,"data":{"data":{"chain_id":"c1","publish_state":"published"}}}`)
	testing.expect(t, !success, "success is untouched")
}

@(test)
test_lease_peek_parse :: proc(t: ^testing.T) {
	resp := `{"v":1,"id":"ham-ctl-agent","ok":true,"data":{"data":{"status":"current","lease":{"lease_id":"lse_1","task_id":"task_1","attempt_no":2},"task":{"task_id":"task_1","brief":{"goal":"g"}},"pack":{"placement":{"directory_path":"/repo","workdir":"/repo/.heimdall/worktrees/task_1"}}}}}`
	lease, ok := ctl_lease_peek_parse(resp)
	testing.expect(t, ok, "lease parsed")
	testing.expect_value(t, lease.status, "current")
	testing.expect_value(t, lease.lease_id, "lse_1")
	testing.expect_value(t, lease.task_id, "task_1")
	testing.expect_value(t, lease.attempt_no, 2)
	testing.expect_value(t, lease.directory_path, "/repo/.heimdall/worktrees/task_1")

	on_lease, ok2 := ctl_lease_peek_parse(`{"data":{"status":"current","lease":{"task_id":"t2","placement":{"directory_path":"/d"}},"pack":{"placement":{"directory_path":"/other"}}}}`)
	testing.expect(t, ok2, "lease parsed")
	testing.expect_value(t, on_lease.directory_path, "/d")

	_, none := ctl_lease_peek_parse(`{"data":{"status":"none"}}`)
	testing.expect(t, !none, "no lease -> not parsed")
}

@(test)
test_command_tokens_skips_v2_flag_values :: proc(t: ^testing.T) {
	tokens := command_tokens([]string{"ham-ctl", "review", "post", "--verdict", "approve", "--findings-file", "f.json", "--on-behalf-of", "user"})
	defer delete(tokens)
	testing.expect_value(t, len(tokens), 2)
	if len(tokens) == 2 {
		testing.expect_value(t, tokens[0], "review")
		testing.expect_value(t, tokens[1], "post")
	}
}

// The handoff flags take values: `lease switch --dead-end x task_b` must keep
// task_b as the positional, not x.
@(test)
test_command_tokens_skips_handoff_flag_values :: proc(t: ^testing.T) {
	tokens := command_tokens([]string{"ham-ctl", "lease", "switch", "--dead-end", "tried x", "--next-steps", "do y", "--decision", "z", "task_b", "--summary", "s"})
	defer delete(tokens)
	testing.expect_value(t, len(tokens), 3)
	if len(tokens) == 3 do testing.expect_value(t, tokens[2], "task_b")
}

@(test)
test_m3_ctl_params :: proc(t: ^testing.T) {
	// 1. --require-independent-verify was removed: dropped from the brief
	brief, ok := ctl_task_brief_json([]string{"ham-ctl", "task", "create", "--goal", "g", "--require-independent-verify"}, "")
	defer delete(brief)
	testing.expect(t, ok, "brief present")
	testing.expect_value(t, brief, `{"goal":"g"}`)

	// 2. lease submit --artifacts-file
	sub_p, sub_ok := ctl_v2_lease_submit_params(
		[]string{"ham-ctl", "lease", "submit", "--summary", "done"},
		"",
		"",
		`{"schema_version":1,"files":[{"path":"a.txt","kind":"report"}],"metrics":{"p99_ms":12}}`,
		"/tmp/work",
	)
	defer delete(sub_p)
	testing.expect(t, sub_ok, "lease submit params ok")
	testing.expect(t, strings.contains(sub_p, `"artifacts":{"schema_version":1,`), "artifacts included in lease submit params")

	// 3. review post --on-behalf-of user
	rev_p, rev_ok := ctl_v2_review_post_params(
		[]string{"post", "t1"},
		[]string{"ham-ctl", "review", "post", "t1", "--verdict", "approve", "--on-behalf-of", "user"},
		"",
	)
	defer delete(rev_p)
	testing.expect(t, rev_ok, "review post params ok")
	testing.expect(t, strings.contains(rev_p, `"on_behalf_of":"user"`), "on_behalf_of included in review post params")
	rev_s, rev_s_ok := ctl_v2_review_post_params(
		[]string{"post", "t1"},
		[]string{"ham-ctl", "review", "post", "t1", "--verdict", "request_changes", "--summary", "zero case crashes"},
		"",
	)
	defer delete(rev_s)
	testing.expect(t, rev_s_ok && strings.contains(rev_s, `"summary":"zero case crashes"`), "review post --summary reaches the hub")

	// 4. task-chain summary set (positional, --body, --file)
	sum_p, sum_ok := ctl_v2_task_chain_summary_params(
		[]string{"set", "All foundation tasks done."},
		[]string{"ham-ctl", "task-chain", "summary", "set", "All foundation tasks done."},
		"",
	)
	defer delete(sum_p)
	testing.expect(t, sum_ok, "task-chain summary params ok")
	testing.expect_value(t, sum_p, `{"summary":"All foundation tasks done."}`)

	sum_body, sum_body_ok := ctl_v2_task_chain_summary_params(
		[]string{"set"},
		[]string{"ham-ctl", "task-chain", "summary", "set", "--body", "Curated via --body flag.", "--chain", "ch_1"},
		"",
	)
	defer delete(sum_body)
	testing.expect(t, sum_body_ok, "task-chain summary --body params ok")
	testing.expect_value(t, sum_body, `{"chain_id":"ch_1","summary":"Curated via --body flag."}`)

	sum_file, sum_file_ok := ctl_v2_task_chain_summary_params(
		[]string{"set"},
		[]string{"ham-ctl", "task-chain", "summary", "set", "--file", "/tmp/sum.md"},
		"",
		"Curated via --file flag.\n",
	)
	defer delete(sum_file)
	testing.expect(t, sum_file_ok, "task-chain summary --file params ok")
	testing.expect_value(t, sum_file, `{"summary":"Curated via --file flag."}`)

	// 5. task-chain propose --file --auto-approve
	prop_p, prop_ok := ctl_v2_task_chain_propose_params(
		[]string{"ham-ctl", "task-chain", "propose", "--file", "p.json", "--auto-approve"},
		`{"kind":"split","rationale":"Need child","tasks":[{"title":"New"}]}`,
	)
	defer delete(prop_p)
	testing.expect(t, prop_ok, "task-chain propose params ok")
	testing.expect(t, strings.contains(prop_p, `"tasks":[{"title":"New"}]`), "tasks carried from proposal file")
	testing.expect(t, strings.contains(prop_p, `"auto_approve":true`), "auto_approve appended")

	// 6. task-chain fleet set placement fields
	fleet_body, fleet_ok := ctl_v2_fleet_set_body([]string{
		"ham-ctl", "task-chain", "fleet", "set", "ch_1",
		"--capacity", "4", "--min-warm", "1", "--idle-ttl", "300",
		"--bridge", "br_main", "--provider", "claude", "--model", "opus",
		"--bridge-models", `{"br_main":{"provider":"claude","model":"opus"}}`,
	})
	fleet_b := ctl_json_text(fleet_body)
	defer delete(fleet_b)
	testing.expect(t, fleet_ok, "fleet set body ok")
	testing.expect(t, strings.contains(fleet_b, `"capacity":4`), "capacity")
	testing.expect(t, !strings.contains(fleet_b, `"roles"`), "fleet rows have no roles")
	testing.expect(t, strings.contains(fleet_b, `"bridge_id":"br_main"`), "bridge_id")
	testing.expect(t, strings.contains(fleet_b, `"bridge_models":{"br_main":`), "bridge_models")
}

@(test)
test_m3b_workflow_ctl_params :: proc(t: ^testing.T) {
	// 1. command_tokens skips --inputs-file, --stage, --workflow, --on-output-workflow, --output-schema
	toks := command_tokens([]string{"ham-ctl", "workflow", "run", "fix_flaky_tests", "--chain", "ch_1", "--inputs-file", "in.json", "--input", "target=auth", "--request-id", "stable-key", "--after", "task:t_1"})
	defer delete(toks)
	testing.expect_value(t, len(toks), 3)
	if len(toks) == 3 {
		testing.expect_value(t, toks[0], "workflow")
		testing.expect_value(t, toks[1], "run")
		testing.expect_value(t, toks[2], "fix_flaky_tests")
	}

	// 2. workflow define params
	def_p, def_ok := ctl_v2_workflow_define_params(
		[]string{"ham-ctl", "workflow", "define", "--file", "wf.json", "--name", "custom_wf"},
		`{"kind":"workflow","v":1,"name":"custom_wf","stages":[]}`,
	)
	defer delete(def_p)
	testing.expect(t, def_ok, "workflow define params ok")
	testing.expect(t, strings.contains(def_p, `"name":"custom_wf"`), "name included")
	// The definition document is carried as parsed JSON (key order is not kept).
	def_v, def_parsed := ctl_parse_json_document(def_p)
	def_obj, _ := def_v.(json.Object)
	definition, _ := def_obj["definition"].(json.Object)
	def_kind, _ := definition["kind"].(json.String)
	def_v1, _ := definition["v"].(json.Integer)
	testing.expect(t, def_parsed && def_kind == "workflow" && def_v1 == 1, "definition included")
	_, has_stages := definition["stages"].(json.Array)
	testing.expect(t, has_stages, "definition stages included")

	// 3. workflow run params (merges --inputs-file with repeated --input k=v)
	run_p, run_ok := ctl_v2_workflow_run_params(
		[]string{"run", "explore_plan_build"},
		[]string{"ham-ctl", "workflow", "run", "explore_plan_build", "--chain", "ch_wf", "--request-id", "stable-key", "--input", "goal=Add auth", "--input", "target=src/auth"},
		`{"goal":"from_file","extra":"kept"}`,
	)
	defer delete(run_p)
	testing.expect(t, run_ok, "workflow run params ok")
	testing.expect(t, strings.contains(run_p, `"ref":"explore_plan_build"`), "workflow name included")
	testing.expect(t, strings.contains(run_p, `"chain_id":"ch_wf"`), "chain_id included")
	testing.expect(t, strings.contains(run_p, `"goal":"Add auth"`), "--input overrides --inputs-file key")
	testing.expect(t, strings.contains(run_p, `"extra":"kept"`), "untouched --inputs-file key preserved")
	testing.expect(t, strings.contains(run_p, `"target":"src/auth"`), "second --input included")

	// 4. workflow output params (1 positional vs 2 positionals)
	cid1, stg1, out1, ok1 := ctl_v2_workflow_output_params(
		[]string{"output", "ch_1", "plan"},
		[]string{"ham-ctl", "workflow", "output", "ch_1", "plan"},
	)
	defer delete(out1)
	testing.expect(t, ok1 && cid1 == "ch_1" && stg1 == "plan", "2-positional workflow output")
	testing.expect_value(t, out1, `{"run_id":"ch_1","stage_key":"plan"}`)

	cid2, stg2, out2, ok2 := ctl_v2_workflow_output_params(
		[]string{"output", "plan"},
		[]string{"ham-ctl", "workflow", "output", "plan"},
	)
	defer delete(out2)
	testing.expect(t, !ok2 && cid2 == "" && stg2 == "", "stage output requires an explicit run and stage")
	testing.expect_value(t, out2, "")

    // Whole-run retry requires a concurrency token and a reason.
    rcid, rtgt, retry_p, rok := ctl_v2_workflow_retry_params(
        []string{"retry", "run_1"},
        []string{"ham-ctl", "workflow", "retry", "run_1", "--expected-revision", "2", "--reason", "correct inputs"},
    )
    defer delete(retry_p)
    testing.expect(t, rok && rcid == "run_1" && rtgt == "", "whole-run retry")
    testing.expect_value(t, retry_p, `{"run_id":"run_1","reason":"correct inputs","expected_revision":2}`)
    _, _, _, stage_retry := ctl_v2_workflow_retry_params([]string{"retry", "run_1", "plan"}, []string{"--cascade"})
    testing.expect(t, !stage_retry, "obsolete stage/cascade retry rejected")

	// 6. brief string output + on_output and workflow proposal
	brief_wf, bok := ctl_task_brief_json(
		[]string{"ham-ctl", "task", "create", "--goal", "triage", "--output-schema", "task_list.v1", "--on-output-workflow", "fix_flaky_tests"},
		"",
	)
	defer delete(brief_wf)
	testing.expect(t, bok, "brief with output-schema and on-output-workflow ok")
	testing.expect(t, strings.contains(brief_wf, `"output":"task_list.v1"`), "string output contract")
	testing.expect(t, strings.contains(brief_wf, `"on_output":{"start_workflow":"fix_flaky_tests"}`), "on_output start_workflow")

	wf_prop, wpok := ctl_v2_task_chain_propose_params(
		[]string{"ham-ctl", "task-chain", "propose", "--file", "wf_prop.json", "--auto-approve"},
		`{"kind":"workflow_run","workflow":"fix_flaky_tests","inputs":{"target":"auth"}}`,
	)
	defer delete(wf_prop)
	testing.expect(t, wpok, "workflow proposal params ok")
	testing.expect(t, strings.contains(wf_prop, `"workflow":"fix_flaky_tests"`), "workflow ref in proposal")
	testing.expect(t, strings.contains(wf_prop, `"inputs":{"target":"auth"}`), "inputs in proposal")
}


// REQ-MW-5/9: cancel always identifies an execution; delayed commands cannot
// silently retarget whichever generation happens to be current.
@(test)
test_workflow_cancel_params_require_execution :: proc(t: ^testing.T) {
 tokens := []string{"cancel","wrun_1"}
 missing, _ := ctl_v2_workflow_cancel_params(tokens,nil)
 testing.expect_value(t,missing,"")
 id, params := ctl_v2_workflow_cancel_params(tokens,[]string{"--execution","2","--reason","stop"})
 defer delete(params)
 testing.expect_value(t,id,"wrun_1")
 testing.expect(t,strings.contains(params,`"execution_no":2`),"execution is carried through the transport")
}

// `task cancel` must send the hub's whole cancel contract: the hub refuses a
// cancel without reason and request_id (task_cancel.odin), and a generation
// precondition (> 0) is only sent when asked for.
@(test)
test_task_cancel_body_carries_cancel_contract :: proc(t: ^testing.T) {
 defaults := string(ctl_v2_task_cancel_body([]string{"ham-ctl","task","cancel","task_a"}).(httpc.Json_Body).encoded)
 testing.expectf(t,strings.contains(defaults,`"reason":"Task cancellation requested via CLI"`),"default reason: %s",defaults)
 testing.expectf(t,strings.contains(defaults,`"request_id":"req_`),"generated request_id: %s",defaults)
 // json.marshal keeps the zero; the hub reads 0 as "no generation precondition".
 testing.expectf(t,strings.contains(defaults,`"expected_generation":0`),"no generation precondition unless asked: %s",defaults)
 explicit := string(ctl_v2_task_cancel_body([]string{"ham-ctl","task","cancel","task_a","--reason","obsolete","--request-id","cancel-1","--expected-generation","4"}).(httpc.Json_Body).encoded)
 testing.expect_value(t,explicit,`{"reason":"obsolete","request_id":"cancel-1","expected_generation":4}`)
}

@(test)
test_live_requirements_ctl_context_flags :: proc(t: ^testing.T) {
    args := []string{"ham-ctl","review","post","--requirements-revision","7","--expected-attempt","2","--expected-head","abc","--lease","lease_a","--verdict","approve","task_a"};
    tokens := command_tokens(args)
    defer delete(tokens)
    testing.expect_value(t,len(tokens),3)
    if len(tokens)==3 do testing.expect_value(t,tokens[2],"task_a")
    review,ok := ctl_v2_review_post_params(tokens[1:],args,"")
    defer delete(review)
    testing.expect(t,ok && strings.contains(review,`"requirements_revision":7`) && strings.contains(review,`"expected_attempt_no":2`) && strings.contains(review,`"expected_head":"abc"`) && strings.contains(review,`"lease_id":"lease_a"`))
    heartbeat := ctl_v2_heartbeat_params([]string{"--lease","lease_a","--acknowledge-requirements-revision","7"})
    testing.expect(t,strings.contains(heartbeat,`"acknowledge_requirements_revision":7`))
    submit,sok := ctl_v2_lease_submit_params([]string{"--summary","done","--lease","lease_a","--requirements-revision","7"},"","","","/work")
    defer delete(submit)
    testing.expect(t,sok && strings.contains(submit,`"requirements_revision":7`) && strings.contains(submit,`"lease_id":"lease_a"`))
    update := ctl_agentmode_task_update_params("task_a",with_kr([]string{"--goal","new objective","--acceptance","new acceptance","--reason","scope changed","--expected-requirements-revision","7"}))
    testing.expect(t,!strings.contains(update,"new objective") && !strings.contains(update,"scope changed") && strings.contains(update,`"expected_requirements_revision":7`))
    opened := unseal_out(update)
    testing.expect(t,strings.contains(opened,"new objective") && strings.contains(opened,"new acceptance") && strings.contains(opened,"scope changed"))
    token,_:=ctl_vault_seal("prior objective",tkr(CTL_TEST_WRITE_KEY),context.temp_allocator)
    history:=unseal_out(json_object_from_slice([]string{json_kv("history",strings.concatenate({"Before: ",token,"\nAfter: ",token},context.temp_allocator))}))
    testing.expect(t,strings.contains(history,"Before: prior objective") && !strings.contains(history,"vault:v2:"))

}

@(test)
test_explicit_claim_params_separate_target :: proc(t: ^testing.T) {
    params := ctl_v2_lease_claim_params("task_requested", []string{"--instance", "inst_target", "--reason", "resume"})
    defer delete(params)
    testing.expect(t, strings.contains(params, `"task_id":"task_requested"`))
    testing.expect(t, strings.contains(params, `"instance_id":"inst_target"`))
    testing.expect(t, !strings.contains(params, "agent_id"), "the server resolves durable identity")
}

@(test)
test_explicit_claim_generation_and_request_identity :: proc(t: ^testing.T) {
    params := ctl_v2_lease_claim_params("task_requested", []string{"--expected-generation", "42", "--request-id", "transfer-42"})
    defer delete(params)
    testing.expect(t, strings.contains(params, `"expected_generation":42`))
    testing.expect(t, strings.contains(params, `"request_id":"transfer-42"`))
}

@(test)
test_minimal_claim_generates_audit_identity_without_generation :: proc(t: ^testing.T) {
    first := ctl_v2_lease_claim_params("task_requested", nil)
    second := ctl_v2_lease_claim_params("task_requested", nil)
    defer delete(first)
    defer delete(second)
    testing.expect(t, strings.contains(first, `"request_id":"req_`))
    testing.expect(t, strings.contains(first, `"reason":"Explicit task ownership requested via CLI"`))
    testing.expect(t, !strings.contains(first, "expected_generation"))
    testing.expect(t, first != second)
}

// REQ-OVF-3: `summary get` is a read, never a write of the literal "get";
// every documented set form keeps its write meaning.
@(test)
test_task_chain_summary_get_is_read_only :: proc(t: ^testing.T) {
	Case :: struct {
		tokens: []string,
		args:   []string,
		op:     Ctl_Chain_Summary_Op,
	}
	cases := []Case{
		{[]string{"get"}, []string{"ham-ctl", "task-chain", "summary", "get"}, .Get},
		{[]string{"show"}, []string{"ham-ctl", "task-chain", "summary", "show"}, .Get},
		{[]string{}, []string{"ham-ctl", "task-chain", "summary"}, .Get},
		{[]string{"get", "chain_x"}, []string{"ham-ctl", "task-chain", "summary", "get", "chain_x"}, .Get},
		{[]string{"get"}, []string{"ham-ctl", "task-chain", "summary", "get", "--chain", "chain_x"}, .Get},
		// A read verb combined with write input is refused, never guessed.
		{[]string{"get"}, []string{"ham-ctl", "task-chain", "summary", "get", "--body", "x"}, .Invalid},
		{[]string{"get"}, []string{"ham-ctl", "task-chain", "summary", "get", "--stdin"}, .Invalid},
		{[]string{"get", "a", "b"}, []string{"ham-ctl", "task-chain", "summary", "get", "a", "b"}, .Invalid},
		// Documented write forms.
		{[]string{"set", "text"}, []string{"ham-ctl", "task-chain", "summary", "set", "text"}, .Set},
		{[]string{"set", "get"}, []string{"ham-ctl", "task-chain", "summary", "set", "get"}, .Set},
		{[]string{"Some notes"}, []string{"ham-ctl", "task-chain", "summary", "Some notes"}, .Set},
		{[]string{}, []string{"ham-ctl", "task-chain", "summary", "--body", "b"}, .Set},
		{[]string{}, []string{"ham-ctl", "task-chain", "summary", "--stdin"}, .Set},
	}
	for c in cases {
		testing.expectf(t, ctl_v2_task_chain_summary_op(c.tokens, c.args) == c.op, "%v -> %v", c.args, c.op)
	}

	// The write body parser never turns a read into text.
	for verb in ([]string{"get", "show"}) {
		_, wrote := ctl_v2_task_chain_summary_params([]string{verb}, []string{"ham-ctl", "task-chain", "summary", verb}, "")
		testing.expectf(t, !wrote, "summary %s must not produce write params", verb)
	}
	_, bare_wrote := ctl_v2_task_chain_summary_params([]string{}, []string{"ham-ctl", "task-chain", "summary"}, "")
	testing.expect(t, !bare_wrote, "bare summary must not produce write params")

	// `set get` still writes the literal text when the user says so.
	lit, lit_ok := ctl_v2_task_chain_summary_params([]string{"set", "get"}, []string{"ham-ctl", "task-chain", "summary", "set", "get"}, "")
	defer delete(lit)
	testing.expect(t, lit_ok, "set get writes")
	testing.expect_value(t, lit, `{"summary":"get"}`)

	// Get params: current chain by default, explicit chain by flag or positional.
	cur := ctl_v2_task_chain_summary_get_params([]string{"get"}, []string{"ham-ctl", "task-chain", "summary", "get"})
	defer delete(cur)
	testing.expect_value(t, cur, `{}`)
	by_flag := ctl_v2_task_chain_summary_get_params([]string{"get"}, []string{"ham-ctl", "task-chain", "summary", "get", "--chain", "chain_x"})
	defer delete(by_flag)
	testing.expect_value(t, by_flag, `{"chain_id":"chain_x"}`)
	by_pos := ctl_v2_task_chain_summary_get_params([]string{"get", "chain_y"}, []string{"ham-ctl", "task-chain", "summary", "get", "chain_y"})
	defer delete(by_pos)
	testing.expect_value(t, by_pos, `{"chain_id":"chain_y"}`)
}

// SCHED-0c (REQ-SCHED-8): removed role flags are refused by name with the
// replacement; `--role` stays valid for chain membership.
@(test)
test_removed_role_flags_are_refused :: proc(t: ^testing.T) {
	cases := []struct{ args: []string, flag, code: string }{
		{[]string{"ham-ctl", "task", "create", "--title", "x", "--review-role", "reviewer"}, "--review-role", "review_roles_removed"},
		{[]string{"ham-ctl", "task", "create", "--title", "x", "--review-roles", "a,b"}, "--review-roles", "review_roles_removed"},
		{[]string{"ham-ctl", "task", "update", "t1", "--clear-review-roles"}, "--clear-review-roles", "review_roles_removed"},
		{[]string{"ham-ctl", "task-chain", "fleet", "set", "c1", "--agent", "agt_a", "--roles", "worker"}, "--roles", "fleet_roles_removed"},
		{[]string{"ham-ctl", "task-chain", "fleet", "pause", "c1", "--agent", "agt_a", "--role", "reviewer"}, "--role", "fleet_roles_removed"},
		{[]string{"ham-ctl", "agents", "list", "--target-role", "x"}, "--target-role", "role_flag_removed"},
	}
	for c in cases {
		cmd := command_tokens(c.args)
		defer delete(cmd)
		flag, code, message, found := ctl_removed_role_flag(cmd[:], c.args)
		testing.expectf(t, found && flag == c.flag && code == c.code, "%v -> %s %s", c.args, flag, code)
		testing.expect(t, message != "", "message names the replacement")
		out := ctl_removed_role_flag_json(flag, code, message)
		testing.expectf(t, strings.contains(out, `"ok":false`) && strings.contains(out, c.code), "json: %s", out)
	}
	ok_args := []string{"ham-ctl", "task-chains", "members", "--chain", "c1", "add", "--agent", "inst_1", "--role", "member"}
	ok_cmd := command_tokens(ok_args)
	defer delete(ok_cmd)
	_, _, _, member_flagged := ctl_removed_role_flag(ok_cmd[:], ok_args)
	testing.expect(t, !member_flagged, "members add --role stays valid")
}

// --review-focus must be <agent>=<text>; --reviewer accepts `user`;
// task create requires --assignee unless a brief file names one.
@(test)
test_review_focus_reviewer_user_and_assignee_required :: proc(t: ^testing.T) {
	_, bad_ok := ctl_review_focus_flags_valid([]string{"ham-ctl", "--review-focus", "no-equals"})
	testing.expect(t, !bad_ok, "malformed review focus refused")
	_, empty_ok := ctl_review_focus_flags_valid([]string{"ham-ctl", "--review-focus", "agt_a="})
	testing.expect(t, !empty_ok, "empty review focus text refused")
	_, good_ok := ctl_review_focus_flags_valid([]string{"ham-ctl", "--review-focus", "agt_a=check x=y"})
	testing.expect(t, good_ok, "text may contain '='")
	agent, text, split_ok := ctl_split_review_focus("agt_a=check x=y")
	testing.expect(t, split_ok && agent == "agt_a" && text == "check x=y", "split at the first '='")

	testing.expect(t, ctl_task_reviewer_flags_valid([]string{"ham-ctl", "--reviewer", "agt_a,user"}, false), "user reviewer accepted")
	testing.expect(t, !ctl_task_reviewer_flags_valid([]string{"ham-ctl", "--reviewer", "user_proxy"}, false), "user_proxy refused")

	testing.expect(t, ctl_task_create_assignee_valid([]string{"ham-ctl", "task", "create", "--assignee", "agt_w"}), "assignee given")
	testing.expect(t, ctl_task_create_assignee_valid([]string{"ham-ctl", "task", "create", "--brief-file", "b.json"}), "brief file checked by the hub")
	testing.expect(t, !ctl_task_create_assignee_valid([]string{"ham-ctl", "task", "create", "--title", "x"}), "missing assignee refused")
}

@(test)
test_lease_submit_passes_worktree_selection_inputs :: proc(t: ^testing.T) {
	context.allocator=context.temp_allocator
	lease, ok := ctl_lease_peek_parse(`{
		"lease":{"lease_id":"lse_a","task_id":"task_a","placement":{"directory_path":"/shared"}},
		"pack":{"placement":{"workdir":"/placed"}}
	}`)
	if !testing.expect(t,ok) do return
	fields, built := ctl_v2_lease_submit_params({"--summary","ready","--workdir","/explicit"},cwd_override="/managed",peeked_lease_id=lease.lease_id,placement=lease)
	if !testing.expect(t,built) do return
	for want in ([?]string{`"placement_workdir":"/placed"`,`"workdir":"/explicit"`,`"cwd":"/managed"`}) {
		testing.expect(t,strings.contains(fields,want),want)
	}
	testing.expect(t,!strings.contains(fields,"registered_"),"no registered worktree fields")
	tokens := command_tokens({"ham-ctl","lease","submit","--workdir","/explicit","--summary","ready"})
	defer delete(tokens)
	testing.expect_value(t,len(tokens),2)
}

// REQ-TV2-1 / M2: configured verification commands were removed from the CLI.
// The old brief and submit flags are accepted, reported on stderr and never sent.

@(test)
test_submit_accepts_and_drops_removed_verify_flags :: proc(t: ^testing.T) {
	args := []string{"ham-ctl", "lease", "submit", "--summary", "done", "--verify", "make test", "--skip-verify", "--skip-verify-reason", "offline", "--auto"}
	p, ok := ctl_v2_lease_submit_params(args, cwd_override = "/work")
	defer delete(p)
	testing.expect(t, ok, "old flags do not fail submit")
	testing.expect_value(t, p, `{"summary":"done","cwd":"/work"}`)
	removed := ctl_lease_submit_removed_flags(args)
	testing.expect_value(t, strings.join(removed, ",", context.temp_allocator), "--verify,--skip-verify,--skip-verify-reason,--auto")
	testing.expect_value(t, len(ctl_lease_submit_removed_flags([]string{"ham-ctl", "lease", "submit", "--summary", "x"})), 0)

	// The removed value flags still consume their value, so it never becomes a positional.
	tokens := command_tokens(args)
	defer delete(tokens)
	testing.expect_value(t, len(tokens), 2)

	_, no_summary := ctl_v2_lease_submit_params([]string{"ham-ctl", "lease", "submit"}, cwd_override = "/work")
	testing.expect(t, !no_summary, "--summary is still required")
}

@(test)
test_brief_drops_removed_verify_fields :: proc(t: ^testing.T) {
	args := []string{"ham-ctl", "task", "create", "--goal", "g", "--acceptance", "a", "--verify", "make test", "--auto-submit", "--require-independent-verify"}
	brief, ok := ctl_task_brief_json(args, "")
	defer delete(brief)
	testing.expect(t, ok, "brief present")
	testing.expect_value(t, brief, `{"goal":"g","acceptance":["a"]}`)
	testing.expect_value(t, strings.join(ctl_task_brief_removed_fields(args, ""), ",", context.temp_allocator), "verify,auto_submit,require_independent_verify")

	file := `{"goal":"f","acceptance":["x"],"verify":"go test ./...","auto_submit":true,"require_independent_verify":false}`
	fb, fok := ctl_task_brief_json([]string{"ham-ctl"}, file)
	defer delete(fb)
	testing.expect(t, fok, "file brief present")
	testing.expect_value(t, fb, `{"goal":"f","acceptance":["x"]}`)
	testing.expect_value(t, strings.join(ctl_task_brief_removed_fields([]string{"ham-ctl", "--verify", "x"}, file), ",", context.temp_allocator), "verify,auto_submit,require_independent_verify")

	// A verify-only update sends no brief at all.
	_, only := ctl_task_brief_json([]string{"ham-ctl", "task", "update", "t1", "--verify", "make"}, "")
	testing.expect(t, !only, "verify-only update carries no brief")
	// A key nested deeper than the brief's top level is not a removed field.
	testing.expect_value(t, len(ctl_task_brief_removed_fields([]string{"ham-ctl"}, `{"goal":"g","output":{"verify":"x"}}`)), 0)
}
