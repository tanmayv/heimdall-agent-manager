package actions

import "core:encoding/json"
import "core:strings"
import "core:testing"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import sqlite "odin_test:hub/repository/sqlite"
import content "odin_test:hub/service/content"

// Every emitting Bridge event type is also an automation trigger.
@(test)
test_bridge_event_types_have_trigger_descriptors :: proc(t: ^testing.T) {
	for bt in content.BRIDGE_EVENT_TYPES {
		testing.expect(t, strings.has_prefix(bt.type, strings.concatenate({bt.scope, "."}, context.temp_allocator)), bt.type)
		testing.expect(t, len(bt.entity_kinds) > 0, bt.type)
		if !bt.emit do continue
		d := event_descriptor_find(bt.type)
		if !testing.expect(t, d != nil, bt.type) do continue
		testing.expect_value(t, d.scope, bt.scope)
		testing.expect_value(t, d.class, "occurrence")
	}
}

@(test)
test_bridge_events_validate_dedup_cap_and_emit_atomically :: proc(t: ^testing.T) {
	action_test_case(t, bridge_events_scenario)
}

bridge_test_counts :: proc(t: ^testing.T, f: ^Action_Test, event_type: string) -> (outbox: i64, receipts: int) {
	uow, begun, _ := iface.unit_of_work_begin(&f.factory)
	if !testing.expect(t, begun) do return
	defer iface.unit_of_work_rollback(&uow)
	repo := &uow.repos.event_outbox
	outbox, _ = repo.backlog(repo.ctx)
	receipts, _ = repo.bridge_receipt_count_since(repo.ctx, "owner", event_type, "")
	return
}

bridge_test_stale :: proc(uow: ^iface.Unit_Of_Work, owner, bridge_id: string, event: contracts.Bridge_Event) -> (string, domain.Domain_Error) {
	return "stale", {}
}

bridge_test_fail :: proc(uow: ^iface.Unit_Of_Work, owner, bridge_id: string, event: contracts.Bridge_Event) -> (string, domain.Domain_Error) {
	return "", domain.domain_error(.Internal_Error, "apply failed")
}

bridge_test_event :: proc(type, key, chain: string, data: string = `{"outcome":"a"}`) -> contracts.Bridge_Event {
	value: json.Value
	_ = json.unmarshal_string(data, &value, allocator = context.temp_allocator)
	return {type = type, idempotency_key = key, entity = {kind = "chain", id = chain}, data = value}
}

