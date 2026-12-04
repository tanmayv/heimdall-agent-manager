#+private file
package http

import "base:runtime"
import "core:c"
import "core:encoding/json"
import "core:fmt"
import "core:net"
import "core:thread"
import "core:time"
import "core:strings"
import "core:testing"
import domain "odin_test:hub/domain"
import contracts "odin_test:contracts"
import iface "odin_test:hub/repository/iface"
import sqlite "odin_test:hub/repository/sqlite"
import taskv2 "odin_test:hub/service/taskv2"
import bridge_runtime "odin_test:hub/service/bridge_runtime"
import project "odin_test:hub/service/project"
import ws "odin_test:lib/ws"
import budget "odin_test:lib/budget"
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
	home := query_for_wd(wire_cookie_request(f,"GET","/api/v1/task-chains",""),"flat=1&delivery_rollup=1")
	home_list := list_task_chains_handler(&f.th,home)
	xc_expect(t,home_list,200)
	testing.expect(t,strings.contains(home_list.body,`"pending_tasks":1`),home_list.body)
	legacy := list_task_chains_handler(&f.th,query_for_wd(home,"flat=1"))
	testing.expect(t,!strings.contains(legacy.body,`"delivery_rollup"`),legacy.body)
	overview := task_chain_detail_handler(&f.th,query_for_wd(wire_cookie_request(f,"GET",chain_base,""),"view=summary"))
	xc_expect(t,overview,200)
	testing.expect(t,strings.contains(overview.body,`"work_delivery"`),overview.body)
	testing.expect(t,strings.contains(overview.body,`"fetched_at":"2026-12-03T17:00:00Z"`),overview.body)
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
test_wd_http_inventory_requires_bridge_and_fences_cursor :: proc(t: ^testing.T) {
	context.allocator=context.temp_allocator
	c := xc_setup(t)
	defer xc_close(c)
	f := c.wire
	c.repos.work_delivery=sqlite.new_work_delivery_repository(&f.conn)
	svc := work_delivery.Service{uow_factory=&c.uow,reads=&c.repos.work_delivery}
	bh := Bridge_Handlers{bridges=&f.br_svc,work_delivery=&svc}
	for id in ([]string{"dir_wd_a","dir_wd_b"}) {
		_, ok, err := iface.taskchain_save_directory(&f.tc_repo,domain.Task_Chain_Directory{
			directory_id=id,chain_id=f.chain_id,owner_user_id=f.owner,bridge_id=f.bridge_pin,path=fmt.tprintf("/%s",id),
		})
		if !testing.expect(t,ok,err.message) do return
	}
	path := "/api/v1/bridges/work-delivery/inventory"
	req := wire_cookie_request(f,"GET",path,"")
	xc_expect(t,work_delivery_inventory_handler(&bh,req),401)
	req.headers=f.agent_headers[:1]
	req.query="limit=1&bridge_id=not_the_calling_bridge&owner=not_the_calling_owner"
	post := work_delivery_inventory_handler(&bh,req)
	xc_expect(t,post,200)
	body: struct { data: domain.Work_Inventory }
	err := json.unmarshal_string(post.body,&body,allocator=context.temp_allocator)
	if !testing.expect(t,err==nil && len(body.data.items)==1,post.body) do return
	testing.expect_value(t,body.data.items[0].directory_id,"dir_wd_a")
	if !testing.expect(t,body.data.next_cursor!="") do return
	req.query=fmt.tprintf("limit=1&cursor=%s",body.data.next_cursor)
	xc_expect(t,work_delivery_inventory_handler(&bh,req),200)
	req.query=fmt.tprintf("limit=1&cursor=%s&since_revision=0",body.data.next_cursor)
	xc_expect(t,work_delivery_inventory_handler(&bh,req),400)
	req.query=fmt.tprintf("since_revision=%d",body.data.inventory_revision)
	unchanged := work_delivery_inventory_handler(&bh,req)
	xc_expect(t,unchanged,200)
	testing.expect(t,strings.contains(unchanged.body,`"items":[]`))
}

