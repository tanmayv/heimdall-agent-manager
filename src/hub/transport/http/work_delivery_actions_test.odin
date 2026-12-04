package http

import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:testing"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import sqlite "odin_test:hub/repository/sqlite"
import project_service "odin_test:hub/service/project"
import work_delivery "odin_test:hub/service/work_delivery"

@(thread_local)
ticket_test_calls: int

ticket_test_git_relay :: proc(_: ^project_service.Bridge_Runtime_Registry, bridge: string, cmd: contracts.Work_Delivery_Git_Command) -> (contracts.Work_Delivery_Git_Result, domain.Domain_Error) {
	ticket_test_calls+=1
	if cmd.root!="/ticket-repo" || cmd.branch!="topic" || bridge=="" || cmd.destination!="origin/main" {
		return {},domain.domain_error(.Internal_Error,"incorrect action placement")
	}
	result := contracts.Work_Delivery_Git_Result{type="work_delivery_git_result",command_id=cmd.command_id,ok=true,target="origin/topic"}
	return result,{}
}

@(test)
test_wd_CX_H15_ticket_action_fixed_sql_and_one_bridge_round_trip :: proc(t: ^testing.T) {
	context.allocator=context.temp_allocator
	c := xc_setup(t)
	defer xc_close(c)
	f := c.wire
	c.repos.work_delivery=sqlite.new_work_delivery_repository(&f.conn)
	svc := work_delivery.Service{uow_factory=&c.uow,reads=&c.repos.work_delivery}
	f.th.work_delivery=&svc
	f.th.ticket_git_relay=ticket_test_git_relay
	_, ok, err := iface.taskchain_save_directory(&f.tc_repo,domain.Task_Chain_Directory{
		directory_id="dir_actions",chain_id=f.chain_id,owner_user_id=f.owner,bridge_id=f.bridge_pin,
		path="/ticket-repo",destination_ref="origin/main",
	})
	if !testing.expect(t,ok,err.message) do return
	_ = xc_task(t,c,"task_ticket_actions")
	report := domain.Work_Report{version=1,kind="delta",directory_id="dir_actions",destination_ref="origin/main",
		repo={provider="git",remote_url_norm="https://fixture.invalid/repo"},
		rows={{task_id="task_ticket_actions",branch="topic",head_sha="aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",bucket="unpushed"}}}
	err=work_delivery.apply_report(&svc,{kind=.Bridge_Token,user_id=string(f.owner),bridge_id=f.bridge_pin},report)
	if !testing.expect(t,err.code==.None,err.message) do return
	path := "/api/v1/tasks/task_ticket_actions/owner-action"
	req := wire_cookie_request(f,"POST",path,`{"action":"push","preview":true}`)
	ticket_test_calls=0
	preview := work_delivery_owner_action_handler(&f.th,req)
	xc_expect(t,preview,200)
	wire: struct {data: work_delivery.Action_Result}
	testing.expect(t,json.unmarshal(transmute([]byte)preview.body,&wire,allocator=context.temp_allocator)==nil)
	testing.expect(t,wire.data.ok && wire.data.target=="origin/topic" && wire.data.branch=="topic" && wire.data.bridge!="")
	testing.expect_value(t,ticket_test_calls,1)
	baseline: int
	for scale in ([]int{10,1000}) {
		sql := fmt.tprintf(`WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM n WHERE i<%d)
		INSERT OR IGNORE INTO tasks(task_id,chain_id,owner_user_id,title,state,created_at,updated_at)
		SELECT printf('task_action_scale_%%04d',i),'%s','%s','Other ticket','backlog','','' FROM n;`,scale,f.chain_id,f.owner)
		if !testing.expect(t,sqlite.exec(&f.conn,sql),"seed unrelated tickets") do return
		input := work_delivery.Action_Input{request_id=fmt.tprintf("action-%d",scale),action="push",
			branch=wire.data.branch,target=wire.data.target,bridge=wire.data.bridge}
		body, _ := json.marshal(input,allocator=context.temp_allocator)
		req.body=string(body)
		count: Webhook_Query_Count
		ticket_test_calls=0
		event_webhook_trace_v2(f.conn.db,1,event_webhook_query_trace,&count)
		result := work_delivery_owner_action_handler(&f.th,req)
		event_webhook_trace_v2(f.conn.db,0,nil,nil)
		xc_expect(t,result,200)
		testing.expect_value(t,ticket_test_calls,1)
		testing.expectf(t,count.total>0 && count.total<=10,"expected a bounded statement count, got %d",count.total)
		fmt.printfln("CX-H15 scale %d: %d SQL statements, %d bridge round trip",scale,count.total,ticket_test_calls)
		if scale==10 { baseline=count.total } else { testing.expect_value(t,count.total,baseline) }
		replay := work_delivery_owner_action_handler(&f.th,req)
		xc_expect(t,replay,200)
		testing.expect_value(t,replay.body,result.body)
		testing.expect_value(t,ticket_test_calls,1)
		audit, seen, audit_err := c.repos.work_delivery.action_find(c.repos.work_delivery.ctx,
			{task="task_ticket_actions",owner=string(f.owner),request_id=input.request_id})
		testing.expect(t,audit_err.code==.None && seen && audit.result!=nil && audit.target=="origin/topic" && audit.action=="push")
		events, _ := iface.taskchain_list_events_by_task(&f.tc_repo,"task_ticket_actions",f.owner)
		matches := 0
		for ev in events {
			if ev.kind=="owner_git_action" && strings.contains(ev.payload_json,input.request_id) {
				testing.expect(t,ev.actor_kind=="user" && ev.actor_id==string(f.owner),ev.payload_json)
				matches+=1
			}
		}
		testing.expect_value(t,matches,1)
		input.target="origin/different"
		bad_body, _ := json.marshal(input,allocator=context.temp_allocator)
		req.body=string(bad_body)
		xc_expect(t,work_delivery_owner_action_handler(&f.th,req),409)
		testing.expect_value(t,ticket_test_calls,1)
	}
}

