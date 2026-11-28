package http

import "core:fmt"
import "core:strings"
import "core:testing"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import jsonx "odin_test:lib/jsonx"

@(test)
test_ninjy_chain_chat_link_is_owner_scoped_and_stable :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	c := xc_setup(t)
	defer xc_close(c)
	f := c.wire
	f.th.chain_chat_origin = "https://ui.example.test"
	f.ah.chain_chat_origin = f.th.chain_chat_origin
	path := fmt.tprintf("/api/v1/task-chains/%s", f.chain_id)
	params := fmt.tprintf(`{{"chain_id":"%s"}}`, f.chain_id)
	agent_route := "/api/v1/agent-actions/chain/show"
	expected := fmt.tprintf("https://ui.example.test/#/conversations/chain:%s", f.chain_id)

	// A Ninjy agent can read another chain owned by the same user and gets the
	// same address as the phone/web client. Neither address depends on a lease.
	read_link :: proc(response: Response) -> string {
		data, _ := jsonx.extract_raw_object(response.body, "data", true, context.temp_allocator)
		return jsonx.extract_string(data, "coordinator_conversation_url", "", true, context.temp_allocator)
	}
	res := agent_action_chain_show_handler(&f.ah, xc_agent(c, agent_route, params))
	xc_expect(t, res, 200)
	testing.expect_value(t, read_link(res), expected)
	res = task_chain_detail_handler(&f.th, wire_cookie_request(f, "GET", path, ""))
	xc_expect(t, res, 200)
	testing.expect_value(t, read_link(res), expected)

	chain, found, _ := iface.taskchain_get_chain(&f.tc_repo, f.chain_id)
	if !testing.expect(t, found) do return
	chain.coordinator_agent_instance_id = "inst_new_coordinator"
	_, saved, save_err := iface.taskchain_save_chain(&f.tc_repo, chain)
	if !testing.expect(t, saved, save_err.message) do return
	res = agent_action_chain_show_handler(&f.ah, xc_agent(c, agent_route, params))
	xc_expect(t, res, 200)
	testing.expect_value(t, read_link(res), expected)

	foreign_chain := chain
	foreign_chain.chain_id = domain.Task_Chain_ID("chain_foreign_chat")
	foreign_chain.owner_user_id = "another_owner"
	_, saved, save_err = iface.taskchain_save_chain(&f.tc_repo, foreign_chain)
	if !testing.expect(t, saved, save_err.message) do return
	res = agent_action_chain_show_handler(&f.ah, xc_agent(c, agent_route, `{"chain_id":"chain_foreign_chat"}`))
	xc_expect(t, res, 404)
	testing.expect_value(t, read_link(res), "")
	res = task_chain_detail_handler(&f.th, wire_cookie_request(f, "GET", "/api/v1/task-chains/chain_foreign_chat", ""))
	xc_expect(t, res, 404)
	testing.expect_value(t, read_link(res), "")

	// An unconfigured origin does not turn a forwarded Host or an internal
	// Bridge address into a mobile navigation link.
	f.ah.chain_chat_origin = ""
	req := xc_agent(c, agent_route, params)
	headers := make([dynamic]contracts.HTTP_Header, context.temp_allocator)
	for h in req.headers do append(&headers, h)
	append(&headers, contracts.HTTP_Header{name = "Host", value = "not-the-ui.example.test"})
	req.headers = headers[:]
	res = agent_action_chain_show_handler(&f.ah, req)
	xc_expect(t, res, 200)
	testing.expect(t, !strings.contains(res.body, "coordinator_conversation_url"))
}
