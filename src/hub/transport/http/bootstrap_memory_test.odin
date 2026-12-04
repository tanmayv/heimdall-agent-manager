package http

import "core:testing"

@(test)
test_memory_budget_patch_distinguishes_reset_from_omission :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	cases := []struct { body: string, bytes: int, present: bool }{
		{`{"name":"Unchanged budget","instructions":"memory_budget_bytes"}`, 0, false},
		{`{"memory_budget_bytes":0}`, 0, true},
		{`{"memory_budget_bytes":12000}`, 12000, true},
		{`{"memory_budget_bytes":"12000"}`, -1, true},
		{`{"memory_budget_bytes":null}`, -1, true},
	}
	for c in cases {
		agent := agent_input_from_body(c.body)
		template := template_input(c.body)
		testing.expect_value(t, agent.has_memory_budget_bytes, c.present)
		testing.expect_value(t, agent.memory_budget_bytes, c.bytes)
		testing.expect_value(t, template.has_memory_budget_bytes, c.present)
		testing.expect_value(t, template.memory_budget_bytes, c.bytes)
	}
}
