package main

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"
import contracts "odin_test:contracts"
import topicvault "odin_test:lib/topicvault"
import vault "odin_test:lib/vault"

@(test)
topic_enrichment_log_seals_reopens_and_prunes_at_ninety_days :: proc(t: ^testing.T) {
	root, err := os.mkdir_temp("", "ham-topic-query-", context.temp_allocator)
	if !testing.expect(t, err == nil) do return
	defer os.remove_all(root)
	kr := kt_bridge_test_key()
	defer vault.keyring_wipe(&kr)
	now := time.unix(1_800_000_000, 0)
	for age in ([?]time.Duration{0,TOPIC_QUERY_WINDOW,TOPIC_QUERY_RETENTION,TOPIC_QUERY_RETENTION+time.Second}) {
		row := Topic_Query_Observation{kind=.Recall,query="A private canary question",task_id="task_private",
			conversation_id="conv_private",project_id="proj_private",at_ns=time.to_unix_nanoseconds(time.time_add(now,-age))}
		if !testing.expect(t,topic_query_log_write(root,row,&kr)) do return
	}
	list, list_err := os.read_directory_by_path(root,-1,context.temp_allocator)
	if !testing.expect(t,list_err==nil && len(list)==4) do return
	for file in list {
		buf: [TOPIC_QUERY_MAX_RECORD]byte
		on_disk, ok := recall_cache_read(strings.concatenate({root,"/",file.name},context.temp_allocator),buf[:])
		testing.expect(t,ok && strings.has_prefix(string(on_disk),"vault:v2:"))
		testing.expect(t,!strings.contains(file.name,"private") && !strings.contains(string(on_disk),"private"))
	}
	_, pruned := topic_query_log_scan(root,now)
	testing.expect(t,pruned)
	after, ok := topic_query_log_scan(root,now,&kr,TOPIC_QUERY_RETENTION)
	defer topic_query_observations_wipe(after)
	if !testing.expect(t,ok && len(after)==3) do return
	for rec in after do testing.expect_value(t,rec.query,"A private canary question")
	window, window_ok := topic_query_log_scan(root,now,&kr)
	defer topic_query_observations_wipe(window)
	testing.expect(t,window_ok && len(window)==2)
	files, _ := os.read_directory_by_path(root,-1,context.temp_allocator)
	testing.expect_value(t,len(files),3)
}

@(test)
topic_enrichment_requires_three_distinct_recent_sources_and_no_topic_match :: proc(t: ^testing.T) {
	now := time.unix(1_800_000_000,0)
	ns := time.to_unix_nanoseconds(now)
	e := [?]Topic_Evidence{
		{project="proj_a",task="task_1",text="How do we deploy the canary?",source={"task","task_1"},at_ns=ns},
		{project="proj_a",task="task_1",text="Canary deployment",source={"task","task_1"},at_ns=ns-1},
		{project="proj_a",conversation="chat_2",text="Canary deployment",source={"chat_message","msg_2"},at_ns=ns-i64(TOPIC_QUERY_WINDOW)},
		{project="proj_a",task="task_3",text="Canary deployment",source={"task","task_3"},at_ns=ns-i64(TOPIC_QUERY_WINDOW)-1},
		{project="proj_b",task="task_4",text="Canary deployment",source={"task","task_4"},at_ns=ns},
		{project="proj_a",task="task_5",text="Canary deployment",source={"task","task_5"},at_ns=ns+1},
	}
	testing.expect_value(t,len(topic_recurrence(e[:],nil,now)),0)
	e[3].at_ns = ns-3
	plans := topic_recurrence(e[:],nil,now)
	if !testing.expect(t,len(plans)==1,fmt.tprintf("plans=%d similarity=%v key=%s",len(plans),topic_similarity(e[0].text,e[1].text),topic_key_for("recurring-",e[0].text))) do return
	testing.expect(t,plans[0].kind==.Create && plans[0].project=="proj_a" && len(plans[0].sections[0].claims)==3)
	testing.expect_value(t,plans[0].sections[0].claims[0].sources[0].id,"msg_2")
	current := [?]contracts.Topic_View{{project_id="proj_a",header={title="Deploy the canary"}}}
	testing.expect_value(t,len(topic_recurrence(e[:],current[:],now)),0)
	current[0].project_id="proj_b"
	testing.expect_value(t,len(topic_recurrence(e[:],current[:],now)),1)

	// A meaning match need not share words, but only same-model vectors can vote.
	a := [?]f32{1,0}
	b := [?]f32{0.85,0.5}
	testing.expect_value(t,topic_similarity("ship", "rollout", {a[:],"model"}, {b[:],"model"}),Topic_Similarity.Semantic)
	testing.expect_value(t,topic_similarity("ship", "rollout", {a[:],"model"}, {b[:],"different"}),Topic_Similarity.None)
}

