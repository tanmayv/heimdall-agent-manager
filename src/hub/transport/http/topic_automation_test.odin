package http

import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:testing"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import sqlite "odin_test:hub/repository/sqlite"

@(test)
test_topic_enrichment_sources_are_scoped_and_health_is_sealed :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	f: MQ_HTTP_Fixture
	mq_http_open(t,&f,"topic_enrichment")
	defer mq_http_base_close(f.base)
	projects_impl: sqlite.Project_Repo_SQLite
	projects := sqlite.new_project_repository(&projects_impl,&f.base.conn)
	f.svc.projects = &projects
	owner := domain.User_ID(f.base.owner_user_id)
	for p in ([]domain.Project{
		{project_id="proj_pilot",owner_user_id=owner,name="Pilot",slug="pilot",default_path=contracts.Topic_Automation_Root},
		{project_id="proj_other",owner_user_id=owner,name="Other",slug="other",default_path="/other"},
	}) {
		_, saved, err := iface.project_save(&projects,p)
		if !testing.expect(t,saved,err.message) do return
	}
	_, bound, bind_err := iface.agent_save_instance(&f.base.ag_repo,domain.Agent_Instance{
		agent_instance_id="inst_foreign_project",owner_user_id=owner,project_id="proj_other",bridge_id=f.base.bridge_id,
	})
	if !testing.expect(t,bound,bind_err.message) do return
	for room in ([]domain.Chat_Conversation{
		{conversation_id="chat_pilot",owner_user_id=owner,project_id="proj_pilot"},
		{conversation_id="chat_outside",owner_user_id=owner,project_id="proj_other"},
		{conversation_id="chat_unbound",owner_user_id=owner},
		{conversation_id="chat_conflict",owner_user_id=owner,project_id="proj_pilot",agent_instance_id="inst_foreign_project"},
		{conversation_id="chat_foreign",owner_user_id="other_user",project_id="proj_pilot"},
	}) {
		_, saved, err := iface.content_save_conversation(&f.repo,room)
		if !testing.expect(t,saved,err.message) do return
	}
	stamp := "2026-12-04T23:00:00Z"
	for m in ([]domain.Chat_Message{
		{message_id="msg_scoped",conversation_id="chat_pilot",owner_user_id=owner,direction="user_to_agent",
			message_type="text",message_status="complete",body=mq_http_seal("Project rule scoped: fixture only"),created_at=stamp},
		{message_id="msg_unbound",conversation_id="chat_outside",owner_user_id=owner,direction="user_to_agent",
			message_type="text",message_status="complete",body=mq_http_seal("I prefer the convention from a different project"),created_at=stamp},
		{message_id="msg_unbound_true",conversation_id="chat_unbound",owner_user_id=owner,direction="user_to_agent",
			message_type="text",message_status="complete",body=mq_http_seal("I prefer permitted generic preferences"),created_at=stamp},
		{message_id="msg_conflict",conversation_id="chat_conflict",owner_user_id=owner,direction="user_to_agent",
			message_type="text",message_status="complete",body=mq_http_seal("I prefer an ambiguous convention"),created_at=stamp},
		{message_id="msg_agent",conversation_id="chat_pilot",owner_user_id=owner,direction="agent_to_user",
			message_type="text",message_status="complete",body=mq_http_seal("I prefer agent guesses"),created_at=stamp},
		{message_id="msg_prior_context",conversation_id="chat_pilot",owner_user_id=owner,direction="user_to_agent",
			message_type="previous_context",message_status="complete",body=mq_http_seal("I prefer agent handoffs"),created_at=stamp},
		{message_id="msg_foreign",conversation_id="chat_foreign",owner_user_id="other_user",direction="user_to_agent",
			message_type="text",message_status="complete",body=mq_http_seal("I prefer unrelated data"),created_at=stamp},
	}) {
		_, saved, err := iface.content_save_message(&f.repo,m)
		if !testing.expect(t,saved,err.message) do return
	}
	// SQLite evaluates the retention bound using its own clock.
	if !testing.expect(t,sqlite.exec(&f.base.conn,"UPDATE chat_messages SET created_at=strftime('%Y-%m-%dT%H:%M:%SZ','now') WHERE message_id LIKE 'msg_%';")) do return
	router: Router
	router_add(&router,"GET",contracts.Topic_Automation_Path,&f.agent_handlers,topic_automation_handler)
	router_add(&router,"POST",contracts.Topic_Automation_Path,&f.agent_handlers,topic_automation_handler)
	req := mq_http_req(f.base,contracts.Topic_Automation_Path,"")
	req.method="GET"
	req.query="chat_sources=true"
	testing.expect_value(t,router_dispatch(&router,req).status,403)
	req.headers={{name="Authorization",value=strings.concatenate({"Bearer ",f.base.bridge_token},context.temp_allocator)}}
	response := router_dispatch(&router,req)
	if !testing.expect(t,response.status==200,response.body) do return
	page: struct{data: contracts.Topic_Automation_Chat_Page}
	if !testing.expect(t,json.unmarshal_string(response.body,&page,allocator=context.temp_allocator)==nil) do return
	if !testing.expect(t,len(page.data.rows)==4,response.body) do return
	testing.expect(t,page.data.rows[0].message_id=="msg_unbound_true" && page.data.rows[0].project_id=="" &&
		page.data.rows[0].project_binding=="unbound" && page.data.rows[0].body!="")
	testing.expect(t,page.data.rows[1].message_id=="msg_unbound" && page.data.rows[1].project_id=="proj_other" &&
		page.data.rows[1].project_binding=="foreign" && page.data.rows[1].body=="")
	testing.expect(t,page.data.rows[2].message_id=="msg_scoped" && page.data.rows[2].project_id=="proj_pilot" &&
		page.data.rows[2].project_binding=="pilot")
	testing.expect(t,page.data.rows[3].message_id=="msg_conflict" && page.data.rows[3].project_binding=="conflict" &&
		page.data.rows[3].body=="")
	testing.expect(t,!strings.contains(response.body,"fixture only") && !strings.contains(response.body,"different project"))

	sealed_memory := mq_http_seal("Use a different staged target")
	for memory in ([]domain.Memory{
		{memory_id="mem_seed",owner_user_id=owner,project_ids={"proj_pilot"},status="active",body=sealed_memory},
		{memory_id="mem_role",owner_user_id=owner,project_ids={"proj_pilot"},template_ids={"tmpl_worker"},status="active",body=sealed_memory},
		{memory_id="mem_foreign",owner_user_id="other_user",status="active",body=sealed_memory},
		{memory_id="mem_invalid",owner_user_id=owner,project_ids={"proj_pilot"},status="active",body="Legacy plaintext"},
	}) {
		_, saved, err := iface.content_save_memory(&f.repo,memory)
		if !testing.expect(t,saved,err.message) do return
	}
	for i in 0..<35 {
		id := fmt.tprintf("mem_batch_%02d",i)
		_, saved, err := iface.content_save_memory(&f.repo,{memory_id=id,owner_user_id=owner,
			project_ids={"proj_pilot"},status="active",body=sealed_memory})
		if !testing.expect(t,saved,err.message) do return
	}
	req.query="seed_memories=true"
	first_seeds := router_dispatch(&router,req)
	seed_page: struct{data: contracts.Topic_Automation_Memories}
	if !testing.expect(t,first_seeds.status==200 &&
		json.unmarshal_string(first_seeds.body,&seed_page,allocator=context.temp_allocator)==nil &&
		len(seed_page.data.rows)==32 && seed_page.data.next_id!="",first_seeds.body) { return }
	testing.expect(t,!strings.contains(first_seeds.body,"mem_seed"))
	req.query=fmt.tprintf("seed_memories=true&after_memory=%s",seed_page.data.next_id)
	memories := router_dispatch(&router,req)
	if !testing.expect(t,memories.status==200,memories.body) do return
	testing.expect(t,strings.contains(memories.body,"mem_seed") && strings.contains(memories.body,sealed_memory))
	for excluded in ([]string{"mem_role","mem_foreign","mem_invalid","Legacy plaintext","different staged target"}) {
		testing.expect(t,!strings.contains(memories.body,excluded))
	}
	title := mq_http_seal("Private completion subject")
	digest := mq_http_seal("Outcome — completed. A synthetic result.")
	for sql in ([]string{
		fmt.tprintf(`INSERT INTO task_chains(chain_id,owner_user_id,title,created_at,updated_at)
			VALUES('chain_topic_pilot','%s','%s','1','1'),('chain_topic_other','%s','%s','1','1');`,owner,title,owner,title),
		`UPDATE task_chains SET work_project_id='proj_pilot' WHERE chain_id='chain_topic_pilot';`,
		`UPDATE task_chains SET work_project_id='proj_other' WHERE chain_id='chain_topic_other';`,
		fmt.tprintf(`UPDATE task_chains SET status='completed',completed_at='2',completion_summary='%s' WHERE chain_id IN ('chain_topic_pilot','chain_topic_other');`,digest),
		fmt.tprintf(`INSERT INTO recall_chain_digests(completion_id,digest) SELECT completion_id,'%s'
			FROM work_chain_completions WHERE chain_id IN ('chain_topic_pilot','chain_topic_other');`,digest),
	}) {
		if !testing.expect(t,sqlite.exec(&f.base.conn,sql),sql) do return
	}
	req.query="after_digest=0"
	digests := router_dispatch(&router,req)
	if !testing.expect(t,digests.status==200,digests.body) do return
	testing.expect(t,strings.contains(digests.body,"chain_topic_pilot") && strings.contains(digests.body,digest))
	testing.expect(t,!strings.contains(digests.body,"chain_topic_other") && !strings.contains(digests.body,"synthetic result"))

	req.method="POST"
	req.query=""
	wire := contracts.Topic_Automation_Request{project_id="proj_pilot",write={
		action="create",project_id="proj_other",key_tag="aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
		sealed_key=mq_http_seal("runbook"),header=mq_http_seal(`{"title":"Example Runbook"}`),
	}}
	send :: proc(router: ^Router, req: ^Request, wire: contracts.Topic_Automation_Request) -> Response {
		data, _ := json.marshal(wire,allocator=context.temp_allocator)
		req.body=string(data)
		return router_dispatch(router,req^)
	}
	testing.expect_value(t,send(&router,&req,wire).status,403)
	wire.write.project_id="proj_pilot"
	created := send(&router,&req,wire)
	if !testing.expect(t,created.status==200,created.body) do return
	out: struct{data: contracts.Topic_Write_Result}
	if !testing.expect(t,json.unmarshal_string(created.body,&out,allocator=context.temp_allocator)==nil) do return
	id := out.data.topic_id
	wire.write={action="health",topic_id=id,expected_revision=1}
	wire.sealed_health="possibly stale"
	testing.expect_value(t,send(&router,&req,wire).status,400)
	wire.sealed_health=mq_http_seal(`{"possibly_stale":true}`)
	testing.expect_value(t,send(&router,&req,wire).status,200)
	req.method="GET"
	req.query=strings.concatenate({"topic_id=",id},context.temp_allocator)
	detail := router_dispatch(&router,req)
	got: struct{data: contracts.Topic_Sealed}
	if !testing.expect(t,json.unmarshal_string(detail.body,&got,allocator=context.temp_allocator)==nil) do return
	testing.expect(t,got.data.sealed_health==wire.sealed_health && got.data.revision==1 && !strings.contains(detail.body,"possibly_stale"))
}