@(test)
test_wd_http_created_ref_requires_the_bridge_and_keeps_provenance :: proc(t: ^testing.T) {
	context.allocator=context.temp_allocator
	c:=xc_setup(t)
	defer xc_close(c)
	f:=c.wire
	c.repos.work_delivery=sqlite.new_work_delivery_repository(&f.conn)
	svc:=work_delivery.Service{uow_factory=&c.uow,reads=&c.repos.work_delivery}
	f.th.work_delivery=&svc
	bh:=Bridge_Handlers{bridges=&f.br_svc,work_delivery=&svc}
	_, ok, err:=iface.taskchain_save_directory(&f.tc_repo,domain.Task_Chain_Directory{
		directory_id="dir_wd",chain_id=f.chain_id,owner_user_id=f.owner,bridge_id=f.bridge_pin,path="/work",
	})
	if !testing.expect(t,ok,err.message) do return
	_ = xc_task(t,c,"task_wd")
	endpoint :: "/api/v1/bridges/work-delivery/register"
	body :: `{"task_id":"task_wd","registration":{"directory_id":"dir_wd","branch":"heimdall/task_wd","base_sha":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","base_source":"origin_fetched","creation_id":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","destination_ref":"origin/main","repo":{"remote_url_norm":"https://example.org/repo","provider":"git"}}}`
	req:=wire_cookie_request(f,"POST",endpoint,body)
	xc_expect(t,work_delivery_created_handler(&bh,req),401)
	req.headers=f.agent_headers[:1]
	xc_expect(t,work_delivery_created_handler(&bh,req),200)
	retry,_:=strings.replace_all(body,"origin_fetched","remote_tracking_fallback",context.temp_allocator)
	req=wire_cookie_request(f,"POST",endpoint,retry)
	req.headers=f.agent_headers[:1]
	xc_expect(t,work_delivery_created_handler(&bh,req),200)
	inventory,_,err_read:=svc.reads.inventory(svc.reads.ctx,string(f.owner),f.bridge_pin,{since=-1,limit=10})
	if !testing.expect(t,err_read.code==.None && inventory.inventory_revision>0,err_read.message) do return
	report := domain.Work_Report{
		version=1,kind="delta",directory_id="dir_wd",destination_ref="origin/main",
		repo={remote_url_norm="https://example.org/repo",provider="git"},
		rows={{task_id="task_wd",branch="heimdall/task_wd",head_sha="bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",bucket="uncommitted"}},
		inventory_revision=inventory.inventory_revision,
	}
	encoded,marshal_err := json.marshal(report,allocator=context.temp_allocator)
	if !testing.expect(t,marshal_err==nil) do return
	report_body := string(encoded)
	testing.expect(t,!strings.contains(report_body,"inventory_revision"),report_body)
	req=wire_cookie_request(f,"POST","/api/v1/bridges/work-delivery/report",report_body)
	req.headers=f.agent_headers[:1]
	xc_expect(t,work_delivery_report_handler(&bh,req),409)
	copied_body := fmt.tprintf(`{{"inventory_revision":%d,%s`,inventory.inventory_revision,report_body[1:])
	req.body=copied_body
	xc_expect(t,work_delivery_report_handler(&bh,req),409)
	req.body=report_body
	headers := [?]contracts.HTTP_Header{req.headers[0],{domain.WORK_REPORT_INVENTORY_HEADER,"not-a-number"}}
	req.headers=headers[:]
	xc_expect(t,work_delivery_report_handler(&bh,req),400)
	headers[1].value=fmt.tprintf("%d",inventory.inventory_revision)
	xc_expect(t,work_delivery_report_handler(&bh,req),200)
	read:=work_delivery_task_handler(&f.th,wire_cookie_request(f,"GET","/api/v1/tasks/task_wd/delivery",""))
	xc_expect(t,read,200)
	testing.expect(t,strings.contains(read.body,`"base_source":"origin_fetched"`),read.body)
	xc_expect(t,work_delivery_register_handler(&f.th,xc_native(c,"POST","/api/v1/tasks/task_wd/branch/register",
		`{"directory_id":"dir_wd","branch":"untrusted","base_source":"origin_fetched"}`)),400)
}