@(test)
topic_enrichment_sealed_chat_is_owner_bound_and_routes_apply_rules :: proc(t: ^testing.T) {
	kr := kt_bridge_test_key()
	defer vault.keyring_wipe(&kr)
	env := Topic_Automation{owner="fixture",project="proj_a",kr=&kr,now=time.unix(1_800_000_000,0)}
	body, _ := vault.seal_string("Project rule canary: Wait for the smoke test.",&kr,context.temp_allocator)
	row := contracts.Topic_Automation_Chat_Row{
		message_id="msg_1",conversation_id="conv_1",owner_user_id="fixture",project_id="proj_a",
		created_at="2026-12-01T00:00:00Z",direction="agent_to_user",body=body,
	}
	_, agent_accepted := topic_open_chat_source(row,&env)
	testing.expect(t,!agent_accepted)
	row.direction="user_to_agent"
	wire, ok := topic_open_chat_source(row,&env)
	if !testing.expect(t,ok) do return
	create := topic_automation_chat_plan(&env,wire,nil)
	if !testing.expect(t,create.kind==.Create && create.project=="proj_a") do return
	testing.expect_value(t,create.sections[0].claims[0].sources[0].id,"msg_1")
	contextless := wire
	contextless.project_bound=false
	testing.expect_value(t,topic_automation_chat_plan(&env,contextless,nil).kind,Topic_Plan_Kind.None)
	contextless.text="My preference for code review: Summarize the tradeoffs."
	about := topic_automation_chat_plan(&env,contextless,nil)
	testing.expect(t,about.kind==.Create && about.project=="" && about.key=="about-the-user")

	current := contracts.Topic_View{topic_id="ktop_1",project_id="proj_a",revision=4,
		header={key=create.key,title=create.title},sections=create.sections}
	testing.expect_value(t,topic_automation_chat_plan(&env,wire,{current}).kind,Topic_Plan_Kind.None)
	append_plan := topic_origin_plan(current,"New evidence","Check the request count.",{"chain","chain_synthetic#9"})
	append_request, append_ok := topic_automation_encode(&env,append_plan)
	testing.expect(t,append_ok && append_request.write.action=="append" && append_request.write.header=="" &&
		append_request.review_text=="" && len(append_request.write.sections)==1)
	wire.at_ns += i64(time.Hour)
	wire.message_id="msg_2"
	wire.text="Project rule canary: Wait for five minutes."
	correction := topic_automation_chat_plan(&env,wire,{current})
	input, sealed := topic_automation_encode(&env,correction)
	if !testing.expect(t,sealed && correction.kind==.Replace) do return
	testing.expect(t,input.write.action=="replace" && input.write.expected_revision==4 &&
		contracts.topic_key_tag_valid(input.proposal_tag) && strings.has_prefix(input.review_text,"vault:v2:"))
	raw, _ := json.marshal(input,allocator=context.temp_allocator)
	testing.expect(t,!strings.contains(string(raw),"five minutes") && !strings.contains(string(raw),"msg_2"))
	opened, valid := topicvault.open({header=input.write.header,sealed_key=kt_topic_slug(&kr,create.key),
		sections=input.write.sections},&kr)
	testing.expect(t,valid && len(opened.sections)==1 && opened.sections[0].claims[0].sources[0].id=="msg_2",fmt.tprintf("valid=%v decrypted=%v",valid,opened))
}

