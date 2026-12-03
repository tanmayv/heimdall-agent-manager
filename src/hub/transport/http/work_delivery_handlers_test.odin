#+private file
package http

import "base:runtime"
import "core:c"
import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:testing"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import sqlite "odin_test:hub/repository/sqlite"
import taskv2 "odin_test:hub/service/taskv2"
import work_delivery "odin_test:hub/service/work_delivery"

@(test)
test_wd_http_report_registration_and_owner_read_round_trip :: proc(t: ^testing.T) {
	context.allocator=context.temp_allocator
	c := xc_setup(t)
	defer xc_close(c)
	f := c.wire
	c.repos.work_delivery=sqlite.new_work_delivery_repository(&f.conn)
	svc := work_delivery.Service{uow_factory=&c.uow,reads=&c.repos.work_delivery}
	f.th.work_delivery=&svc
	bh := Bridge_Handlers{bridges=&f.br_svc,work_delivery=&svc}
	_, ok, err := iface.taskchain_save_directory(&f.tc_repo,domain.Task_Chain_Directory{
		directory_id="dir_wd",chain_id=f.chain_id,owner_user_id=f.owner,bridge_id=f.bridge_pin,path="/work",
	})
	if !testing.expect(t,ok,err.message) do return
	task := xc_task(t,c,"task_wd")
	report_path := "/api/v1/bridges/work-delivery/report"
	req := wire_cookie_request(f,"POST",report_path,`{
	  "version":1,"kind":"delta","directory_id":"dir_wd","destination_ref":"origin/main",
	  "repo":{"remote_url_norm":"https://example.org/repo","provider":"git"},
	  "origin_tip":{"sha":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb","fetched_at":"2026-12-03T17:00:00Z"},
	  "rows":[{"task_id":"task_wd","branch":"topic","head_sha":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","bucket":"unpushed"}]
	}`)
	xc_expect(t,work_delivery_report_handler(&bh,req),401)
	req.headers=f.agent_headers[:1] // Real bridge bearer without its instance assertion.
	post := work_delivery_report_handler(&bh,req)
	xc_expect(t,post,200)
	testing.expect(t,strings.contains(post.body,`"accepted":true`))
	register_path := fmt.tprintf("/api/v1/tasks/%s/branch/register",task.task_id)
	reg_body := `{"directory_id":"dir_wd","branch":"other"}`
	xc_expect(t,work_delivery_register_handler(&f.th,wire_cookie_request(f,"POST",register_path,reg_body)),403)
	xc_expect(t,work_delivery_register_handler(&f.th,xc_native(c,"POST",register_path,reg_body)),200)
	chain_base := fmt.tprintf("/api/v1/task-chains/%s",f.chain_id)
	read := wire_cookie_request(f,"GET",fmt.tprintf("%s/delivery",chain_base),"")
	read.query="limit=1"
	page := work_delivery_chain_handler(&f.th,read)
	xc_expect(t,page,200)
	Delivery_Envelope :: struct { data: domain.Work_Chain_Delivery }
	envelope: Delivery_Envelope
	decode_err := json.unmarshal_string(page.body,&envelope,allocator=context.temp_allocator)
	if !testing.expect(t,decode_err==nil && len(envelope.data.items)==1, page.body) do return
	refs := envelope.data.items[0].refs
	if !testing.expect_value(t,len(refs),1) do return
	testing.expect_value(t,refs[0].directory_id,"dir_wd")
	testing.expect_value(t,refs[0].origin_sha,"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb")
	cursor := envelope.data.next_cursor
	if !testing.expect(t,cursor!="") do return
	read.query=fmt.tprintf("limit=1&cursor=%s",cursor)
	xc_expect(t,work_delivery_chain_handler(&f.th,read),200)
	bad := read
	bad.path="/api/v1/task-chains/other/delivery"
	xc_expect(t,work_delivery_chain_handler(&f.th,bad),400)
	read=query_for_wd(wire_cookie_request(f,"GET",fmt.tprintf("%s/tasks",chain_base),""),"view=summary")
	tickets := list_tasks_handler(&f.th,read)
	xc_expect(t,tickets,200)
	testing.expect(t,strings.contains(tickets.body,`"delivery_bucket":"unpushed"`))
}

query_for_wd :: proc(req: Request, query: string) -> Request {
	next := req
	next.query=query
	return next
}

