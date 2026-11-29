package http

import "core:testing"
import contracts "odin_test:contracts"

@(test)
test_attention_assignment_wire_does_not_accept_mutation_or_trailing_fields :: proc(t: ^testing.T) {
	input: contracts.Attention_Assign_Input
	testing.expect(t, attention_assign_body(`{"request_id":"req-1","agent_id":"agt_get","new_instance":{"bridge_id":"br1","model":"model1"}}`, &input), "typed instance placement is accepted")
	testing.expect_value(t, input.agent_id, "agt_get")
	if !testing.expect(t, input.new_instance != nil, "placement was decoded") do return
	testing.expect_value(t, input.new_instance.bridge_id, "br1")
	for raw in ([]string{
		`{"request_id":"req-1","agent_id":"agt_get","requires_user_approval":false}`,
		`{"request_id":"req-1","agent_id":"agt_get","new_instance":{"bridge_id":"br1","role":"coordinator"}}`,
		`{"request_id":"req-1","agent_id":"agt_get","new_instance":null}`,
		`{"request_id":"req-1","agent_id":"agt_get"}{}`,
		"{\"request_id\":\"req-1\",\"agent_id\":\"agt_get\"}\x00{}",
	}) {
		invalid: contracts.Attention_Assign_Input
		testing.expect(t, !attention_assign_body(raw, &invalid), raw)
	}
	back: contracts.Attention_Take_Back_Input
	testing.expect(t, attention_take_back_body(`{"request_id":"req-1"}`, &back), "valid Take back")
	testing.expect(t, !attention_take_back_body(`{"request_id":"req-1","agent_id":"agt_get"}`, &back), "Take back cannot retarget a request")
	testing.expect_value(t, string(attention_assignment_path_card("/api/v1/attention/blk%3Aterm_inst_1/assign")), "blk:term_inst_1")
}
