package http

import "core:encoding/json"
import "core:testing"
import "core:strings"
import contracts "odin_test:contracts"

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
	cookie, owner: string,
}

knowledge_cli_fixture_open :: proc(f: ^Knowledge_CLI_Fixture, t: ^testing.T) {
	mq_http_open(t,&f.http,"kt_cli")
	f.owner=f.http.base.owner_user_id
	f.cookie=http_test_login_cookie(t,&f.http.base.auth_svc,f.owner).value
	router_add(&f.router,"GET","/api/v1/knowledge-topics",&f.http.agent_handlers,knowledge_topics_read_handler)
	router_add(&f.router,"POST","/api/v1/knowledge-topics",&f.http.agent_handlers,knowledge_topics_write_handler)
}

knowledge_cli_fixture_close :: proc(f: ^Knowledge_CLI_Fixture) {
	mq_http_base_close(f.http.base)
	delete(f.router.routes)
}
