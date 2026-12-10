package http

import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:testing"
import domain "odin_test:hub/domain"
import sqlite "odin_test:hub/repository/sqlite"
import events "odin_test:hub/service/events"

@(test)
test_chain_group_cursors_are_filter_and_group_scoped :: proc(t: ^testing.T) {
	context.allocator=context.temp_allocator
	c:=xc_setup(t)
	defer xc_close(c)
	f:=c.wire
	c.repos.chain_lists=sqlite.new_chain_lists_repository(&f.conn)
	f.th.chain_lists=&c.repos.chain_lists
	for i in 1..=3 {
		id := fmt.tprintf("chain_more_%d",i)
		if !testing.expect(t,sqlite.exec(&f.conn,fmt.tprintf(
			"INSERT INTO task_chains(chain_id,owner_user_id,title,status,created_at,updated_at) VALUES('%s','%s','More','active','','')",
			id,f.owner))) { return }
	}
	req:=wire_cookie_request(f,"GET","/api/v1/task-chains","")
	req.query="group_by=none&filter=open&per_group=2"
	first:=list_task_chains_handler(&f.th,req)
	xc_expect(t,first,200)
	testing.expect(t,strings.contains(first.body,`"group_key":"all"`))
	testing.expect(t,strings.contains(first.body,`"total":4`))
	Envelope :: struct { data: []domain.Work_Chain_Group }
	envelope: Envelope
	decode_err := json.unmarshal_string(first.body,&envelope,allocator=context.temp_allocator)
	if !testing.expect(t,decode_err==nil && len(envelope.data)==1,first.body) do return
	cursor,has_cursor := envelope.data[0].next_cursor.?
	if !testing.expect(t,has_cursor && cursor!="",first.body) do return
	req.query=fmt.tprintf("group_by=none&filter=open&per_group=2&group=all&cursor=%s",cursor)
	next:=list_task_chains_handler(&f.th,req)
	xc_expect(t,next,200)
	testing.expect(t,strings.contains(next.body,`"next_cursor":null`))
	testing.expect(t,!strings.contains(next.body,"chain_more_3"))
	req.query=fmt.tprintf("group_by=pending&filter=open&per_group=2&group=no_pending&cursor=%s",cursor)
	xc_expect(t,list_task_chains_handler(&f.th,req),400)
	req.query=fmt.tprintf("group_by=none&filter=active_agents&per_group=2&group=all&cursor=%s",cursor)
	xc_expect(t,list_task_chains_handler(&f.th,req),400)
}

// The pending group reads task_delivery: work that has not landed counts,
// landed work and no-change tasks do not.
@(test)
test_chain_pending_group_follows_task_delivery :: proc(t: ^testing.T) {
	context.allocator=context.temp_allocator
	c:=xc_setup(t)
	defer xc_close(c)
	f:=c.wire
	c.repos.chain_lists=sqlite.new_chain_lists_repository(&f.conn)
	f.th.chain_lists=&c.repos.chain_lists
	rows := [?][3]string{{"chain_wait","t_wait","not_pushed"},{"chain_done","t_done","landed"},{"chain_none","t_none","no_changes"}}
	for row in rows {
		ok := sqlite.exec(&f.conn,fmt.tprintf(
			"INSERT INTO task_chains(chain_id,owner_user_id,title,status,created_at,updated_at) VALUES('%s','%s','C','active','','');"+
			"INSERT INTO tasks(task_id,chain_id,owner_user_id,title,created_at,updated_at) VALUES('%s','%s','%s','T','','');"+
			"INSERT INTO task_delivery(task_id,owner_user_id,chain_id,repo_id,state,updated_at) VALUES('%s','%s','%s','repo_1','%s',1);",
			row[0],f.owner,row[1],row[0],f.owner,row[1],f.owner,row[0],row[2]))
		if !testing.expect(t,ok,row[0]) do return
	}
	req:=wire_cookie_request(f,"GET","/api/v1/task-chains","")
	req.query="group_by=pending&per_group=10"
	resp:=list_task_chains_handler(&f.th,req)
	xc_expect(t,resp,200)
	Envelope :: struct { data: []domain.Work_Chain_Group }
	envelope: Envelope
	if !testing.expect(t,json.unmarshal_string(resp.body,&envelope,allocator=context.temp_allocator)==nil,resp.body) do return
	pending: []domain.Work_Chain_Item
	for group in envelope.data do if group.group_key=="pending" do pending=group.items
	if !testing.expectf(t,len(pending)==1,"one pending chain: %s",resp.body) do return
	testing.expect_value(t,pending[0].chain_id,"chain_wait")
	req.query="group_by=none&filter=pending&per_group=10"
	filtered:=list_task_chains_handler(&f.th,req)
	xc_expect(t,filtered,200)
	testing.expect(t,strings.contains(filtered.body,"chain_wait") && !strings.contains(filtered.body,"chain_done") && !strings.contains(filtered.body,"chain_none"),filtered.body)
}

