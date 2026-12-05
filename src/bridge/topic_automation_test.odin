package main

import "core:encoding/json"
import "core:crypto"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"
import contracts "odin_test:contracts"
import httpc "odin_test:lib/httpc"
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
	testing.expect_value(t,len(topic_recurrence(e[:],topic_coverage_collect(current[:]),now)),0)
	current[0].project_id="proj_b"
	testing.expect_value(t,len(topic_recurrence(e[:],topic_coverage_collect(current[:]),now)),1)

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
		created_at="2026-12-01T00:00:00Z",direction="agent_to_user",body=body,project_binding="pilot",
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
	contextless.project=""
	testing.expect_value(t,topic_automation_chat_plan(&env,contextless,nil).kind,Topic_Plan_Kind.None)
	contextless.text="My preference for code review: Summarize the tradeoffs."
	out_of_scope := contextless
	out_of_scope.project="proj_other"
	testing.expect_value(t,topic_automation_chat_plan(&env,out_of_scope,nil).kind,Topic_Plan_Kind.None)
	foreign_row := row
	foreign_row.project_id="proj_other"
	foreign_row.project_binding="foreign"
	foreign_row.body,_ = vault.seal_string(out_of_scope.text,&kr,context.temp_allocator)
	_, foreign_opened := topic_open_chat_source(foreign_row,&env)
	testing.expect(t,!foreign_opened)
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
	if !testing.expect(t,err==nil) { return }
	defer os.remove_all(root)
	path := strings.concatenate({root,"/README.md"},context.temp_allocator)
	if !testing.expect(t,os.write_entire_file_from_string(path,"Updated release steps")==nil) { return }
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
	if !testing.expect(t,os.remove(path)==nil) { return }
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

@(test)
topic_enrichment_bound_reader_resolves_checkout_alias_and_rejects_descendants :: proc(t: ^testing.T) {
	when ODIN_OS == .Windows do return
	dir, err := os.mkdir_temp("", "ham-topic-root-", context.temp_allocator)
	if !testing.expect(t,err==nil) { return }
	defer os.remove_all(dir)
	proj := strings.concatenate({dir,"/canonical"},context.temp_allocator)
	alias := strings.concatenate({dir,"/checkout"},context.temp_allocator)
	secret := strings.concatenate({dir,"/outside.md"},context.temp_allocator)
	if !testing.expect(t,os.make_directory_all(proj)==nil &&
		os.symlink(proj,alias)==nil && os.write_entire_file_from_string(secret,"Outside content")==nil) { return }
	if !testing.expect(t,os.make_directory_all(strings.concatenate({proj,"/docs"},context.temp_allocator))==nil) { return }
	if !testing.expect(t,os.write_entire_file_from_string(strings.concatenate({proj,"/docs/architecture.md"},context.temp_allocator),"Inside content")==nil) { return }
	if !testing.expect(t,os.symlink(secret,strings.concatenate({proj,"/escape.md"},context.temp_allocator))==nil &&
		os.symlink(dir,strings.concatenate({proj,"/linkdir"},context.temp_allocator))==nil) { return }
	text,mtime,kind := topic_file_snapshot(alias,"docs/architecture.md")
	testing.expect(t,text=="Inside content" && kind==.Present && time.to_unix_nanoseconds(mtime)>0)
	for relative in ([]string{"escape.md","linkdir/outside.md"}) {
		out,_,escaped := topic_file_snapshot(alias,relative)
		testing.expect(t,out=="" && escaped==.Unknown)
	}
}

