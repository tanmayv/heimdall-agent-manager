#+private file
package http

import "core:fmt"
import "core:strings"
import "core:testing"
import sqlite "odin_test:hub/repository/sqlite"
import content_service "odin_test:hub/service/content"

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
	testing.expect(t, strings.contains(res.body, `"knowledge_check":{"check_id":"`), res.body)
	testing.expect(t, strings.contains(res.body, `"state":"needs_action"`), res.body)
	testing.expect(t, strings.contains(res.body, `"checked_at":"2026-01-01T00:00:00Z"`), res.body)
	testing.expect(t, strings.contains(res.body, `"stale":true`), res.body)
}

// REQ-TOPQ-5: task-chain knowledge-check shows the topics and task ids, then
// closes the check for the generation it names; repeating is harmless.
@(test)
test_agent_knowledge_check_shows_and_closes :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	c := xc_setup(t)
	defer xc_close(c)
	f := c.wire
	route := "/api/v1/agent-actions/chain/knowledge-check"
	svc := content_service.Content_Service{taskchains = &f.tc_repo, clock = &f.clock, ids = &f.ids}
	f.ah.content = &svc
	call :: proc(c: ^Cross_Chain_HTTP_Fixture, route, params: string) -> Response {
		return agent_action_chain_knowledge_check_handler(&c.wire.ah, xc_agent(c, route, params))
	}
	show := fmt.tprintf(`{{"chain_id":"%s"}}`, f.chain_id)
	xc_expect(t, call(c, route, show), 404)
	for q in ([]string{
		fmt.tprintf(`UPDATE task_chains SET status='completed',completion_summary='done',completed_at='2' WHERE chain_id='%s';`, f.chain_id),
		fmt.tprintf(`UPDATE chain_knowledge_checks SET state='needs_action',checked_at='2026-12-01T00:00:00Z',matches='["ktop_a:task_1","ktop_a:task_2"]' WHERE chain_id='%s';`, f.chain_id),
	}) {
		if !testing.expect(t, sqlite.exec(&f.conn, q), q) do return
	}
	res := call(c, route, show)
	xc_expect(t, res, 200)
	testing.expect(t, strings.contains(res.body, `"topics":[{"topic_id":"ktop_a","task_ids":["task_1","task_2"]}]`), res.body)
	check_id := fmt.tprintf("%s:1", f.chain_id)
	testing.expect(t, strings.contains(res.body, fmt.tprintf(`"check_id":"%s"`, check_id)), res.body)
	xc_expect(t, call(c, route, fmt.tprintf(`{{"chain_id":"%s","check_id":"%s:2","outcome":"acted"}}`, f.chain_id, f.chain_id)), 409)
	close := fmt.tprintf(`{{"chain_id":"%s","check_id":"%s","outcome":"discarded"}}`, f.chain_id, check_id)
	res = call(c, route, close)
	xc_expect(t, res, 200)
	testing.expect(t, strings.contains(res.body, `"state":"handled"`) && strings.contains(res.body, `"outcome":"discarded"`), res.body)
	xc_expect(t, call(c, route, close), 200)
}