@(test)
test_wd_http_group_cursors_are_filter_and_group_scoped :: proc(t: ^testing.T) {
	context.allocator=context.temp_allocator
	c:=xc_setup(t)
	defer xc_close(c)
	f:=c.wire
	c.repos.work_delivery=sqlite.new_work_delivery_repository(&f.conn)
	svc:=work_delivery.Service{uow_factory=&c.uow,reads=&c.repos.work_delivery}
	f.th.work_delivery=&svc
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

@(test)
test_wd_http_CX_H10_only_committed_new_tuples_notify_the_owner_coordinator :: proc(t: ^testing.T) {
	context.allocator=context.temp_allocator
	c := xc_setup(t)
	defer xc_close(c)
	f := c.wire
	c.repos.work_delivery = sqlite.new_work_delivery_repository(&f.conn)
	svc := work_delivery.Service{uow_factory=&c.uow, reads=&c.repos.work_delivery, task_engine=&c.engine,
		queue_integration_notices=taskv2.queue_work_integration_notices,
		authorize_integration_link=taskv2.authorize_work_integration_link}
	f.th.work_delivery = &svc
	bh := Bridge_Handlers{bridges=&f.br_svc,work_delivery=&svc}
	chain, _, _ := iface.taskchain_get_chain(&f.tc_repo,f.chain_id)
	chain.coordinator_agent_instance_id = f.instance_id
	_, ok, err := iface.taskchain_save_chain(&f.tc_repo,chain)
	if !testing.expect(t,ok,err.message) do return
	_, ok, err = iface.taskchain_save_directory(&f.tc_repo,domain.Task_Chain_Directory{
		directory_id="dir_integration",chain_id=f.chain_id,owner_user_id=f.owner,bridge_id=f.bridge_pin,path="/work",
	})
	if !testing.expect(t,ok,err.message) do return
	_ = xc_task(t,c,"original")
	_ = xc_task(t,c,"second")
	_ = xc_task(t,c,"integrate")

	Notice :: struct { instance, trigger, line: string }
	notices := make([dynamic]Notice,context.temp_allocator)
	c.engine.notify_observer_ctx = &notices
	c.engine.notify_observer = proc(ctx: rawptr, inst, trigger, line: string) {
		log := (^[dynamic]Notice)(ctx)
		append(log,Notice{strings.clone(inst),strings.clone(trigger),strings.clone(line)})
	}
	row := `{"task_id":"original","branch":"topic","head_sha":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","dest_sha":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb","bucket":"needs_integration","cause":"conflict"}`
	req := wire_cookie_request(f,"POST","/api/v1/bridges/work-delivery/report","")
	req.headers = f.agent_headers[:1]
	make_body :: proc(rows: string) -> string {
		return fmt.tprintf(`{{"version":1,"kind":"delta","directory_id":"dir_integration","destination_ref":"origin/main","repo":{{"remote_url_norm":"https://example.org/work","provider":"git"}},"rows":[%s]}}`,rows)
	}
	req.body = make_body(row)
	outer, active, uerr := iface.unit_of_work_begin(&c.uow)
	if !testing.expect(t,active,uerr.message) do return
	xc_expect(t,work_delivery_report_handler(&bh,req),200)
	testing.expect_value(t,len(notices),0)
	iface.unit_of_work_rollback(&outer)
	testing.expect_value(t,len(notices),0)

	// The same tuple on two branches in one batch, then on a replay.
	alt, _ := strings.replace_all(row,"topic","alt",context.temp_allocator)
	req.body = make_body(fmt.tprintf("%s,%s",row,alt))
	xc_expect(t,work_delivery_report_handler(&bh,req),200)
	xc_expect(t,work_delivery_report_handler(&bh,req),200)
	if !testing.expect_value(t,len(notices),1) do return
	testing.expect_value(t,notices[0].instance,f.instance_id)
	testing.expect_value(t,notices[0].trigger,"integration_needed")
	testing.expect(t,strings.contains(notices[0].line,"[taskv2] integration_needed: task original, cause conflict"))
	testing.expect(t,strings.contains(notices[0].line,"Suggested brief: Integrate task original"))
	testing.expect(t,strings.contains(notices[0].line,"ham-ctl task integration link original"))

	// Changing any key component qualifies independently of workflow state.
	for pair in ([][2]string{{"original","second"},{"conflict","diverged"},
		{"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","cccccccccccccccccccccccccccccccccccccccc"},
		{"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb","cccccccccccccccccccccccccccccccccccccccc"}}) {
		changed, _ := strings.replace_all(row,pair[0],pair[1],context.temp_allocator)
		req.body = make_body(changed)
		xc_expect(t,work_delivery_report_handler(&bh,req),200)
	}
	testing.expect_value(t,len(notices),5)
	other_chain := domain.Task_Chain{chain_id="wd_foreign_chain",owner_user_id="foreign_writer",title="Foreign",kind=domain.CHAIN_KIND_MIXED_WORK,status=.Active}
	_, ok, err = iface.taskchain_save_chain(&f.tc_repo,other_chain)
	if !testing.expect(t,ok,err.message) do return
	_, ok, err = iface.taskchain_save_task(&f.tc_repo,domain.Task{
		task_id="wd_foreign_task",chain_id=other_chain.chain_id,owner_user_id=other_chain.owner_user_id,
		title="Foreign",kind=.Task,publish_state=.Published,state=.Backlog,
	})
	if !testing.expect(t,ok,err.message) do return
	bad, _ := strings.replace_all(row,"original","wd_foreign_task",context.temp_allocator)
	// Include a new valid tuple to verify that a foreign row rejects the whole batch.
	new_local, _ := strings.replace_all(row,"conflict","stale_base",context.temp_allocator)
	req.body = make_body(fmt.tprintf("%s,%s",new_local,bad))
	xc_expect(t,work_delivery_report_handler(&bh,req),404)
	testing.expect_value(t,len(notices),5)

	link_path := "/api/v1/tasks/original/delivery/integration"
	link_body := `{"integrate_task_id":"integrate"}`
	xc_expect(t,work_delivery_link_integration_handler(&f.th,xc_native(c,"PUT",link_path,`{"integrate_task_id":"wd_foreign_task"}`)),404)
	xc_expect(t,work_delivery_link_integration_handler(&f.th,xc_native(c,"PUT",link_path,link_body)),200)
	xc_expect(t,work_delivery_link_integration_handler(&f.th,xc_native(c,"PUT",link_path,link_body)),200)
	xc_expect(t,work_delivery_link_integration_handler(&f.th,xc_native(c,"PUT",link_path,`{"integrate_task_id":"second"}`)),409)
	for sample in ([][3]string{{"original","integrate_task","integrate"},{"integrate","original_task","original"}}) {
		Envelope :: struct { data: domain.Work_Task_Delivery }
		out: Envelope
		path := fmt.tprintf("/api/v1/tasks/%s/delivery",sample[0])
		read := wire_cookie_request(f,"GET",path,"")
		resp := work_delivery_task_handler(&f.th,read)
		xc_expect(t,resp,200)
		decode_err := json.unmarshal_string(resp.body,&out,allocator=context.temp_allocator)
		testing.expect(t,decode_err==nil,resp.body)
		other, has := (out.data.integrate_task if sample[1]=="integrate_task" else out.data.original_task).?
		if testing.expect(t,has,resp.body) {
			testing.expect_value(t,other.task_id,sample[2])
			testing.expect_value(t,other.title,sample[2])
			testing.expect_value(t,other.state,"backlog")
		}
		if sample[0]=="original" do testing.expect_value(t,out.data.task.bucket,"needs_integration")
		read.headers = http_test_login(t,&f.auth_svc,"foreign_delivery_reader")
		xc_expect(t,work_delivery_task_handler(&f.th,read),404)
	}
	foreign_req := wire_cookie_request(f,"PUT",link_path,link_body)
	foreign_req.headers = http_test_login(t,&f.auth_svc,"foreign_writer")
	xc_expect(t,work_delivery_link_integration_handler(&f.th,foreign_req),404)
	chain.coordinator_agent_instance_id = ""
	_, ok, err = iface.taskchain_save_chain(&f.tc_repo,chain)
	if testing.expect(t,ok,err.message) {
		xc_expect(t,work_delivery_link_integration_handler(&f.th,xc_native(c,"PUT",link_path,link_body)),403)
	}
}

@(test)
test_wd_http_coordinator_lookup_failures_leave_notice_retryable :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	c := xc_setup(t)
	defer xc_close(c)
	f := c.wire
	chain, _, _ := iface.taskchain_get_chain(&f.tc_repo, f.chain_id)
	chain.coordinator_agent_instance_id = ""
	_, ok, err := iface.taskchain_save_chain(&f.tc_repo, chain)
	if !testing.expect(t, ok, err.message) do return
	inst, found, _ := iface.agent_get_instance(&f.ag_repo, f.instance_id)
	if !testing.expect(t, found) do return
	_, ok, err = iface.taskchain_save_member(&f.tc_repo, {
		chain_id=f.chain_id, owner_user_id=f.owner, agent_instance_id=f.instance_id,
		agent_id=inst.agent_id, role="coordinator",
	})
	if !testing.expect(t, ok, err.message) do return
	_, ok, err = iface.taskchain_save_directory(&f.tc_repo, {
		directory_id="dir_retry", chain_id=f.chain_id, owner_user_id=f.owner,
		bridge_id=f.bridge_pin, path="/work",
	})
	if !testing.expect(t, ok, err.message) do return
	_ = xc_task(t, c, "task_retry")
	c.repos.work_delivery = sqlite.new_work_delivery_repository(&f.conn)
	svc := work_delivery.Service{uow_factory=&c.uow, task_engine=&c.engine,
		queue_integration_notices=taskv2.queue_work_integration_notices}
	bh := Bridge_Handlers{bridges=&f.br_svc, work_delivery=&svc}

	Capture :: struct { count: int, recipient, trigger: string }
	cap: Capture
	c.engine.notify_observer_ctx = &cap
	c.engine.notify_observer = proc(ctx: rawptr, recipient, trigger, _: string) {
		out := (^Capture)(ctx)
		out.count += 1
		out.recipient = strings.clone(recipient)
		out.trigger = strings.clone(trigger)
	}
	req := wire_cookie_request(f, "POST", "/api/v1/bridges/work-delivery/report", `{
	  "version":1,"kind":"delta","directory_id":"dir_retry","destination_ref":"origin/main",
	  "repo":{"remote_url_norm":"https://example.org/work","provider":"git"},
	  "rows":[{"task_id":"task_retry","branch":"topic","bucket":"needs_integration","cause":"conflict",
	           "head_sha":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","dest_sha":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"}]
	}`)
	req.headers = f.agent_headers[:1]

	// Interrupt the SELECT at execution time on the test-owned connection.
	// Each variant uses a fresh event key and the exact same report on retry.
	body := req.body
	for variant in ([][2]string{
		{"FROM task_chain_members WHERE chain_id = ? AND owner_user_id = ?", "conflict"},
		{"FROM task_chains WHERE chain_id = ?;", "diverged"},
		{"FROM agent_instances WHERE agent_instance_id = ?;", "stale_base"},
	}) {
		cap = {}
		req.body, _ = strings.replace_all(body, "conflict", variant[1], context.temp_allocator)
		fault := WD_Query_Interrupt{db=f.conn.db, query_fragment=variant[0]}
		if !testing.expect_value(t, wd_fault_trace(f.conn.db, 1, wd_interrupt_matching_query, &fault), 0) do return
		rejected := work_delivery_report_handler(&bh, req)
		_ = wd_fault_trace(f.conn.db, 0, nil, nil)
		testing.expect(t, fault.interrupted, variant[0])
		xc_expect(t, rejected, 500)
		testing.expect_value(t, cap.count, 0)

		xc_expect(t, work_delivery_report_handler(&bh, req), 200)
		testing.expect_value(t, cap.count, 1)
		testing.expect_value(t, cap.recipient, f.instance_id)
		testing.expect_value(t, cap.trigger, "integration_needed")
		xc_expect(t, work_delivery_report_handler(&bh, req), 200)
		testing.expect_value(t, cap.count, 1)
	}
}