@(test)
topic_enrichment_keeps_the_newest_chat_correction_after_wiping_source :: proc(t: ^testing.T) {
	kr := kt_bridge_test_key()
	defer vault.keyring_wipe(&kr)
	env := Topic_Automation{owner="fixture",project="proj_a",kr=&kr,now=time.unix(1_800_000_000,0)}
	existing := contracts.Topic_View{topic_id="ktop_1",project_id="proj_a",revision=4,
		header={key="project-canary",title="canary"},
		sections={topic_section("canary","Previous rule",{"chat_message","msg_previous"})}}
	newest,_ := vault.seal_string("Project rule canary: Wait for ten minutes.",&kr,context.temp_allocator)
	older,_ := vault.seal_string("Project rule canary: Wait for five minutes.",&kr,context.temp_allocator)
	seen := make(map[[2]string]bool,context.temp_allocator)
	rows := [?]contracts.Topic_Automation_Chat_Row{
		{message_id="msg_newer",conversation_id="conv",owner_user_id="fixture",project_id="proj_a",
			project_binding="pilot",created_at="2026-12-01T01:00:00Z",direction="user_to_agent",body=newest},
		{message_id="msg_older",conversation_id="conv",owner_user_id="fixture",project_id="proj_a",
			project_binding="pilot",created_at="2026-12-01T00:00:00Z",direction="user_to_agent",body=older},
	}
	for row,i in rows {
		wire, opened := topic_open_chat_source(row,&env)
		if !testing.expect(t,opened) do return
		plan := topic_automation_chat_plan(&env,wire,{existing},&seen)
		if i == 0 {
			if !testing.expect(t,plan.kind==.Replace && plan.sections[0].claims[0].sources[0].id=="msg_newer") do return
		} else {
			testing.expect_value(t,plan.kind,Topic_Plan_Kind.None)
		}
		crypto.zero_explicit(raw_data(wire.text),len(wire.text))
	}
}

@(test)
topic_enrichment_coverage_reads_answers_and_clusters_after_first_batch :: proc(t: ^testing.T) {
	now := time.unix(1_800_000_000,0)
	ns := time.to_unix_nanoseconds(now)
	rows := make([dynamic]Topic_Evidence,context.temp_allocator)
	for i in 0..<540 {
		id := fmt.tprintf("task_irrelevant_%d",i)
		append(&rows,Topic_Evidence{project="proj_a",task=id,text=fmt.tprintf("Unrelated%s",id),
			source={"task",id},at_ns=ns})
	}
	for id in ([]string{"task_one","task_two","task_three"}) {
		append(&rows,Topic_Evidence{project="proj_a",task=id,text="How do I rotate the TLS certificate?",
			source={"task",id},at_ns=ns-1})
	}
	unique := topic_recurrence_unique(rows[:])
	if !testing.expect_value(t,len(unique),543) do return
	plans := topic_recurrence(unique,nil,now)
	if !testing.expect(t,len(plans)==1 && len(plans[0].sections[0].claims)==3) do return
	runbook := contracts.Topic_View{project_id="proj_a",header={title="General operations"},
		sections={topic_section("Rotate the TLS certificate","Follow the quarterly procedure.",{"task","task_old"})}}
	testing.expect_value(t,len(topic_recurrence(unique,topic_coverage_collect({runbook}),now)),0)
	runbook.project_id="proj_other"
	testing.expect_value(t,len(topic_recurrence(unique,topic_coverage_collect({runbook}),now)),1)
}

@(test)
topic_enrichment_digest_replays_do_not_undo_an_approved_outcome :: proc(t: ^testing.T) {
	title :: "External rollout"
	base := topic_automation_digest_plan("proj_a",nil,"chain_a",1,title,"Outcome — completed. Initial result.","2026-12-01T00:00:00Z")
	if !testing.expect_value(t,base.kind,Topic_Plan_Kind.Create) do return
	topic := contracts.Topic_View{topic_id="ktop_existing",project_id="proj_a",revision=1,
		header={key=base.key,title=base.title},sections=base.sections}
	other := topic_automation_digest_plan("proj_a",{topic},"chain_b",2,title,"Outcome — completed. Different chain.","2026-12-01T00:00:00Z")
	if !testing.expect_value(t,other.kind,Topic_Plan_Kind.Append) do return
	testing.expect(t,other.sections[0].title!=topic.sections[0].title)
	topic.sections = {topic.sections[0],other.sections[0]}
	newer := topic_automation_digest_plan("proj_a",{topic},"chain_a",3,title,"Outcome — completed. Approved update.","2026-12-02T00:00:00Z")
	if !testing.expect_value(t,newer.kind,Topic_Plan_Kind.Replace) do return
	topic.sections = newer.sections
	topic.revision += 1
	for _ in 0..<2 {
		old := topic_automation_digest_plan("proj_a",{topic},"chain_a",1,title,"Outcome — completed. Initial result.","2026-12-01T00:00:00Z")
		again := topic_automation_digest_plan("proj_a",{topic},"chain_a",3,title,"Outcome — completed. Approved update.","2026-12-02T00:00:00Z")
		testing.expect(t,old.kind==.None && again.kind==.None)
	}
}