// Count actual SQLite statements through the Home HTTP handler, so per-row
// queries hidden inside either the list or the enrichment also fail this test.
@(test)
test_wd_http_home_projection_adds_one_statement_at_two_scales :: proc(t: ^testing.T) {
	context.allocator=context.temp_allocator
	fixture:=xc_setup(t)
	defer xc_close(fixture)
	f:=fixture.wire
	fixture.repos.work_delivery=sqlite.new_work_delivery_repository(&f.conn)
	svc:=work_delivery.Service{uow_factory=&fixture.uow,reads=&fixture.repos.work_delivery}
	f.th.work_delivery=&svc
	req:=wire_cookie_request(f,"GET","/api/v1/task-chains","")
	first_count:=0
	for scale in ([2]int{10,1000}) {
		sql:=fmt.tprintf(`WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM n WHERE i<%d)
		 INSERT OR IGNORE INTO task_chains(chain_id,owner_user_id,title,status,created_at,updated_at)
		 SELECT printf('chain_wd_%%04d',i),'%s','Home card','active','','' FROM n;
		 INSERT OR IGNORE INTO chain_work_rollup(chain_id,owner_user_id,pending_tasks,updated_at)
		 SELECT chain_id,owner_user_id,1,100 FROM task_chains WHERE chain_id GLOB 'chain_wd_*';`,scale-1,f.owner)
		if !testing.expect(t,sqlite.exec(&f.conn,sql)) do return
		baseline, augmented: Webhook_Query_Count
		event_webhook_trace_v2(f.conn.db,1,event_webhook_query_trace,&baseline)
		old:=list_task_chains_handler(&f.th,query_for_wd(req,"flat=1"))
		event_webhook_trace_v2(f.conn.db,0,nil,nil)
		event_webhook_trace_v2(f.conn.db,1,event_webhook_query_trace,&augmented)
		next:=list_task_chains_handler(&f.th,query_for_wd(req,"flat=1&delivery_rollup=1"))
		event_webhook_trace_v2(f.conn.db,0,nil,nil)
		xc_expect(t,old,200)
		xc_expect(t,next,200)
		testing.expect(t,baseline.total>0)
		testing.expect_value(t,augmented.total,baseline.total+1)
		if first_count==0 do first_count=augmented.total
		testing.expect_value(t,augmented.total,first_count)
	}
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

@(test)
test_wd_details_http_owner_bridge_binding_and_offline :: proc(t: ^testing.T) {
	context.allocator=context.temp_allocator
	c := xc_setup(t)
	defer xc_close(c)
	f := c.wire
	task := xc_task(t,c,"task_details")
	c.repos.work_delivery=sqlite.new_work_delivery_repository(&f.conn)
	svc := work_delivery.Service{uow_factory=&c.uow,reads=&c.repos.work_delivery}
	reg: project.Bridge_Runtime_Registry
	defer project.bridge_runtime_registry_destroy(&reg)
	exp := iface.Experiment_Repository{
		list_by_owner=proc(_: rawptr, owner: string)->([dynamic]domain.Experiment,domain.Domain_Error) {
			items := make([dynamic]domain.Experiment)
			append(&items,domain.Experiment{owner_user_id=strings.clone(owner),key=strings.clone(domain.PROJECT_VCS_EXPERIMENT_KEY),enabled=true})
			return items,{}
		},
	}
	bh := Bridge_Handlers{auth=&f.auth_svc,bridges=&f.br_svc,taskchains=&f.tc_svc,work_delivery=&svc,
		experiments=&exp,bridge_runtime_registry=&reg}
	_, ok, err := iface.taskchain_save_directory(&f.tc_repo,domain.Task_Chain_Directory{
		directory_id="dir_details",chain_id=f.chain_id,owner_user_id=f.owner,bridge_id=f.bridge_pin,path="/work",
	})
	if !testing.expect(t,ok,err.message) do return
	head :: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
	report := fmt.tprintf(`{{"version":1,"kind":"delta","directory_id":"dir_details","destination_ref":"origin/main",
	  "repo":{{"remote_url_norm":"https://example.org/details","provider":"git"}},
	  "rows":[{{"task_id":"%s","branch":"topic","head_sha":"%s","bucket":"unpushed"}}]}}`,task.task_id,head)
	post := wire_cookie_request(f,"POST","/api/v1/bridges/work-delivery/report",report)
	post.headers=f.agent_headers[:1]
	xc_expect(t,work_delivery_report_handler(&bh,post),200)

	path := fmt.tprintf("/api/v1/task-chains/%s/directories/dir_details/vcs/delivery-details",f.chain_id)
	req := wire_cookie_request(f,"GET",path,"")
	req.query=fmt.tprintf("task_id=%s&bridge_id=%s",task.task_id,f.bridge_foreign)
	router := new_router()
	defer router_free(&router)
	router_add(&router,"GET",WORK_DELIVERY_DETAILS_ROUTE,&bh,chain_directory_handle_vcs_delivery_details)
	testing.expect_value(t,router.routes[0].budget_class,budget.Route_Class.Heavy)
	unauth := req
	unauth.headers=nil
	xc_expect(t,router_dispatch(&router,unauth),401)
	other_owner := req
	other_owner.headers=http_test_login(t,&f.auth_svc,"wd_details_other")
	xc_expect(t,router_dispatch(&router,other_owner),404)
	foreign_task := req
	foreign_task.query="task_id=task_not_in_scope"
	xc_expect(t,router_dispatch(&router,foreign_task),404)
	start := time.tick_now()
	offline := router_dispatch(&router,req)
	xc_expect(t,offline,200)
	testing.expect(t,time.tick_since(start)<2*time.Second)
	testing.expect(t,strings.contains(offline.body,`"status":"unavailable"`) && strings.contains(offline.body,`"unavailable_reason":"bridge_offline"`),offline.body)
	orphans_req := req
	orphans_req.query="orphans=1"
	offline_orphans := router_dispatch(&router,orphans_req)
	xc_expect(t,offline_orphans,200)
	testing.expect(t,strings.contains(offline_orphans.body,`"orphans":[]`) &&
		strings.contains(offline_orphans.body,`"bridge_offline"`) &&
		!strings.contains(offline_orphans.body,`"refs":`),offline_orphans.body)
	wrong_root := req
	wrong_root.query=fmt.tprintf("task_id=%s&worktree_path=/somewhere",task.task_id)
	xc_expect(t,router_dispatch(&router,wrong_root),400)
	testing.expect_value(t,reg.command_count,0)

	// The only connected socket belongs to the configured bridge. Supplying
	// a foreign bridge hint must not change it or launder authority.
	testing.expect(t,sqlite.exec(&f.conn,fmt.tprintf("UPDATE bridges SET status='online' WHERE bridge_id='%s'",f.bridge_pin)))
	hello, admitted, _ := bridge_runtime.runtime_accept_hello(&reg,f.bridge_pin,bridge_runtime.PROTOCOL_VERSION,"",string(f.owner))
	if !testing.expect(t,admitted) do return
	listener, listen_err := net.listen_tcp({address=net.IP4_Loopback,port=0})
	if !testing.expect(t,listen_err==nil) do return
	defer net.close(listener)
	bound, _ := net.bound_endpoint(listener)
	peer, dial_err := net.dial_tcp(net.Endpoint{address=net.IP4_Loopback,port=bound.port})
	if !testing.expect(t,dial_err==nil) do return
	defer net.close(peer)
	hub, _, accept_err := net.accept_tcp(listener)
	if !testing.expect(t,accept_err==nil) do return
	defer net.close(hub)
	project.bridge_runtime_registry_set_command_socket(&reg,f.bridge_pin,hub)
	Peer :: struct {
		reg: ^project.Bridge_Runtime_Registry,
		socket: net.TCP_Socket,
		bridge_id, task_id: string,
		generation: int,
		command_ok, result_ok: bool,
	}
	job := Peer{reg=&reg,socket=peer,bridge_id=f.bridge_pin,task_id=string(task.task_id),generation=hello.generation}
	th := thread.create_and_start_with_data(&job,proc(raw: rawptr) {
		j := (^Peer)(raw)
		reader: ws.Frame_Reader
		defer ws.reader_destroy(&reader)
		_, command, received := ws.read_frame(j.socket,&reader,time.Second)
		if !received do return
		id := json_string(command,"command_id",context.temp_allocator)
		j.command_ok=json_string(command,"directory_id",context.temp_allocator)=="dir_details" &&
			json_string(command,"task_id",context.temp_allocator)==j.task_id &&
			json_string(command,"root",context.temp_allocator)=="/work"
		body := fmt.tprintf(`{{"type":"vcs_delivery_details_result","command_id":"%s","status":"ok",
			"as_of":"2026-12-03T20:00:00Z","refs":[{{"branch":"topic","head_sha":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
			"ahead":4,"behind":0,"dirty_files":1,"landed_evidence":"none","as_of":"2026-12-03T20:00:00Z"}}]}}`,id)
		j.result_ok=bridge_runtime.runtime_command_result_for_connection(j.reg,j.bridge_id,j.generation,id,body)
	})
	resp := router_dispatch(&router,req)
	thread.join(th)
	thread.destroy(th)
	xc_expect(t,resp,200)
	testing.expect(t,job.command_ok && job.result_ok)
	Task_Details :: struct { status: string, refs: []domain.Work_Detail_Ref }
	Envelope :: struct { data: Task_Details }
	out: Envelope
	if !testing.expect(t,json.unmarshal_string(resp.body,&out,allocator=context.temp_allocator)==nil && len(out.data.refs)==1,resp.body) do return
	ref := out.data.refs[0]
	testing.expect_value(t,out.data.status,"ok")
	testing.expect_value(t,ref.bridge_id,f.bridge_pin)
	testing.expect(t,ref.clone_id!="")
	testing.expect_value(t,ref.ahead,Maybe(int)(4))
	testing.expect_value(t,ref.dirty_files,Maybe(int)(1))
}