bridge_events_scenario :: proc(t: ^testing.T, f: ^Action_Test) {
	tc_impl: sqlite.Taskchain_Repo_SQLite
	f.repos.taskchains = sqlite.new_taskchain_repository(&tc_impl, &f.db)
	for q in ([]string{
		`INSERT INTO task_chains(chain_id,owner_user_id,title,created_at,updated_at) VALUES('chain_be','owner','c','1','1'),('chain_foreign','other','c','1','1');`,
		`INSERT INTO tasks(task_id,chain_id,owner_user_id,title,created_at,updated_at) VALUES('task_be','chain_be','owner','t','1','1'),('task_foreign','chain_foreign','other','t','1','1');`,
	}) {
		if !testing.expect(t, sqlite.exec(&f.db, q), q) do return
	}
	types := []content.Bridge_Event_Type{
		{type = "chain.test_signal", scope = "chain", entity_kinds = {"chain"}, emit = true, daily_cap = 3, data_keys = {
			{key = "outcome", kind = .Enum, values = {"a", "b"}, required = true},
			{key = "count", kind = .Int},
			{key = "flag", kind = .Bool},
			{key = "note", kind = .Vault_Token},
			{key = "task_id", kind = .Id, owned = .Task},
		}},
		{type = "chain.test_stale", scope = "chain", entity_kinds = {"chain"}, apply = bridge_test_stale},
		{type = "chain.test_fail", scope = "chain", entity_kinds = {"chain"}, emit = true, apply = bridge_test_fail},
	}
	svc := content.Content_Service{uow_factory = &f.factory, clock = &f.clock, ids = &f.ids}
	auth := contracts.Auth_Context{kind = .Bridge_Token, user_id = "owner", bridge_id = "brg_be"}
	ingest :: proc(svc: ^content.Content_Service, auth: contracts.Auth_Context, types: []content.Bridge_Event_Type, event: contracts.Bridge_Event, rate_ok := true) -> contracts.Bridge_Event_Result {
		return content.bridge_event_ingest(svc, auth, event, rate_ok, types)
	}
	reason :: proc(r: contracts.Bridge_Event_Result) -> string {
		return r.reason if r.status == "rejected" else r.status
	}

	// Rejected before anything is stored.
	testing.expect_value(t, reason(ingest(&svc, auth, types, bridge_test_event("chain.nope", "k0", "chain_be"))), "unknown_type")
	for data in ([]string{
		`{"outcome":"c"}`,                      // not in the enum
		`{"count":1}`,                          // required key missing
		`{"outcome":"a","extra":"x"}`,          // undeclared key
		`{"outcome":"a","note":"plain text"}`,  // not a vault token
		`{"outcome":"a","task_id":"has space"}`,
		`{"outcome":"a","count":1.5}`,
		`{"outcome":"a","flag":"yes"}`,
		`["outcome"]`,
	}) {
		testing.expect_value(t, reason(ingest(&svc, auth, types, bridge_test_event("chain.test_signal", "k0", "chain_be", data))), "invalid_data")
	}
	testing.expect_value(t, reason(ingest(&svc, auth, types, bridge_test_event("chain.test_signal", "k0", "chain.be"))), "invalid_data")
	wrong_kind := bridge_test_event("chain.test_signal", "k0", "task_be")
	wrong_kind.entity.kind = "task"
	testing.expect_value(t, reason(ingest(&svc, auth, types, wrong_kind)), "invalid_data")
	testing.expect_value(t, reason(ingest(&svc, auth, types, bridge_test_event("chain.test_signal", "k0", "chain_foreign"))), "foreign_entity")
	testing.expect_value(t, reason(ingest(&svc, auth, types, bridge_test_event("chain.test_signal", "k0", "chain_missing"))), "foreign_entity")
	testing.expect_value(t, reason(ingest(&svc, auth, types, bridge_test_event("chain.test_signal", "k0", "chain_be", `{"outcome":"a","task_id":"task_foreign"}`))), "foreign_entity")
	testing.expect_value(t, reason(ingest(&svc, auth, types, bridge_test_event("chain.test_signal", "k0", "chain_be"), rate_ok = false)), "rate_limited")
	testing.expect_value(t, reason(ingest(&svc, {kind = .Session, user_id = "owner"}, types, bridge_test_event("chain.test_signal", "k0", "chain_be"))), "foreign_entity")
	outbox, receipts := bridge_test_counts(t, f, "chain.test_signal")
	testing.expect_value(t, outbox, i64(0))
	testing.expect_value(t, receipts, 0)

	// Accepted once; a replay is a duplicate and emits nothing.
	first := ingest(&svc, auth, types, bridge_test_event("chain.test_signal", "k1", "chain_be", `{"outcome":"a","count":2,"flag":true,"task_id":"task_be"}`))
	testing.expect_value(t, first.status, "accepted")
	testing.expect(t, first.event_id != "")
	testing.expect_value(t, ingest(&svc, auth, types, bridge_test_event("chain.test_signal", "k1", "chain_be")).status, "duplicate")
	outbox, receipts = bridge_test_counts(t, f, "chain.test_signal")
	testing.expect_value(t, outbox, i64(1))
	testing.expect_value(t, receipts, 1)
	uow, begun, _ := iface.unit_of_work_begin(&f.factory)
	if !testing.expect(t, begun) do return
	row, found, _ := uow.repos.event_outbox.next(uow.repos.event_outbox.ctx)
	iface.unit_of_work_rollback(&uow)
	if !testing.expect(t, found) do return
	testing.expect_value(t, row.subject, "ev.owner.chain.chain_be.test_signal")
	testing.expect(t, strings.contains(row.envelope_json, `"actor":"bridge:brg_be"`), row.envelope_json)
	testing.expect(t, strings.contains(row.envelope_json, `"task_id":"task_be"`), row.envelope_json)

	// Daily cap per owner and type: the 4th distinct event in a day is refused.
	testing.expect_value(t, ingest(&svc, auth, types, bridge_test_event("chain.test_signal", "k2", "chain_be")).status, "accepted")
	testing.expect_value(t, ingest(&svc, auth, types, bridge_test_event("chain.test_signal", "k3", "chain_be")).status, "accepted")
	testing.expect_value(t, reason(ingest(&svc, auth, types, bridge_test_event("chain.test_signal", "k4", "chain_be"))), "daily_cap")
	outbox, receipts = bridge_test_counts(t, f, "chain.test_signal")
	testing.expect_value(t, outbox, i64(3))
	testing.expect_value(t, receipts, 3)

	// An apply rejection or failure stores nothing, so a replay is judged again.
	for _ in 0 ..< 2 {
		testing.expect_value(t, reason(ingest(&svc, auth, types, bridge_test_event("chain.test_stale", "s1", "chain_be", ""))), "stale")
		testing.expect_value(t, reason(ingest(&svc, auth, types, bridge_test_event("chain.test_fail", "f1", "chain_be", ""))), "internal_error")
	}
	_, receipts = bridge_test_counts(t, f, "chain.test_stale")
	testing.expect_value(t, receipts, 0)
	outbox, receipts = bridge_test_counts(t, f, "chain.test_fail")
	testing.expect_value(t, receipts, 0)
	testing.expect_value(t, outbox, i64(3))
}
