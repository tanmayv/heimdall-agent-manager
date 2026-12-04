package main

import "core:encoding/json"
import "core:strings"
import "core:testing"

@(test)
test_ctl_agent_memory_budget_update_reset_encodes_zero :: proc(t: ^testing.T) {
	update, ok, err := ctl_agents_update_body({"--memory-budget-bytes", "0"})
	testing.expect(t, ok, err)
	wire, json_err := json.marshal(update, allocator=context.temp_allocator)
	testing.expect(t, json_err == nil)
	compact, _ := strings.replace_all(string(wire), " ", "", context.temp_allocator)
	testing.expect(t, strings.contains(compact, `"memory_budget_bytes":0`))
	_, ok, _ = ctl_agents_update_body({"--memory-budget-bytes", "20"})
	testing.expect(t, !ok)
}