@(test)
test_owner_actions_reject_agent_bridge_other_owner_and_mcp :: proc(t: ^testing.T) {
	context.allocator=context.temp_allocator
	c := xc_setup(t)
	defer xc_close(c)
	f := c.wire
	path := "/api/v1/tasks/task_owner_only/owner-action"
	for action in ([]string{"send_for_review","complete"}) {
		data := fmt.tprintf(`{{"action":"%s","request_id":"owner-only"}`,action)
		req := xc_native(c,"POST",path,data)
		xc_expect(t,work_delivery_owner_action_handler(&f.th,req),403)
		req.headers=f.agent_headers[:1]
		xc_expect(t,work_delivery_owner_action_handler(&f.th,req),403)
	}

	_ = xc_task(t,c,"task_owner_only")
	c.repos.chain_lists=sqlite.new_chain_lists_repository(&f.conn)
	f.th.chain_lists=&c.repos.chain_lists
	c.engine.chain_lists=&c.repos.chain_lists
	req := wire_cookie_request(f,"POST",path,`{"action":"complete","request_id":"owner-only"}`)
	req.headers=http_test_login(t,&f.auth_svc,"other_owner")
	xc_expect(t,work_delivery_owner_action_handler(&f.th,req),404)

	// The old engine's git actions are gone.
	for action in ([]string{"commit","push","merge"}) {
		git := wire_cookie_request(f,"POST",path,fmt.tprintf(`{{"action":"%s","request_id":"git-%s"}`,action,action))
		xc_expect(t,work_delivery_owner_action_handler(&f.th,git),400)
	}

	mcp := mcp_control_fixture(t)
	defer mcp_control_close(mcp)
	for action in ([]string{"send_for_review","complete","commit","push","merge"}) {
		body := strings.concatenate({`{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"tasks.`,action,`","arguments":{}}}`},context.temp_allocator)
		response := mcp_control_request(&mcp.h,mcp.token,body)
		testing.expectf(t,strings.contains(response.body,"unknown_tool"),"%s: %s",action,response.body)
	}
}

@(test)
test_chain_indicators_and_sidebar_agents_routes :: proc(t: ^testing.T) {
	context.allocator=context.temp_allocator
	c:=xc_setup(t)
	defer xc_close(c)
	f:=c.wire
	c.repos.chain_lists=sqlite.new_chain_lists_repository(&f.conn)
	f.th.chain_lists=&c.repos.chain_lists
	if !testing.expect(t,sqlite.exec(&f.conn,fmt.tprintf(
		"INSERT INTO task_chains(chain_id,owner_user_id,title,status,created_at,updated_at) VALUES('chain_ind','%s','Ind','active','','');"+
		"INSERT INTO tasks(task_id,chain_id,owner_user_id,title,publish_state,state,kind,created_at,updated_at) VALUES('t_ind','chain_ind','%s','T','published','ready','task','','');",
		f.owner,f.owner))) { return }
	req:=wire_cookie_request(f,"GET","/api/v1/chain-indicators","")
	req.query="ids=chain_ind,chain_missing"
	resp:=chain_indicators_handler(&f.th,req)
	xc_expect(t,resp,200)
	testing.expect(t,strings.contains(resp.body,`"chain_id":"chain_ind"`) && strings.contains(resp.body,`"ready":1`) && !strings.contains(resp.body,"chain_missing"),resp.body)
	req.query=""
	xc_expect(t,chain_indicators_handler(&f.th,req),400)
	req.query="ids=bad\x01id"
	xc_expect(t,chain_indicators_handler(&f.th,req),400)
	many:=strings.builder_make(context.temp_allocator)
	strings.write_string(&many,"ids=")
	for i in 0..=domain.CHAIN_INDICATORS_MAX do fmt.sbprintf(&many,"c%d,",i)
	req.query=strings.to_string(many)
	xc_expect(t,chain_indicators_handler(&f.th,req),400)

	// Another user sees nothing of this chain.
	other:=wire_cookie_request(f,"GET","/api/v1/chain-indicators","")
	other.headers=http_test_login(t,&f.auth_svc,"other_owner")
	other.query="ids=chain_ind"
	resp=chain_indicators_handler(&f.th,other)
	xc_expect(t,resp,200)
	testing.expect(t,!strings.contains(resp.body,"chain_ind"),resp.body)

	agents:=wire_cookie_request(f,"GET","/api/v1/task-chains/chain_ind/sidebar-agents","")
	xc_expect(t,chain_sidebar_agents_handler(&f.th,agents),200)
	agents.headers=other.headers
	xc_expect(t,chain_sidebar_agents_handler(&f.th,agents),404)

	// The grouped list carries each row's indicators.
	list:=wire_cookie_request(f,"GET","/api/v1/task-chains","")
	list.query="group_by=none&per_group=10"
	resp=list_task_chains_handler(&f.th,list)
	xc_expect(t,resp,200)
	testing.expect(t,strings.contains(resp.body,`"indicators":{"chain_id":"chain_ind"`),resp.body)
}

// "+ New" starts a conversation with no chain; the hub makes one for it and
// must announce it, or the sidebar shows it only after a reload.
@(test)
test_implicit_chain_is_announced_once :: proc(t: ^testing.T) {
	bus: events.User_Event_Bus
	defer events.user_ws_bus_destroy(&bus)
	inst := domain.Agent_Instance{agent_instance_id = "inst_new", owner_user_id = "alice", chain_id = "chain_new"}
	before := bus.event_seq
	publish_implicit_chain_created(&bus, "", inst)
	testing.expect_value(t, bus.event_seq, before + 1)
	publish_implicit_chain_created(&bus, "chain_new", inst)
	testing.expect_value(t, bus.event_seq, before + 1)
	inst.chain_id = ""
	publish_implicit_chain_created(&bus, "", inst)
	testing.expect_value(t, bus.event_seq, before + 1)
}
