#+private file
package http

import "core:fmt"
import "core:strings"
import "core:testing"
import sqlite "odin_test:hub/repository/sqlite"

// REQ-TOPQ-7: chain show reports the knowledge-check state once the chain has
// completed, and flags a needs_action row older than seven days.
@(test)
test_chain_show_reports_knowledge_check_state_and_staleness :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	c := xc_setup(t)
	defer xc_close(c)
	f := c.wire
	route := "/api/v1/agent-actions/chain/show"
	params := fmt.tprintf(`{{"chain_id":"%s"}}`, f.chain_id)
	res := agent_action_chain_show_handler(&f.ah, xc_agent(c, route, params))
	xc_expect(t, res, 200)
	testing.expect(t, !strings.contains(res.body, "knowledge_check"), "absent before the chain completes")

	for q in ([]string{
		fmt.tprintf(`UPDATE task_chains SET status='completed',completion_summary='done',completed_at='2' WHERE chain_id='%s';`, f.chain_id),
		fmt.tprintf(`UPDATE chain_knowledge_checks SET state='needs_action',checked_at='2026-01-01T00:00:00Z' WHERE chain_id='%s';`, f.chain_id),
	}) {
		if !testing.expect(t, sqlite.exec(&f.conn, q), q) do return
	}
	res = agent_action_chain_show_handler(&f.ah, xc_agent(c, route, params))
	xc_expect(t, res, 200)
	testing.expect(t, strings.contains(res.body, `"knowledge_check":{"state":"needs_action"`), res.body)
	testing.expect(t, strings.contains(res.body, `"checked_at":"2026-01-01T00:00:00Z"`), res.body)
	testing.expect(t, strings.contains(res.body, `"stale":true`), res.body)
}