@(test)
topic_enrichment_query_writer_rejects_unresolved_and_unrelated_projects :: proc(t: ^testing.T) {
	dir, err := os.mkdir_temp("", "ham-topic-scope-", context.temp_allocator)
	if !testing.expect(t,err==nil) { return }
	defer os.remove_all(dir)
	kr := kt_bridge_test_key()
	defer vault.keyring_wipe(&kr)
	now := time.to_unix_nanoseconds(time.unix(1_800_000_000,0))
	scoped := Topic_Query_Pilot{project="proj_pilot",generation=8,admitted_at=now-1}
	row := Topic_Query_Observation{kind=.Recall,query="Private runbook details",conversation_id="conv_a",at_ns=now,project_id="proj_other"}
	for spec in ([?]Topic_Query_Pilot{{},scoped,{project="proj_other",generation=7,admitted_at=now-1}}) {
		token, sealed := topic_query_scoped_seal(spec,8,row,&kr)
		if sealed do _ = topic_query_log_store(dir,token,row.at_ns)
		testing.expect(t,!sealed && token=="")
	}
	files,_ := os.read_directory_by_path(dir,-1,context.temp_allocator)
	testing.expect_value(t,len(files),0)
	row.project_id="proj_pilot"
	token,okay := topic_query_scoped_seal(scoped,8,row,&kr)
	if !testing.expect(t,okay && topic_query_log_store(dir,token,row.at_ns)) do return
	files,_ = os.read_directory_by_path(dir,-1,context.temp_allocator)
	testing.expect_value(t,len(files),1)
}

@(test)
topic_enrichment_resolves_chain_citation_after_a_rename :: proc(t: ^testing.T) {
	old_title :: "Canary rollout"
	new_title :: "Emergency ledger rotation"
	digest :: "Outcome — completed. Initial result."
	base := topic_automation_digest_plan("proj_a",nil,"chain_rename",8,old_title,digest,"2026-12-01T00:00:00Z")
	if !testing.expect_value(t,base.kind,Topic_Plan_Kind.Create) do return
	extra := topic_claim("Keep the operator-authored checklist.",{"task","task_checklist"})
	original := base.sections[0]
	original.claims = {original.claims[0],extra}
	legacy := contracts.Topic_View{topic_id="ktop_original",project_id="proj_a",revision=4,
		header={key=base.key,title=base.title},sections={original}}
	// The new title matches another eligible topic exactly. This must not
	// win over the original citation, even if returned first.
	unrelated := contracts.Topic_View{topic_id="ktop_other",project_id="proj_a",revision=9,
		header={key=topic_key_for("completion-",new_title),title=new_title}}
	views := [?]contracts.Topic_View{unrelated,legacy}
	duplicate := topic_automation_digest_plan("proj_a",views[:],"chain_rename",8,new_title,digest,"2026-12-01T00:00:00Z")
	testing.expect_value(t,duplicate.kind,Topic_Plan_Kind.None)
	fresh := topic_automation_digest_plan("proj_a",views[:],"chain_rename",9,new_title,
		"Outcome — completed. Approve the replacement.","2026-12-02T00:00:00Z")
	if !testing.expect(t,fresh.kind==.Replace && fresh.topic.topic_id=="ktop_original" && len(fresh.sections)==1) do return
	testing.expect_value(t,fresh.sections[0].claims[0].sources[0].id,"chain_rename#9")
	testing.expect_value(t,fresh.sections[0].claims[1].text,extra.text)
	testing.expect_value(t,legacy.sections[0].claims[0].sources[0].id,"chain_rename#8")
}