kt_topic_slug :: proc(kr: ^vault.Vault_Keyring, key: string) -> string {
	token, _ := vault.seal_string(key,kr,context.temp_allocator)
	return token
}

@(test)
topic_enrichment_file_change_and_removal_require_review :: proc(t: ^testing.T) {
	root, err := os.mkdir_temp("", "ham-topic-source-", context.temp_allocator)
	if !testing.expect(t,err==nil) do return
	defer os.remove_all(root)
	path := strings.concatenate({root,"/README.md"},context.temp_allocator)
	if !testing.expect(t,os.write_entire_file_from_string(path,"Updated release steps")==nil) do return
	seed := topic_automation_seed_doc(root,"proj_a","README.md",nil)
	if !testing.expect(t,seed.kind==.Create && seed.key=="doc-readme-md" && seed.verified) do return
	testing.expect(t,len(seed.sections)==1 && seed.sections[0].claims[0].sources[0].id=="README.md")
	testing.expect_value(t,topic_automation_seed_doc(root,"proj_a","README.md",{{project_id="proj_a",header={key=seed.key}}}).kind,Topic_Plan_Kind.None)
	topic := contracts.Topic_View{topic_id="ktop_document",project_id="proj_a",revision=1,
		header={title="Release steps",last_verified="2000-01-01T00:00:00Z"},
		sections={topic_section("Release","Old release steps",{"file","README.md"})}}
	stale, proposed := topic_automation_file_plan(topic,root)
	if !testing.expect(t,stale && proposed.kind==.Replace && len(proposed.sections)==1) do return
	testing.expect_value(t,proposed.sections[0].claims[0].text,"Updated release steps")
	testing.expect_value(t,topic.sections[0].claims[0].text,"Old release steps")
	topic.header.last_verified="2100-01-01T00:00:00Z"
	fresh, none := topic_automation_file_plan(topic,root)
	testing.expect(t,!fresh && none.kind==.None)
	if !testing.expect(t,os.remove(path)==nil) do return
	missing, removal := topic_automation_file_plan(topic,root)
	testing.expect(t,missing && removal.kind==.Replace && len(removal.sections)==0)
	_,_,outside := topic_file_snapshot(root,"../credentials")
	testing.expect_value(t,outside,Topic_File_Status.Unknown)
}

@(test)
topic_enrichment_draft_uses_only_the_target_project_and_keeps_citations :: proc(t: ^testing.T) {
	index, opened := task_chain_search_index_open()
	if !testing.expect(t,opened) do return
	defer task_chain_search_index_close(&index)
	index.recall_ready=true
	for row in ([]Task_Chain_Search_Document{
		{kind="task",id="task_right",task_id="task_right",project_id="proj_a",owner_user_id="fixture",
			title="Canary rollout guide",description="Wait for the smoke checks before promoting the staged service.",source_revision=1},
		{kind="task",id="task_wrong",task_id="task_wrong",project_id="proj_other",owner_user_id="fixture",
			title="Canary rollout",description="Run a different organization's private production rollout.",source_revision=2},
		{kind="task",id="task_outside",task_id="task_outside",project_id="proj_a",owner_user_id="other",
			title="Canary rollout",description="Run a different owner's private rollout.",source_revision=3},
	}) {
		if !testing.expect(t,task_chain_search_index_upsert(&index,row)) do return
	}
	state := Task_Chain_Search_State{index=index,ready=true,vault_generation=4}
	env := Topic_Automation{owner="fixture",project="proj_a",generation=4,now=time.unix(1_800_000_000,0)}
	draft, ok := topic_scoped_draft(&env,"Canary rollout",&state)
	if !testing.expect(t,ok && len(draft.claims)==1) do return
	testing.expect_value(t,draft.claims[0].sources[0].id,"task_right")
	testing.expect(t,strings.contains(draft.claims[0].text,"smoke checks"))
	state.vault_locked=true
	_, locked := topic_scoped_draft(&env,"Canary rollout",&state)
	testing.expect(t,!locked)
}
