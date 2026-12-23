package contracts

import "core:encoding/json"
import "core:strings"
import "core:testing"

// The by_task member omits reconciliation unless set; work and review are
// separate members at every level; task_chain_id is omitted when empty.
@(test)
test_task_token_usage_wire_members :: proc(t: ^testing.T) {
	by_task := Chain_Task_Token_Usage_Wire{
		tasks = []Chain_Task_Token_Row_Wire{{task_id = "task_1", title = "T", state = "done", attempts = 2,
			work = {total_tokens = 10, consumed = {input = 10}}, review = {total_tokens = 3}}},
	}
	raw, err := json.marshal(by_task, allocator = context.temp_allocator)
	testing.expect(t, err == nil)
	text := string(raw)
	testing.expect(t, !strings.contains(text, "reconciliation"), text)
	testing.expect(t, !strings.contains(text, "task_chain_id"), text)
	for key in ([]string{`"tasks"`, `"work"`, `"review"`, `"no_task"`, `"cache_share"`, `"attempts":2`, `"total_tokens":10`}) {
		testing.expectf(t, strings.contains(text, key), "missing %s in %s", key, text)
	}
	for key in ([]string{`"runs"`, `"consumption_runs"`, `"legacy_runs"`, `"context_tokens"`, `"waiting"`}) {
		testing.expectf(t, !strings.contains(text, key), "unexpected %s in %s", key, text)
	}

	by_task.reconciliation = Chain_Task_Token_Reconciliation_Wire{chain_total = 30, attributed_total = 130, reset_excess = 100}
	raw, err = json.marshal(by_task, allocator = context.temp_allocator)
	testing.expect(t, err == nil)
	testing.expect(t, strings.contains(string(raw), `"reconciliation":{"chain_total":30,"attributed_total":130,"reset_excess":100,"unexplained":0}`), string(raw))
}

// A task usage payload as the hub writes it decodes into the contract.
@(test)
test_task_token_usage_wire_decodes :: proc(t: ^testing.T) {
	body := `{"task_id":"task_1","chain_id":"chain_a",
		"total":{"total_tokens":15,"tool_calls":2,"consumed":{"input":5,"cache_read":10,"cache_write":0,"output":0,"reasoning":0},"cost_usd":0.001500,"cost_source":"estimate","priced_all":true,"partial":false,"cache_share":0.6667},
		"work":{"total_tokens":10},"review":{"total_tokens":5},
		"reviewers":[{"agent_id":"agt_r","agent_name":"Reviewer","figures":{"total_tokens":5},"rounds":[{"attempt_no":1,"figures":{"total_tokens":5}}]}],
		"attempts":[{"attempt_no":1,"work":{"figures":{"total_tokens":10},"holders":[{"agent_instance_id":"inst_w","display_name":"W #1","figures":{"total_tokens":10},"first_at":"a","last_at":"b","live":true}]},
			"review":{"figures":{"total_tokens":5},"reviewers":[{"agent_id":"agt_r","agent_name":"Reviewer","figures":{"total_tokens":5},"holders":[]}]}}]}`
	u: Task_Token_Usage_Wire
	err := json.unmarshal_string(body, &u, json.Specification.JSON, context.temp_allocator)
	testing.expect(t, err == nil)
	testing.expect_value(t, u.total.consumed.cache_read, 10)
	testing.expect_value(t, u.total.cost_usd, 0.0015)
	testing.expect_value(t, u.work.total_tokens, 10)
	testing.expect_value(t, u.review.total_tokens, 5)
	testing.expect_value(t, len(u.reviewers), 1)
	testing.expect_value(t, u.reviewers[0].rounds[0].attempt_no, 1)
	testing.expect_value(t, len(u.attempts), 1)
	testing.expect(t, u.attempts[0].work.holders[0].live)
	testing.expect_value(t, u.attempts[0].review.reviewers[0].agent_name, "Reviewer")
}
