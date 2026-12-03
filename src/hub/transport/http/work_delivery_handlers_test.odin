#+private file
package http

import "core:encoding/json"
import "core:fmt"
import "core:net"
import "core:thread"
import "core:time"
import "core:strings"
import "core:testing"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import sqlite "odin_test:hub/repository/sqlite"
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
