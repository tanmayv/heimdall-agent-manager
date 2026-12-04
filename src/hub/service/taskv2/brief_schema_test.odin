package taskv2

import "core:fmt"
import "core:strings"
import "core:testing"
import domain "odin_test:hub/domain"
import jsonx "odin_test:lib/jsonx"
import iface "odin_test:hub/repository/iface"

// REQ-TV2-4: chain.propose (pending and auto-approved) and proposal approval
// apply the same brief schema and reviewer identity contract as task create/update.
@(test)
test_chain_propose_and_decide_enforce_brief_contract :: proc(t: ^testing.T) {
	fx, log, ok := lease_fixture(t, "brief_schema_propose")
	defer lease_fixture_close(fx, log)
	if !ok do return
	chain := seed_live_chain(t, fx, "chain_bs")
	chain.publish_state = .Draft
	chain.published_at = ""
	chain.coordinator_agent_instance_id = "inst_coord"
	_, _, _ = iface.taskchain_save_chain(&fx.repo, chain)
	seed_instance(fx, chain, "inst_coord", "coordinator", "br_1", "idle", role = "coordinator")
	seed_agent(fx, "agt_rev")
	coord := Actor{kind = ACTOR_AGENT, id = "inst_coord"}

	bad_specs := [?]struct{name, tasks, code, needle: string}{
		{"unknown key", `[{"id":"bs_1","title":"T","brief":{"goal":"g","acceptance":["a"],"assignee":"agt_w","bogus":1}}]`, "unknown_brief_fields", `"unknown_brief_fields":["bogus"]`},
		{"instance reviewer", `[{"id":"bs_1","title":"T","brief":{"goal":"g","acceptance":["a"],"assignee":"agt_w","reviewers":["inst_bad"]}}]`, "reviewer_must_be_agent_id", "inst_bad"},
		{"unknown reviewer", `[{"id":"bs_1","title":"T","brief":{"goal":"g","acceptance":["a"],"assignee":"agt_w","reviewers":["agt_nobody"]}}]`, "reviewer_must_be_agent_id", "agt_nobody"},
	}
	for spec in bad_specs {
		for auto in ([]bool{false, true}) {
			_, pok, perr := chain_propose(&fx.svc, chain.chain_id, "u1", coord, Propose_Input{kind = "task", tasks_json = spec.tasks, auto_approve = auto})
			testing.expectf(t, !pok && perr.code == .Validation_Failed && strings.contains(perr.details_json, fmt.tprintf(`"code":"%s"`, spec.code)) && strings.contains(perr.details_json, spec.needle), "%s (auto_approve=%v): %s", spec.name, auto, perr.details_json)
			stored, _, _ := iface.taskchain_get_chain(&fx.repo, chain.chain_id)
			testing.expectf(t, chain_proposal_json(stored) == "", "%s: no proposal stored", spec.name)
			_, has_task, _ := iface.taskchain_get_task(&fx.repo, "bs_1")
			testing.expectf(t, !has_task, "%s: nothing materialized", spec.name)
		}
	}

	// A proposal already pending with a bad brief (stored before this check)
	// is refused on approval, not materialized.
	stored, _, _ := iface.taskchain_get_chain(&fx.repo, chain.chain_id)
	stored.defaults_json = set_chain_proposal_json(stored.defaults_json, `{"status":"pending","kind":"task","tasks":[{"id":"bs_1","title":"T","brief":{"goal":"g","acceptance":["a"],"assignee":"agt_w","reviewers":["inst_bad"]}}]}`)
	_, _, _ = iface.taskchain_save_chain(&fx.repo, stored)
	_, _, dok, derr := chain_proposal_decide(&fx.svc, chain.chain_id, "u1", Actor{kind = ACTOR_USER, id = "u1"}, "approve")
	testing.expectf(t, !dok && strings.contains(derr.details_json, "reviewer_must_be_agent_id"), "pending bad proposal refused on approve: %s", derr.details_json)
	_, has_task, _ := iface.taskchain_get_task(&fx.repo, "bs_1")
	testing.expect(t, !has_task, "refused approval materializes nothing")
	_, _, _, _ = chain_proposal_decide(&fx.svc, chain.chain_id, "u1", Actor{kind = ACTOR_USER, id = "u1"}, "reject")

	// Valid: a durable reviewer agent, and the shorthand spec (no brief object).
	seed_fleet(fx, chain, "agt_w")
	seed_fleet(fx, chain, "agt_rev")
	keys: string
	_, gok, gerr := chain_propose(&fx.svc, chain.chain_id, "u1", coord, Propose_Input{kind = "task", auto_approve = true,
		tasks_json = `[{"id":"bs_ok","title":"T","brief":{"goal":"g","acceptance":["a"],"assignee":"agt_w","reviewers":["agt_rev"]}},{"id":"bs_short","title":"Short","acceptance":["a"],"assignee":"agt_w"}]`}, &keys)
	testing.expectf(t, gok, "valid proposal: %s %s", gerr.message, gerr.details_json)
	ok_task, has_ok, _ := iface.taskchain_get_task(&fx.repo, domain.Task_ID(jsonx.extract_string(keys, "bs_ok", "", true, context.temp_allocator)))
	testing.expect(t, has_ok && strings.contains(ok_task.brief_json, "agt_rev"), "valid proposal materialized with its reviewer")
	short_task, has_short, _ := iface.taskchain_get_task(&fx.repo, domain.Task_ID(jsonx.extract_string(keys, "bs_short", "", true, context.temp_allocator)))
	testing.expect(t, has_short && brief_assignee(short_task.brief_json) == "agt_w", "the shorthand carries its assignee")
	// A proposal without an assignee is refused with assignee_required.
	_, nok, nerr := chain_propose(&fx.svc, chain.chain_id, "u1", coord, Propose_Input{kind = "task", auto_approve = true, tasks_json = `[{"id":"bs_none","title":"T","brief":{"goal":"g","acceptance":["a"]}}]`})
	testing.expectf(t, !nok && strings.contains(nerr.details_json, `"code":"assignee_required"`), "proposal without an assignee: %s", nerr.details_json)
}

