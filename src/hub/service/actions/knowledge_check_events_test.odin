package actions

import "core:fmt"
import "core:strings"
import "core:testing"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import sqlite "odin_test:hub/repository/sqlite"
import content "odin_test:hub/service/content"
import vault "odin_test:lib/vault"

kc_found_data :: `{"project_id":"proj_kc","generation":1,"through":"2026-12-01T02:00:00Z","new_task_count":3,"new_decision_count":2,"new_dead_end_count":0,"topic_ids":["ktop_a","ktop_b"],"topic_count":2,"max_task_count":2,"matches":["ktop_a:task_1","ktop_a:task_2","ktop_b:task_3"]}`
kc_clear_data :: `{"generation":1,"through":"2026-12-01T02:00:00Z","new_task_count":1,"new_decision_count":0,"new_dead_end_count":0}`

// Runs the real apply hook, then fails: the state write must roll back.
kc_apply_then_fail :: proc(uow: ^iface.Unit_Of_Work, owner, bridge_id: string, event: contracts.Bridge_Event) -> (string, domain.Domain_Error) {
	reason, err := content.knowledge_check_event_apply(uow, owner, bridge_id, event)
	if reason != "" || err.code != .None do return reason, err
	return "", domain.domain_error(.Internal_Error, "injected after the state write")
}

@(test)
test_knowledge_check_events_move_the_check_and_emit_once :: proc(t: ^testing.T) {
	action_test_case(t, knowledge_check_events_scenario)
}