when ODIN_OS == .Windows { foreign import wd_fault_sqlite "system:sqlite3.lib" }
else { foreign import wd_fault_sqlite "system:sqlite3" }

@(default_calling_convention="c")
foreign wd_fault_sqlite {
	@(link_name="sqlite3_trace_v2")
	wd_fault_trace :: proc(db: sqlite.sqlite3, mask: c.uint, callback: proc "c" (c.uint, rawptr, rawptr, rawptr) -> c.int, ctx: rawptr) -> c.int ---
	@(link_name="sqlite3_interrupt")
	wd_sqlite_interrupt :: proc(db: sqlite.sqlite3) ---
}

WD_Query_Interrupt :: struct {
	db: sqlite.sqlite3,
	query_fragment: string,
	interrupted: bool,
}

wd_interrupt_matching_query :: proc "c" (mask: c.uint, ctx, stmt, _: rawptr) -> c.int {
	context = runtime.default_context()
	if mask != 1 do return 0 // SQLITE_TRACE_STMT
	fault := (^WD_Query_Interrupt)(ctx)
	if !fault.interrupted && strings.contains(string(sqlite.sqlite3_sql(sqlite.sqlite3_stmt(stmt))), fault.query_fragment) {
		fault.interrupted = true
		wd_sqlite_interrupt(fault.db)
	}
	return 0
}