@(test)
test_proposal_keys_unique_per_chain :: proc(t: ^testing.T) {
	fx, log, ok := lease_fixture(t, "proposal_keys")
	defer lease_fixture_close(fx, log)
	if !ok do return
	first := seed_live_chain(t, fx, "chain_keys_a")
	second := seed_chain(t, fx, "chain_keys_b", true)
	actor := Actor{kind = ACTOR_USER, id = "u1"}
	specs :: `[{"id":"check","title":"Check result","assignee":"agt_w","depends_on":["build"]},{"id":"build","title":"Build","assignee":"agt_w"}]`
	source := Propose_Input{kind = "task", tasks_json = specs, auto_approve = true}
	a, b: string
	_, first_ok, first_err := chain_propose(&fx.svc, first.chain_id, "u1", actor, source, &a)
	if !testing.expect(t, first_ok, first_err.message) do return
	_, second_ok, second_err := chain_propose(&fx.svc, second.chain_id, "u1", actor, source, &b)
	if !testing.expect(t, second_ok, second_err.message) do return

	build_a := domain.Task_ID(jsonx.extract_string(a, "build", "", true, context.temp_allocator))
	build_b := domain.Task_ID(jsonx.extract_string(b, "build", "", true, context.temp_allocator))
	check_a := domain.Task_ID(jsonx.extract_string(a, "check", "", true, context.temp_allocator))
	testing.expect(t, strings.has_prefix(string(build_a), "task_") && strings.has_prefix(string(build_b), "task_") && build_a != build_b, "same key in two chains maps to distinct Hub identities")
	edges, edge_err := iface.taskchain_list_work_dependencies_by_dependent(&fx.repo, first.chain_id, "u1", task_item_ref(check_a))
	testing.expect(t, edge_err.code == .None && len(edges) == 1 && edges[0].prerequisite.id == string(build_a), "forward reference points to its own chain's task")

	_, dup_ok, dup_err := chain_propose(&fx.svc, first.chain_id, "u1", actor, source)
	testing.expect(t, !dup_ok && dup_err.code == .Conflict && dup_err.details_json == `{"code":"duplicate_task_key"}`)
	dupe := Propose_Input{kind = "task", tasks_json = `[{"id":"same","title":"One","assignee":"agt_w"},{"id":"same","title":"Two","assignee":"agt_w"}]`}
	_, batch_ok, batch_err := chain_propose(&fx.svc, second.chain_id, "u1", actor, dupe)
	testing.expect(t, !batch_ok && batch_err.code == .Conflict && batch_err.details_json == dup_err.details_json)
	tasks, tasks_err := iface.taskchain_list_tasks_by_chain(&fx.repo, second.chain_id, "u1")
	testing.expect(t, tasks_err.code == .None && len(tasks) == 2, "duplicate batch leaves the chain unchanged")

	// A later proposal cannot give a new ticket the name of work that already
	// has a canonical ID, even if the earlier ticket's key was different.
	canonical := string(build_a)
	shadow_specs := strings.concatenate({`[{"id":"`, canonical, `","title":"Duplicate reference name","assignee":"agt_w"}]`}, context.temp_allocator)
	for auto in ([]bool{false, true}) {
		_, shadow_ok, shadow_err := chain_propose(&fx.svc, first.chain_id, "u1", actor, {kind = "task", tasks_json = shadow_specs, auto_approve = auto})
		testing.expect(t, !shadow_ok && shadow_err.code == .Conflict && shadow_err.details_json == dup_err.details_json, "canonical IDs reserve the name in their chain")
	}
	before, before_err := iface.taskchain_list_tasks_by_chain(&fx.repo, first.chain_id, "u1")
	testing.expect(t, before_err.code == .None && len(before) == 2, "rejected proposals inserted nothing")

	later_specs := strings.concatenate({
		`[{"id":"followup","title":"Follow up","depends_on":["`, canonical,
		`"],"brief":{"assignee":"agt_w","goal":"Follow up","acceptance":["done"],"inputs":["output:`, canonical,
		`","facet:`, canonical, `:1:handoff"]}}]`,
	}, context.temp_allocator)
	later_keys: string
	_, later_ok, later_err := chain_propose(&fx.svc, first.chain_id, "u1", actor, {kind = "task", tasks_json = later_specs, auto_approve = true}, &later_keys)
	if !testing.expect(t, later_ok, later_err.message) do return
	later_id := domain.Task_ID(jsonx.extract_string(later_keys, "followup", "", true, context.temp_allocator))
	later_edges, later_edge_err := iface.taskchain_list_work_dependencies_by_dependent(&fx.repo, first.chain_id, "u1", task_item_ref(later_id))
	testing.expect(t, later_edge_err.code == .None && len(later_edges) == 1 && later_edges[0].prerequisite.id == canonical, "the canonical dependency still refers to the original task")
	later_task, later_found, _ := iface.taskchain_get_task(&fx.repo, later_id)
	later_inputs := jsonx.extract_string_array(later_task.brief_json, "inputs", true, context.temp_allocator)
	testing.expect(t, later_found && len(later_inputs) == 2 && later_inputs[0] == fmt.tprintf("output:%s", canonical) && later_inputs[1] == fmt.tprintf("facet:%s:1:handoff", canonical), "canonical brief inputs still refer to the original task")
}
