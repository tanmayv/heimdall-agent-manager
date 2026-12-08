package taskv2

// F11 drift check: the Protocol Rules a task pack carries must equal the
// compiled card the bridge renders at the end of TASK.md.

import "core:encoding/json"
import "core:testing"
import contracts "odin_test:contracts"

@(test)
test_pack_protocol_rules_match_compiled_copy :: proc(t: ^testing.T) {
	rules: []string
	err := json.unmarshal_string(protocol_rules_json(), &rules, allocator = context.temp_allocator)
	testing.expect(t, err == nil)
	testing.expect_value(t, len(rules), len(contracts.TASKV2_PROTOCOL_RULES))
	for r, i in rules do testing.expect_value(t, r, contracts.TASKV2_PROTOCOL_RULES[i])
}
