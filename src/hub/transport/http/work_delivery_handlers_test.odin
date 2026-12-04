#+private file
package http

import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:testing"
import domain "odin_test:hub/domain"
import contracts "odin_test:contracts"
import iface "odin_test:hub/repository/iface"
import sqlite "odin_test:hub/repository/sqlite"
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
