package http

import "core:encoding/json"
import "core:testing"
import "core:strings"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import platform "odin_test:hub/platform"
import iface "odin_test:hub/repository/iface"
import sqlite "odin_test:hub/repository/sqlite"
import card_service "odin_test:hub/service/card"
import content_service "odin_test:hub/service/content"

@(test)
test_knowledge_topic_registered_wire_refuses_plaintext_and_other_owners :: proc(t: ^testing.T) {
	context.allocator=context.temp_allocator
	f: MQ_HTTP_Fixture
	mq_http_open(t,&f,"kt_transport")
	defer mq_http_base_close(f.base)
	path :: "/api/v1/knowledge-topics"
	router: Router
	router_add(&router,"POST",path,&f.agent_handlers,knowledge_topics_write_handler)
	router_add(&router,"GET",path,&f.agent_handlers,knowledge_topics_read_handler)
	req := mq_http_req(f.base,path,`{"write":{"action":"create","header":"confidential title"}}`)
	testing.expect_value(t,router_dispatch(&router,req).status,400)
	header:=mq_http_seal(`{"key":"private-runbook","title":"Confidential question","pinned":true,"last_updated":"2026-11-03T00:00:00Z"}`)
	w:=contracts.Topic_Wire_Write{write={action="create",header=header,sealed_key=mq_http_seal("private-runbook"),key_tag="aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}}
	wire,_:=json.marshal(w,allocator=context.temp_allocator)
	req.body=string(wire)
	resp:=router_dispatch(&router,req)
	if !testing.expect(t,resp.status==200,resp.body) do return
	// Re-sealing the header does not change the immutable key tag.
	w.write.header=mq_http_seal(`{"title":"Another title for the same topic"}`)
	duplicate,_:=json.marshal(w,allocator=context.temp_allocator)
	req.body=string(duplicate)
	testing.expect_value(t,router_dispatch(&router,req).status,409)
	created: struct {data: contracts.Topic_Write_Result}
	if !testing.expect(t,json.unmarshal_string(resp.body,&created,allocator=context.temp_allocator)==nil) do return
	req.method="GET"
	req.body=""
	req.query=strings.concatenate({"topic_id=",created.data.topic_id},context.temp_allocator)
	read:=router_dispatch(&router,req)
	testing.expect(t,read.status==200 && strings.contains(read.body,header))
	testing.expect(t,!strings.contains(read.body,"Confidential question") && !strings.contains(read.body,"private-runbook") && !strings.contains(read.body,"last_updated"))
	req.headers=http_test_session_headers(&f.base.auth_svc,"foreign_kt")
	testing.expect_value(t,router_dispatch(&router,req).status,404)
	req.headers={{name="Authorization",value=strings.concatenate({"Bearer ",f.base.bridge_token},context.temp_allocator)}}
	testing.expect_value(t,router_dispatch(&router,req).status,403)
}

@(test)
test_knowledge_mcp_does_not_widen_legacy_consent :: proc(t: ^testing.T) {
	context.allocator=context.temp_allocator
	f:=mcp_control_fixture(t)
	defer mcp_control_close(f)
	call:=mcp_control_request(&f.h,f.token,`{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"topics.list","arguments":{}}}`)
	testing.expect(t,strings.contains(call.body,"scope_missing"))
	catalog:=mcp_control_request(&f.h,f.token,`{"jsonrpc":"2.0","id":2,"method":"tools/list"}`)
	testing.expect(t,!strings.contains(catalog.body,"topics.list") && !strings.contains(catalog.body,"topics.edit"))
}

// Shared with the real CLI command test. The cookie comes from the same session
// service as browser login; the HTTP router and topic handlers are not mocked.
Knowledge_CLI_Fixture :: struct {
	http: MQ_HTTP_Fixture,
	router: Router,
	repos: iface.Repositories,
	factory_impl: sqlite.SQLite_Unit_Of_Work_Factory,
	factory: iface.Unit_Of_Work_Factory,
	cookie, owner: string,
}

knowledge_cli_fixture_open :: proc(f: ^Knowledge_CLI_Fixture, t: ^testing.T) {
	mq_http_open(t,&f.http,"kt_cli")
	f.repos.content = f.http.repo
	f.factory = sqlite.new_unit_of_work_factory(&f.factory_impl, &f.http.base.conn, &f.repos)
	f.http.svc.uow_factory = &f.factory
	f.owner=f.http.base.owner_user_id
	f.cookie=http_test_login_cookie(t,&f.http.base.auth_svc,f.owner).value
	router_add(&f.router,"GET","/api/v1/knowledge-topics",&f.http.agent_handlers,knowledge_topics_read_handler)
	router_add(&f.router,"POST","/api/v1/knowledge-topics",&f.http.agent_handlers,knowledge_topics_write_handler)
}

knowledge_cli_fixture_close :: proc(f: ^Knowledge_CLI_Fixture) {
	mq_http_base_close(f.http.base)
	delete(f.router.routes)
}

@(test)
test_knowledge_topic_agent_archive_route_proposes_one_card :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	f := wire_setup(t, "kt_archive_card")
	defer wire_teardown(f)
	_, seeded, seed_err := iface.agent_save(&f.ag_repo, {agent_id="agt_wire_tb2",owner_user_id=f.owner,name="Wire agent",slug="wire-agent"})
	if !testing.expect(t, seeded, seed_err.message) do return
	topic_impl: sqlite.Content_Repo_SQLite
	card_impl: sqlite.Card_Repo_SQLite
	topics := sqlite.new_content_repository(&topic_impl, &f.conn)
	cards := sqlite.new_card_repository(&card_impl, &f.conn)
	repos := iface.Repositories{content=topics,cards=cards}
	factory_impl: sqlite.SQLite_Unit_Of_Work_Factory
	factory := sqlite.new_unit_of_work_factory(&factory_impl, &f.conn, &repos)
	// The generic HTTP fixture IDs include underscores, which topic slug IDs reject.
	ids := platform.real_id_generator()
	content := content_service.Content_Service{content=&topics,agents=&f.ag_repo,clock=&f.clock,ids=&ids,uow_factory=&factory}
	cards_svc := card_service.new_card_service(cards=&cards,projects=nil,taskchains=nil,content=&content,clock=&f.clock,ids=&f.ids)
	cards_svc.uow_factory = &factory
	handlers := Agent_Action_Handlers{auth=&f.auth_svc,cards=&cards_svc,content=&content}
	path :: "/api/v1/knowledge-topics"
	router: Router
	router_add(&router, "POST", path, &handlers, knowledge_topics_write_handler)
	router_add(&router, "GET", path, &handlers, knowledge_topics_read_handler)
	owner := contracts.Auth_Context{kind=.Session,user_id=string(f.owner)}
	a, ae := content_service.create_topic(&content, owner, {action="create",header=mq_http_seal("first"),
		sealed_key=mq_http_seal("first"),key_tag="aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"})
	b, be := content_service.create_topic(&content, owner, {action="create",header=mq_http_seal("second"),
		sealed_key=mq_http_seal("second"),key_tag="bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"})
	if !testing.expect(t, ae.code == .None && be.code == .None) do return
	body, enc := json.marshal(contracts.Topic_Wire_Write{write={action="archive",topic_ids={a.topic_id,b.topic_id}}}, allocator=context.temp_allocator)
	if !testing.expect(t, enc == nil) do return
	req := wire_agent_request(f, "", string(body))
	req.path = path
	response := router_dispatch(&router, req)
	result: struct {data: contracts.Topic_Write_Result}
	if !testing.expect(t, response.status == 200 && json.unmarshal_string(response.body,&result,allocator=context.temp_allocator)==nil &&
		result.data.card_id != "" && len(result.data.topic_ids) == 2, response.body) {
		return
	}
	before, _ := content_service.list_topics(&content, owner, "", "")
	testing.expect_value(t, len(before.topics), 2)
	_, accepted, accept_err := card_service.accept_card(&cards_svc, owner, domain.Card_ID(result.data.card_id))
	if !testing.expect(t, accepted, accept_err.message) do return
	read := wire_cookie_request(f, "GET", path, "")
	page: struct {data: contracts.Topic_Page}
	hidden := router_dispatch(&router, read)
	testing.expect(t, hidden.status == 200 && json.unmarshal_string(hidden.body,&page,allocator=context.temp_allocator)==nil && len(page.data.topics) == 0)
	read.query = "include_archived=true"
	opted := router_dispatch(&router, read)
	testing.expect(t, opted.status == 200 && json.unmarshal_string(opted.body,&page,allocator=context.temp_allocator)==nil &&
		len(page.data.topics) == 2 && page.data.topics[0].archived && page.data.topics[1].archived)
}