@(test)
topic_enrichment_embeds_section_titles_and_claims_for_scoped_coverage :: proc(t: ^testing.T) {
	answer :: "Issue fresh credentials before quarter end"
	heading :: "Transport security rotation"
	now := time.unix(1_800_000_000,0)
	ns := time.to_unix_nanoseconds(now)
	queries := [?]Topic_Evidence{
		{project="proj_a",task="task_first",text="How can I renew the service certificate?",source={"task","task_first"},at_ns=ns},
		{project="proj_a",task="task_second",text="Replace aging HTTPS keys",source={"task","task_second"},at_ns=ns},
		{project="proj_a",conversation="chat_third",text="When is the next TLS refresh?",source={"conversation","chat_third"},at_ns=ns},
	}
	env := Topic_Automation{project="proj_a",now=now}
	check :: proc(t: ^testing.T, env: ^Topic_Automation, queries: []Topic_Evidence,
		scope_project, role, section_title, claim: string, want: int) {
		topic := contracts.Topic_View{project_id=scope_project,template_id=role,
			header={title="General reference"},sections={topic_section(section_title,claim,{"task","task_prior"})}}
		covers := topic_coverage_collect({topic})
		embed :: proc(env: ^Topic_Automation, texts: []string, vectors: []Recall_Query_Vector) {
			for text,i in texts {
				vec := make([]f32,2,context.temp_allocator)
				if text == "General reference" || text == "Authentication" || text == "An unrelated procedural note" do vec[1] = 1
				else do vec[0] = 1
				vectors[i] = {vec,"fixture-model"}
			}
		}
		_ = topic_automation_recurrence_vectors(env,queries,covers,embed)
		if role == "" {
			if !testing.expect(t,len(covers)==3 && covers[1].vector.fingerprint=="fixture-model" &&
				covers[2].vector.fingerprint=="fixture-model") { return }
		}
		testing.expect_value(t,len(topic_recurrence(queries,covers,env.now)),want)
	}
	for q in queries {
		testing.expect_value(t,topic_similarity(q.text,answer),Topic_Similarity.None)
		testing.expect_value(t,topic_similarity(q.text,heading),Topic_Similarity.None)
	}
	check(t,&env,queries[:],"proj_a","","Authentication",answer,0)
	check(t,&env,queries[:],"proj_a","",heading,"An unrelated procedural note",0)
	check(t,&env,queries[:],"proj_other","","Authentication",answer,1)
	check(t,&env,queries[:],"proj_a","tmpl_private","Authentication",answer,1)
}

@(test)
topic_enrichment_updates_generated_completion_not_ordinary_citations :: proc(t: ^testing.T) {
	title :: "Canary rollout"
	base := topic_automation_digest_plan("proj_a",nil,"chain_a",8,title,
		"Outcome — completed. Initial result.","2026-12-01T00:00:00Z")
	if !testing.expect_value(t,base.kind,Topic_Plan_Kind.Create) do return
	ordinary := contracts.Topic_View{topic_id="ktop_a",project_id="proj_a",revision=2,
		header={title="Rollout runbook"},
		sections={topic_section("Rollout procedure","Verify the load balancer.",{"chain","chain_a#8"})}}
	generated := contracts.Topic_View{topic_id="ktop_z",project_id="proj_a",revision=4,
		header={key=base.key,title=base.title},sections=base.sections}
	// The exact label alone also isn't enough. A section for this chain
	// carrying a different chain's completion must stay untouched.
	unrelated := topic_section(base.sections[0].title,"Keep this context.",{"chain","chain_ab#99"})
	ordinary.sections = {ordinary.sections[0],unrelated}
	plan := topic_automation_digest_plan("proj_a",{ordinary,generated},"chain_a",9,title,
		"Outcome — completed. Confirmed result.","2026-12-02T00:00:00Z")
	if !testing.expect_value(t,plan.kind,Topic_Plan_Kind.Replace) do return
	if !testing.expect_value(t,plan.topic.topic_id,generated.topic_id) do return
	if !testing.expect_value(t,len(plan.sections),1) do return
	testing.expect_value(t,plan.sections[0].claims[0].sources[0].id,"chain_a#9")
	testing.expect_value(t,ordinary.sections[0].claims[0].sources[0].id,"chain_a#8")
}

