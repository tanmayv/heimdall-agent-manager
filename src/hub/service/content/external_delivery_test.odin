package content

import "core:testing"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"

// An external agent pulls its inbox: a message to it is saved and waits, and
// is never reported as accepted or as a bridge failure (docs/plans/external-agents.md X5).
@(test)
test_external_agent_message_is_saved_for_pull :: proc(t: ^testing.T) {
	inst := domain.Agent_Instance{agent_instance_id = "inst_x", runtime_status = domain.RUNTIME_STATUS_EXTERNAL}
	got := message_delivery_for(inst, true, true, {})
	testing.expect_value(t, got.state, Message_Delivery_State.Pending)
	testing.expect_value(t, got.reason, contracts.MESSAGE_DELIVERY_REASON_EXTERNAL_PULL)
	got = message_delivery_for(inst, true, false, domain.Domain_Error{code = .Bridge_Offline})
	testing.expect_value(t, got.reason, contracts.MESSAGE_DELIVERY_REASON_EXTERNAL_PULL)
	// A bridge row that is merely stopped keeps its old answer.
	inst.runtime_status, inst.bridge_id = "stopped", "brg"
	got = message_delivery_for(inst, true, false, {})
	testing.expect_value(t, got.reason, contracts.MESSAGE_DELIVERY_REASON_AGENT_NOT_RUNNING)
}

// A detached external session never pulls again, so its inbox does not read
// as waiting for a pull.
@(test)
test_detached_external_agent_message_reads_not_running :: proc(t: ^testing.T) {
	inst := domain.Agent_Instance{agent_instance_id = "inst_x", runtime_status = domain.RUNTIME_STATUS_EXTERNAL, stopped_at = "2026-12-19T00:00:00Z"}
	got := message_delivery_for(inst, true, true, {})
	testing.expect_value(t, got.state, Message_Delivery_State.Pending)
	testing.expect_value(t, got.reason, contracts.MESSAGE_DELIVERY_REASON_AGENT_NOT_RUNNING)
}