@(test)
test_wd_ticket_actions_reject_agent_bridge_other_owner_and_mcp :: proc(t: ^testing.T) {
	context.allocator=context.temp_allocator
	c := xc_setup(t)
	defer xc_close(c)
	f := c.wire
	path := "/api/v1/tasks/task_owner_only/owner-action"
	for action in ([]string{"send_for_review","complete","commit","push","merge"}) {
		data := fmt.tprintf(`{{"action":"%s","request_id":"owner-only"}`,action)
		req := xc_native(c,"POST",path,data)
		xc_expect(t,work_delivery_owner_action_handler(&f.th,req),403)
		req.headers=f.agent_headers[:1]
		xc_expect(t,work_delivery_owner_action_handler(&f.th,req),403)
	}

	_ = xc_task(t,c,"task_owner_only")
	c.repos.work_delivery=sqlite.new_work_delivery_repository(&f.conn)
	svc := work_delivery.Service{uow_factory=&c.uow,reads=&c.repos.work_delivery}
	f.th.work_delivery=&svc
	c.engine.work_delivery=&c.repos.work_delivery
	req := wire_cookie_request(f,"POST",path,`{"action":"complete","request_id":"owner-only"}`)
	req.headers=http_test_login(t,&f.auth_svc,"other_owner")
	xc_expect(t,work_delivery_owner_action_handler(&f.th,req),404)

	mcp := mcp_control_fixture(t)
	defer mcp_control_close(mcp)
	for action in ([]string{"send_for_review","complete","commit","push","merge"}) {
		body := strings.concatenate({`{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"tasks.`,action,`","arguments":{}}}`},context.temp_allocator)
		response := mcp_control_request(&mcp.h,mcp.token,body)
		testing.expectf(t,strings.contains(response.body,"unknown_tool"),"%s: %s",action,response.body)
	}
}
