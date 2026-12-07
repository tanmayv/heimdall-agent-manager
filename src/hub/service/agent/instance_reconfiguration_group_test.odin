package agent

import "core:fmt"
import "core:testing"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import providergroup "odin_test:hub/service/providergroup"

// REQ-PG-5 through reconfiguration: a destination can name a Provider Group
// (its entry is selected on the destination bridge), the move commit trigger
// (provider_groups_004) copies the group onto the instance, an older client
// that omits the group keeps it while provider/model stay the same, and a
// different concrete choice moves the instance off its group.

@(private = "file")
group_reconfig_seq := 0

@(private = "file")
group_reconfig_ids :: proc(_: rawptr, prefix: string) -> string {
	group_reconfig_seq += 1
	return fmt.tprintf("%sg%d", prefix, group_reconfig_seq)
}

@(private = "file")
group_reconfig_commit :: proc(t: ^testing.T, h: ^Start_Test, op: domain.Instance_Reconfiguration) -> domain.Agent_Instance {
	testing.expect_value(t, op.phase, domain.Instance_Reconfiguration_Phase.Stopping)
	stopped, ok, err := reconfiguration_advance(&h.service, op, .Source_Stopped, true, false)
	if !testing.expect(t, ok, err.message) do return {}
	reconfiguration_launch_destination(&h.service, stopped)
	stored, found, read_err := iface.instance_reconfiguration_get(&h.ar, "owner", "inst", op.idempotency_key)
	testing.expect(t, found, read_err.message)
	testing.expectf(t, stored.destination_committed, "destination committed (phase %v, %s)", stored.phase, stored.failure_message)
	_, ready, ready_err := reconfiguration_advance(&h.service, stored, .Ready, true, true)
	testing.expect(t, ready, ready_err.message)
	start_test_sql(t, h, "UPDATE agent_instances SET runtime_status='running', startup_status='ready';")
	return start_test_row(t, h)
}

group_reconfiguration_scenario :: proc(t: ^testing.T, h: ^Start_Test, f: ^Failover_Test) {
	start_test_sql(t, h, `UPDATE bridges SET capabilities_json='{"features":["instance_reconfiguration_v1"]}'; UPDATE agent_instances SET runtime_status='running', startup_status='ready';`)
	h.ids.generate = group_reconfig_ids
	g, gerr := providergroup.create(&f.groups, "owner", providergroup.Group_Input{name = "Reconfigure", strategy = .Ordered, entries = []contracts.Provider_Group_Entry{
		{position = 0, provider = "pi", model = f.pi, transport = "pty"},
		{position = 1, provider = "codex", model = f.codex[0], transport = "pty"},
	}})
	if !testing.expect(t, gerr.code == .None, gerr.message) do return
	defer domain.provider_group_destroy(g)
	row := start_test_row(t, h)
	testing.expect_value(t, row.provider_group_id, "")

	// Onto the group: provider/model are not required; the ordered group's
	// first launchable entry (pi) is the destination.
	onto := Reconfigure_Operation_Input{bridge_id = "brg", idempotency_key = "onto", expected_revision = row.configuration_revision, provider_group_id = g.provider_group_id, has_provider_group = true}
	op, accepted, err := begin_instance_reconfiguration(&h.service, start_test_auth(), "inst", onto)
	if !testing.expect(t, accepted, err.message) do return
	testing.expect_value(t, op.destination.provider_group_id, g.provider_group_id)
	testing.expect_value(t, op.destination.provider, "pi")
	testing.expect_value(t, op.destination.model, f.pi)
	testing.expect_value(t, op.destination.runtime_transport, "pty")
	testing.expect_value(t, op.source.provider_group_id, "")
	// Replaying the key returns the same operation; another group or strategy conflicts.
	replay, replayed, replay_err := begin_instance_reconfiguration(&h.service, start_test_auth(), "inst", onto)
	testing.expect(t, replayed, replay_err.message)
	testing.expect_value(t, replay.operation_id, op.operation_id)
	other := onto; other.provider_group_strategy = "lru"
	_, conflicted, conflict_err := begin_instance_reconfiguration(&h.service, start_test_auth(), "inst", other)
	testing.expect(t, !conflicted && conflict_err.code == .Conflict, "another strategy under the same key conflicts")
	row = group_reconfig_commit(t, h, op)
	testing.expect_value(t, row.provider_group_id, g.provider_group_id)
	testing.expect_value(t, row.provider, "pi")

	// An older client sends the same concrete runtime without the group: kept.
	kept := Reconfigure_Operation_Input{bridge_id = "brg", provider = row.provider, provider_profile = row.provider_profile, model = row.model, idempotency_key = "kept", expected_revision = row.configuration_revision}
	op, accepted, err = begin_instance_reconfiguration(&h.service, start_test_auth(), "inst", kept)
	if !testing.expect(t, accepted, err.message) do return
	testing.expect_value(t, op.destination.provider_group_id, g.provider_group_id)
	row = group_reconfig_commit(t, h, op)
	testing.expect_value(t, row.provider_group_id, g.provider_group_id)

	// A different concrete choice moves the instance off its group.
	off := Reconfigure_Operation_Input{bridge_id = "brg", provider = "codex", provider_profile = "codex", model = f.codex[1], idempotency_key = "off", expected_revision = row.configuration_revision}
	op, accepted, err = begin_instance_reconfiguration(&h.service, start_test_auth(), "inst", off)
	if !testing.expect(t, accepted, err.message) do return
	testing.expect_value(t, op.destination.provider_group_id, "")
	row = group_reconfig_commit(t, h, op)
	testing.expect_value(t, row.provider_group_id, "")
	testing.expect_value(t, row.provider, "codex")
	testing.expect_value(t, row.model, f.codex[1])

	// Refusals write nothing: an unknown strategy, another owner's/unknown group.
	bad := Reconfigure_Operation_Input{bridge_id = "brg", idempotency_key = "bad", expected_revision = row.configuration_revision, provider_group_id = g.provider_group_id, provider_group_strategy = "random", has_provider_group = true}
	_, accepted, err = begin_instance_reconfiguration(&h.service, start_test_auth(), "inst", bad)
	testing.expect(t, !accepted && err.cause == "provider_group_invalid_strategy", err.message)
	bad.provider_group_strategy = ""; bad.provider_group_id = "pg_missing"
	_, accepted, err = begin_instance_reconfiguration(&h.service, start_test_auth(), "inst", bad)
	testing.expect(t, !accepted && err.code == .Not_Found, err.message)
	_, found, _ := iface.instance_reconfiguration_get(&h.ar, "owner", "inst", "bad")
	testing.expect(t, !found, "no operation persisted")
}

@(test)
test_reconfiguration_moves_instances_onto_and_off_provider_groups :: proc(t: ^testing.T) {failover_test_run(t, group_reconfiguration_scenario)}
