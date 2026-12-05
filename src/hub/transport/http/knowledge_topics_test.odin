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
	router_add(&f.router,"POST","/api/v1/knowledge-topics/batch",&f.http.agent_handlers,knowledge_topics_batch_handler)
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

@(test)
test_knowledge_topic_batch_card_apply_stale_and_storage_rollback :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	f := wire_setup(t, "kt_batch_card")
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
	ids := platform.real_id_generator()
	content := content_service.Content_Service{content=&topics,agents=&f.ag_repo,clock=&f.clock,ids=&ids,uow_factory=&factory}
	card_svc := card_service.new_card_service(cards=&cards,projects=nil,taskchains=nil,content=&content,clock=&f.clock,ids=&f.ids)
	card_svc.uow_factory = &factory
	attention_impl: sqlite.Attention_Repo_SQLite
	attention := sqlite.new_attention_repository(&attention_impl, &f.conn)
	card_svc.attention_repo = &attention
	handlers := Agent_Action_Handlers{auth=&f.auth_svc,cards=&card_svc,content=&content}
	path :: "/api/v1/knowledge-topics/batch"
	router: Router
	router_add(&router, "POST", path, &handlers, knowledge_topics_batch_handler)
	card_handlers := Card_Handlers{auth=&f.auth_svc, cards=&card_svc, clock=&f.clock}
	router_add(&router, "POST", "/api/v1/cards/*/*", &card_handlers, card_action_handler)
	owner := contracts.Auth_Context{kind=.Session,user_id=string(f.owner)}
	original := mq_http_seal("original title")
	old_section := mq_http_seal("old section")
	new_header := mq_http_seal("new title")
	new_section := mq_http_seal("new section")
	tags := [4]string{
		"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
		"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
		"cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc",
		"dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd",
	}
	seed := contracts.Topic_Write{action="create",header=original,sealed_key=mq_http_seal("key"),sections={old_section}}
	created: [3]contracts.Topic_Write_Result
	for &row, i in created {
		seed.key_tag = tags[i]
		result, err := content_service.create_topic(&content, owner, seed)
		if !testing.expect(t, err.code == .None, err.message) do return
		row = result
	}
	add := seed
	add.key_tag = tags[3]
	add.header = new_header
	writes := [4]contracts.Topic_Write{
		{action="replace",topic_id=created[0].topic_id,expected_revision=1,header=new_header,sections={new_section,new_section}},
		{action="metadata",topic_id=created[1].topic_id,expected_revision=1,header=new_header},
		{action="metadata",topic_id=created[2].topic_id,expected_revision=1,header=new_header},
		add,
	}
	batch := contracts.Topic_Batch_Write{writes=writes[:],sealed_reason=mq_http_seal("review the sweep")}
	raw, _ := json.marshal(batch)
	req := wire_agent_request(f, "", string(raw))
	req.path = path
	for suffix in ([]string{`{"second":true}`, "\x00", "\v"}) {
		malformed := wire_cookie_request(f, "POST", path, strings.concatenate({string(raw),suffix}, context.temp_allocator))
		refused := router_dispatch(&router, malformed)
		testing.expect_value(t, refused.status, 400)
	}
	req.body = strings.concatenate({string(raw)," \t\r\n"}, context.temp_allocator)
	resp := router_dispatch(&router, req)
	envelope: struct {data: contracts.Topic_Batch_Result}
	if !testing.expect(t, resp.status == 200 && json.unmarshal_string(resp.body, &envelope) == nil && envelope.data.card_id != "" &&
		len(envelope.data.results) == 0, resp.body) {
		return
	}
	card_id := domain.Card_ID(envelope.data.card_id)
	pending, _ := card_service.list_cards(&card_svc, owner, {provider=card_service.TOPIC_CHANGE_PROVIDER})
	if !testing.expect_value(t, len(pending), 1) do return
	preview: []card_service.Topic_Card_Operation
	if !testing.expect(t, json.unmarshal_string(pending[0].operations_json, &preview) == nil && len(preview) == 4) do return
	testing.expect_value(t, preview[0].previous_header, original)
	testing.expect_value(t, preview[0].section_count, 2)
	testing.expect_value(t, preview[1].section_count, 1)
	testing.expect_value(t, preview[3].previous_header, "")
	testing.expect_value(t, preview[3].write.action, "create")
	testing.expect_value(t, pending[0].rationale, batch.sealed_reason)
	before, _ := content_service.list_topics(&content, owner, "", "")
	testing.expect_value(t, len(before.topics), 3)
	for row in before.topics do testing.expect_value(t, row.revision, 1)

	// The legacy proposal for the same topic should be retired by the
	// attention sweep. The batch must survive to explain all its conflicts.
	legacy := contracts.Topic_Wire_Write{
		write=writes[1], review_text=mq_http_seal("legacy single-topic proposal"),
	}
	legacy_raw, _ := json.marshal(legacy)
	legacy_req := wire_agent_request(f, "", string(legacy_raw))
	legacy_req.path = "/api/v1/knowledge-topics"
	router_add(&router, "POST", legacy_req.path, &handlers, knowledge_topics_write_handler)
	legacy_resp := router_dispatch(&router, legacy_req)
	legacy_result: struct {data: contracts.Topic_Write_Result}
	if !testing.expect(t, legacy_resp.status == 200 && json.unmarshal_string(legacy_resp.body, &legacy_result) == nil &&
		legacy_result.data.card_id != "", legacy_resp.body) {
		return
	}

	// An owner write updates two proposed targets while the card is pending.
	owner_writes := [2]contracts.Topic_Write{writes[1],writes[2]}
	direct, _ := json.marshal(contracts.Topic_Batch_Write{writes=owner_writes[:]})
	owner_req := wire_cookie_request(f, "POST", path, string(direct))
	direct_resp := router_dispatch(&router, owner_req)
	direct_result: struct {data: contracts.Topic_Batch_Result}
	if !testing.expect(t, direct_resp.status == 200 && json.unmarshal_string(direct_resp.body, &direct_result) == nil &&
		direct_result.data.card_id == "" && len(direct_result.data.results) == 2, direct_resp.body) {
		return
	}
	testing.expect_value(t, direct_result.data.results[0].revision, 2)

	sweep_err := card_service.retire_stale_topic_cards(&card_svc, owner)
	if !testing.expect(t, sweep_err.code == .None, sweep_err.message) do return
	retired, retired_found, _ := card_service.get_card(&card_svc, owner, domain.Card_ID(legacy_result.data.card_id))
	testing.expect(t, retired_found && retired.status == domain.CARD_STATUS_RESOLVED && retired.operations_json == "[]")
	still_pending, batch_found, _ := card_service.get_card(&card_svc, owner, card_id)
	testing.expect(t, batch_found && still_pending.status == domain.CARD_STATUS_PENDING)

	// The HTTP accept handler must expose all conflicts and leave the card
	// pending, with neither the fresh replacement nor the create applied.
	accept := wire_cookie_request(f, "POST", strings.concatenate({"/api/v1/cards/",string(card_id),"/accept"}), "{}")
	denied := router_dispatch(&router, accept)
	failure: struct {error: struct {details: contracts.Topic_Batch_Error_Details}}
	if !testing.expect(t, denied.status == 409 && json.unmarshal_string(denied.body, &failure) == nil &&
		len(failure.error.details.topics) == 2, denied.body) {
		return
	}
	for issue, i in failure.error.details.topics {
		testing.expect_value(t, issue.index, i+1)
		testing.expect_value(t, issue.topic_id, created[i+1].topic_id)
		testing.expect_value(t, issue.current_revision, 2)
	}
	unchanged, _ := content_service.get_topic(&content, owner, created[0].topic_id)
	testing.expect_value(t, unchanged.revision, 1)

	// Now propose a fresh card. A conflicting scoped create after earlier
	// successful writes must roll back those writes as well.
	writes[1].expected_revision = 2
	writes[2].expected_revision = 2
	writes[3].key_tag = tags[0]
	duplicate_payload, _ := json.marshal(batch)
	req.body = string(duplicate_payload)
	duplicate := router_dispatch(&router, req)
	retry: struct {data: contracts.Topic_Batch_Result}
	if !testing.expect(t, duplicate.status == 200 && json.unmarshal_string(duplicate.body, &retry) == nil && retry.data.card_id != "", duplicate.body) do return
	_, accepted_duplicate, duplicate_err := card_service.accept_card(&card_svc, owner, domain.Card_ID(retry.data.card_id))
	testing.expect(t, !accepted_duplicate && duplicate_err.code == .Conflict, duplicate_err.message)
	rollback, _ := content_service.get_topic(&content, owner, created[0].topic_id)
	testing.expect_value(t, rollback.revision, 1)
	testing.expect_value(t, rollback.header, original)
	c_after, found, _ := card_service.get_card(&card_svc, owner, card_id)
	testing.expect(t, found && c_after.status == domain.CARD_STATUS_PENDING)

	writes[3].key_tag = tags[3]
	valid, _ := json.marshal(batch)
	req.body = string(valid)
	fresh := router_dispatch(&router, req)
	if !testing.expect(t, fresh.status == 200 && json.unmarshal_string(fresh.body, &retry) == nil && retry.data.card_id != "", fresh.body) do return
	saved, accepted, accept_err := card_service.accept_card(&card_svc, owner, domain.Card_ID(retry.data.card_id))
	if !testing.expect(t, accepted && saved.operations_json == "[]" && saved.rationale == "", accept_err.message) do return
	after, _ := content_service.list_topics(&content, owner, "", "")
	testing.expect_value(t, len(after.topics), 4)
	updated, _ := content_service.get_topic(&content, owner, created[0].topic_id)
	testing.expect(t, updated.revision == 2 && updated.header == new_header && len(updated.sections) == 2)
	meta, _ := content_service.get_topic(&content, owner, created[1].topic_id)
	testing.expect(t, meta.revision == 3 && meta.header == new_header && len(meta.sections) == 1 && meta.sections[0] == old_section)
}