@(test)
topic_enrichment_approves_new_provenance_without_changing_displayed_digest :: proc(t: ^testing.T) {
	title :: "Canary rollout"
	project :: "proj_a"
	chain :: "chain_a"
	new_at :: "2026-12-02T00:00:00Z"
	shown := fmt.tprintf("Outcome — completed. %s",strings.repeat("a",900,context.temp_allocator))
	old_digest := fmt.tprintf("%s old details",shown)
	new_digest := fmt.tprintf("%s amended details",shown)
	base := topic_automation_digest_plan(project,nil,chain,8,title,old_digest,"2026-12-01T00:00:00Z")
	if !testing.expect_value(t,base.kind,Topic_Plan_Kind.Create) do return
	current := contracts.Topic_View{topic_id="ktop_outcome",project_id=project,revision=4,
		header={key=base.key,title=base.title},sections=base.sections}
	kr := kt_bridge_test_key()
	defer vault.keyring_wipe(&kr)
	env := Topic_Automation{project=project,kr=&kr,now=time.unix(1_800_000_000,0)}
	for digest in ([]string{old_digest,new_digest}) {
		plan := topic_automation_digest_plan(project,{current},chain,9,title,digest,new_at)
		if !testing.expect_value(t,plan.kind,Topic_Plan_Kind.Replace) do continue
		request, encoded := topic_automation_encode(&env,plan)
		if !testing.expect(t,encoded && request.write.action=="replace" &&
			request.write.expected_revision==current.revision && request.write.topic_id==current.topic_id &&
			contracts.topic_key_tag_valid(request.proposal_tag) &&
			strings.has_prefix(request.review_text,"vault:v2:")) { return }
		testing.expect_value(t,current.sections[0].claims[0].sources[0].id,"chain_a#8")
		// Read the sealed replacement that the Hub keeps after approval.
		approved, ok := topicvault.open({topic_id=current.topic_id,project_id=current.project_id,
			revision=current.revision+1,header=request.write.header,sealed_key=kt_topic_slug(&kr,base.key),
			sections=request.write.sections},&kr)
		if !testing.expect(t,ok && len(approved.sections)==1 && len(approved.sections[0].claims)==1) do return
		testing.expect_value(t,approved.sections[0].claims[0].text,current.sections[0].claims[0].text)
		testing.expect_value(t,approved.sections[0].claims[0].sources[0].id,"chain_a#9")
		testing.expect_value(t,approved.sections[0].last_updated,new_at)
		testing.expect_value(t,topic_automation_digest_plan(project,{approved},chain,9,title,digest,new_at).kind,
			Topic_Plan_Kind.None)
	}
}

topic_auto_create_fetches: int

topic_auto_create_fake_fetch :: proc(req: httpc.Request) -> (httpc.Response, httpc.Error) {
	topic_auto_create_fetches += 1
	return {}, nil
}

// Hiccup boilerplate from three tasks used to become a "recurring" topic titled
// "user / Block answered" (task_18ee425f5b98658c). Creation is now refused
// before any Hub request; non-creating plans keep their old path.
@(test)
topic_automation_refuses_generated_topic_creation :: proc(t: ^testing.T) {
	now := time.unix(1_800_000_000,0)
	ns := time.to_unix_nanoseconds(now)
	boilerplate := [?]Topic_Evidence{
		{project="proj_a",task="task_1",text="user\nBlock answered",source={"task","task_1"},at_ns=ns},
		{project="proj_a",task="task_2",text="user\nBlock answered",source={"task","task_2"},at_ns=ns-1},
		{project="proj_a",task="task_3",text="user\nBlock answered",source={"task","task_3"},at_ns=ns-2},
	}
	plans := topic_recurrence(boilerplate[:],nil,now)
	if !testing.expect_value(t,len(plans),1) do return
	testing.expect_value(t,TOPIC_AUTO_CREATE,false)
	testing.expect(t,!topic_automation_allows(plans[0]))
	testing.expect(t,topic_automation_allows(plans[0],auto_create=true))
	testing.expect(t,topic_automation_allows({kind=.Append}))
	testing.expect(t,topic_automation_allows({kind=.Replace}))

	topic_auto_create_fetches = 0
	env := Topic_Automation{owner="tanmay",project="proj_a",now=now,fetch=topic_auto_create_fake_fetch}
	seed := topic_automation_seed_doc("/nonexistent","proj_a","README.md",nil)
	testing.expect(t,topic_automation_publish(&env,plans[0]))
	testing.expect(t,topic_automation_publish(&env,{kind=.Create,project="proj_a",key="doc-readme-md",title="What does README.md cover?"}))
	testing.expect(t,topic_automation_publish(&env,seed))
	testing.expect_value(t,topic_auto_create_fetches,0)
}