knowledge_check_events_scenario :: proc(t: ^testing.T, f: ^Action_Test) {
	tc_impl: sqlite.Taskchain_Repo_SQLite
	f.repos.taskchains = sqlite.new_taskchain_repository(&tc_impl, &f.db)
	for q in ([]string{
		`INSERT INTO task_chains(chain_id,owner_user_id,title,created_at,updated_at) VALUES('chain_kc','owner','c','1','1'),('chain_clear','owner','c','1','1'),('chain_fail','owner','c','1','1'),('chain_ten','owner','c','1','1');`,
		`UPDATE task_chains SET status='completed',completion_summary='done',completed_at='2026-12-01T04:00:00Z';`,
	}) {
		if !testing.expect(t, sqlite.exec(&f.db, q), q) do return
	}
	repo := &f.repos.taskchains
	svc := content.Content_Service{uow_factory = &f.factory, clock = &f.clock, ids = &f.ids, taskchains = repo}
	auth := contracts.Auth_Context{kind = .Bridge_Token, user_id = "owner", bridge_id = "brg_kc"}
	ingest :: proc(svc: ^content.Content_Service, auth: contracts.Auth_Context, event: contracts.Bridge_Event, types := content.BRIDGE_EVENT_TYPES) -> string {
		r := content.bridge_event_ingest(svc, auth, event, true, types)
		return r.reason if r.status == "rejected" else r.status
	}
	state :: proc(repo: ^iface.Taskchain_Repository, chain: string) -> string {
		check, _, _ := repo.knowledge_check_get(repo.ctx, "owner", chain)
		return check.state
	}

	// Malformed results are refused before anything moves.
	testing.expect_value(t, ingest(&svc, auth, bridge_test_event(contracts.Knowledge_Check_Event_Type, "chain_kc:2", "chain_kc", kc_found_data)), "invalid_data")
	no_topics, _ := strings.replace(kc_found_data, `"topic_ids":["ktop_a","ktop_b"]`, `"topic_ids":[]`, 1, context.temp_allocator)
	testing.expect_value(t, ingest(&svc, auth, bridge_test_event(contracts.Knowledge_Check_Event_Type, "chain_kc:1", "chain_kc", no_topics)), "invalid_data")
	unlisted, _ := strings.replace(kc_found_data, `"ktop_b:task_3"`, `"ktop_c:task_3"`, 1, context.temp_allocator)
	testing.expect_value(t, ingest(&svc, auth, bridge_test_event(contracts.Knowledge_Check_Event_Type, "chain_kc:1", "chain_kc", unlisted)), "invalid_data")
	testing.expect_value(t, state(repo, "chain_kc"), "unchecked")

	// Found: needs_action, one event without the per-task matches; replay is a no-op.
	testing.expect_value(t, ingest(&svc, auth, bridge_test_event(contracts.Knowledge_Check_Event_Type, "chain_kc:1", "chain_kc", kc_found_data)), "accepted")
	testing.expect_value(t, ingest(&svc, auth, bridge_test_event(contracts.Knowledge_Check_Event_Type, "chain_kc:1", "chain_kc", kc_found_data)), "duplicate")
	outbox, _ := bridge_test_counts(t, f, contracts.Knowledge_Check_Event_Type)
	testing.expect_value(t, outbox, i64(1))
	check, found, _ := repo.knowledge_check_get(repo.ctx, "owner", "chain_kc")
	if !testing.expect(t, found) do return
	testing.expect_value(t, check.state, "needs_action")
	testing.expect_value(t, check.check_id, "chain_kc:1")
	if testing.expect_value(t, len(check.topics), 2) {
		testing.expect_value(t, check.topics[0].topic_id, "ktop_a")
		testing.expect_value(t, strings.join(check.topics[0].task_ids, ",", context.temp_allocator), "task_1,task_2")
		testing.expect_value(t, strings.join(check.topics[1].task_ids, ",", context.temp_allocator), "task_3")
	}
	uow, begun, _ := iface.unit_of_work_begin(&f.factory)
	if !testing.expect(t, begun) do return
	row, has_row, _ := uow.repos.event_outbox.next(uow.repos.event_outbox.ctx)
	iface.unit_of_work_rollback(&uow)
	if !testing.expect(t, has_row) do return
	testing.expect_value(t, row.subject, "ev.owner.chain.chain_kc.knowledge_check")
	testing.expect(t, strings.contains(row.envelope_json, `"topic_ids":["ktop_a","ktop_b"]`), row.envelope_json)
	testing.expect(t, !strings.contains(row.envelope_json, "task_1"), row.envelope_json)

	// A result for an older or newer generation is stale and stores nothing.
	stale, _ := strings.replace(kc_found_data, `"generation":1`, `"generation":2`, 1, context.temp_allocator)
	testing.expect_value(t, ingest(&svc, auth, bridge_test_event(contracts.Knowledge_Check_Event_Type, "chain_kc:2", "chain_kc", stale)), "stale")
	_, receipts := bridge_test_counts(t, f, contracts.Knowledge_Check_Event_Type)
	testing.expect_value(t, receipts, 1)

	// Clear: no_action and no event.
	testing.expect_value(t, ingest(&svc, auth, bridge_test_event(contracts.Knowledge_Check_Clear_Event_Type, "chain_clear:1", "chain_clear", kc_clear_data)), "accepted")
	testing.expect_value(t, state(repo, "chain_clear"), "no_action")
	outbox, _ = bridge_test_counts(t, f, contracts.Knowledge_Check_Clear_Event_Type)
	testing.expect_value(t, outbox, i64(1))

	// Up to Knowledge_Check_Max_Topics (10) topics are accepted; one more is not.
	topics_data :: proc(n: int) -> string {
		ids := make([dynamic]string, context.temp_allocator)
		matches := make([dynamic]string, context.temp_allocator)
		for i in 0 ..< n {
			append(&ids, fmt.tprintf(`"ktop_%02d"`, i))
			append(&matches, fmt.tprintf(`"ktop_%02d:task_%02d"`, i, i))
		}
		return fmt.tprintf(`{{"generation":1,"through":"2026-12-01T02:00:00Z","new_task_count":%d,"new_decision_count":0,"new_dead_end_count":0,"topic_ids":[%s],"topic_count":%d,"max_task_count":1,"matches":[%s]}`,
			n, strings.join(ids[:], ",", context.temp_allocator), n, strings.join(matches[:], ",", context.temp_allocator))
	}
	testing.expect_value(t, ingest(&svc, auth, bridge_test_event(contracts.Knowledge_Check_Event_Type, "chain_ten:1", "chain_ten", topics_data(contracts.Knowledge_Check_Max_Topics + 1))), "invalid_data")
	testing.expect_value(t, ingest(&svc, auth, bridge_test_event(contracts.Knowledge_Check_Event_Type, "chain_ten:1", "chain_ten", topics_data(contracts.Knowledge_Check_Max_Topics))), "accepted")
	ten, ten_found, _ := repo.knowledge_check_get(repo.ctx, "owner", "chain_ten")
	testing.expect(t, ten_found && ten.state == "needs_action" && len(ten.topics) == contracts.Knowledge_Check_Max_Topics)
	outbox, _ = bridge_test_counts(t, f, contracts.Knowledge_Check_Event_Type)
	testing.expect_value(t, outbox, i64(2))

	// A failure after the state write leaves the row, receipt and outbox untouched.
	failing := make([]content.Bridge_Event_Type, len(content.BRIDGE_EVENT_TYPES), context.temp_allocator)
	copy(failing, content.BRIDGE_EVENT_TYPES)
	for &bt in failing do bt.apply = kc_apply_then_fail
	testing.expect_value(t, ingest(&svc, auth, bridge_test_event(contracts.Knowledge_Check_Event_Type, "chain_fail:1", "chain_fail", kc_found_data), failing), "internal_error")
	testing.expect_value(t, state(repo, "chain_fail"), "unchecked")
	outbox, receipts = bridge_test_counts(t, f, contracts.Knowledge_Check_Event_Type)
	testing.expect_value(t, outbox, i64(2))
	testing.expect_value(t, receipts, 2)

	// The agent verb: generation-checked, idempotent, note sealed.
	key: [32]byte
	key[0] = 7
	vid: vault.Vault_Id
	vid[0] = 1
	kr, kr_ok := vault.keyring_from_single_key("owner", vid, 1, key[:])
	if !testing.expect(t, kr_ok) do return
	defer vault.keyring_wipe(&kr)
	note, _ := vault.seal_string("Added the migration rule to the topic", &kr, context.temp_allocator)
	chain := domain.Task_Chain{chain_id = "chain_kc", owner_user_id = "owner"}
	user := contracts.Auth_Context{kind = .Session, user_id = "owner"}
	shown, err := content.knowledge_check_close(&svc, user, chain, "", "", "")
	testing.expect(t, err.code == .None && shown.state == "needs_action" && len(shown.topics) == 2)
	_, err = content.knowledge_check_close(&svc, user, chain, "chain_kc:1", "acted", "plain words")
	testing.expect_value(t, err.code, domain.Error_Code.Validation_Failed)
	_, err = content.knowledge_check_close(&svc, user, chain, "chain_kc:2", "acted", note)
	testing.expect_value(t, err.code, domain.Error_Code.Conflict)
	_, err = content.knowledge_check_close(&svc, user, chain, "chain_other:1", "acted", note)
	testing.expect_value(t, err.code, domain.Error_Code.Validation_Failed)
	closed, close_err := content.knowledge_check_close(&svc, user, chain, "chain_kc:1", "acted", note)
	testing.expect(t, close_err.code == .None && closed.state == "handled" && closed.outcome == "acted" && closed.note == note)
	_, err = content.knowledge_check_close(&svc, user, chain, "chain_kc:1", "acted", note)
	testing.expect_value(t, err.code, domain.Error_Code.None)
	_, err = content.knowledge_check_close(&svc, user, chain, "chain_kc:1", "discarded", "")
	testing.expect_value(t, err.code, domain.Error_Code.Conflict)
}
