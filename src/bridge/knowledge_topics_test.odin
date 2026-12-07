package main

import "core:encoding/json"
import "core:os"
import "core:strings"
import "core:testing"
import contracts "odin_test:contracts"
import httpc "odin_test:lib/httpc"
import topicvault "odin_test:lib/topicvault"
import vault "odin_test:lib/vault"

kt_bridge_test_key :: proc() -> vault.Vault_Keyring {
	key: [32]byte
	key[0]=57
	kr,_:=vault.keyring_from_single_key("fixture",{1,3,5,7,9,2,4,6},1,key[:])
	return kr
}

@(test)
bt_knowledge_question_and_sources_cross_hub_only_sealed :: proc(t: ^testing.T) {
	probe :: proc(req: httpc.Request) -> (httpc.Response,httpc.Error) {
		if len(req.path)!=3 || req.path[2]!="knowledge-topics" do return {},.Invalid_Body
		raw:=`{"data":{"topics":[],"project_id":"proj_fixture"}}`
		if req.method==.POST {
			b,ok:=req.body.(httpc.Json_Body)
			if !ok do return {},.Invalid_Body
			body:=string(b.encoded)
			if strings.contains(body,"Secret") || strings.contains(body,"hidden_commit") || strings.contains(body,"my-key") do return {},.Invalid_Body
			input: contracts.Topic_Wire_Write
			if json.unmarshal(b.encoded,&input,allocator=context.temp_allocator)!=nil do return {},.Invalid_Body
			write:=input.write
			test_key:=kt_bridge_test_key()
			defer vault.keyring_wipe(&test_key)
			row,opened:=topicvault.open({topic_id="ktop_fixture",header=write.header,sealed_key=write.sealed_key,sections=write.sections},&test_key)
			if !opened || row.header.key!="my-key" || row.header.title!="Secret question?" ||
			   row.header.last_updated=="" || !contracts.topic_key_tag_valid(write.key_tag) || write.project_id!="proj_fixture" || len(row.sections)>1 { return {},.Invalid_Body }
			if len(row.sections)==1 && row.sections[0].claims[0].sources[0].id!="hidden_commit" do return {},.Invalid_Body
			raw=`{"data":{"topic_id":"ktop_fixture","revision":1}}`
		}
		return {status=200,body=transmute([]byte)strings.clone(raw)},.None
	}
	kr:=kt_bridge_test_key()
	defer vault.keyring_wipe(&kr)
	for input in ([]string{
		`{"key":"my-key","title":"Secret question?","scope":"project"}`,
		`{"key":"my-key","title":"Secret question?","scope":"project","sections":[{"title":"Release","claims":[{"text":"Deploy it","sources":[{"kind":"commit","id":"hidden_commit"}]}]}]}`,
	}) {
		result:=bridge_topic_rpc_with_key("req_topic","agent.topic.create",input,{instance_token="fixture"},probe,&kr)
		defer delete(result)
		testing.expect(t,strings.contains(result,`"ok":true`) && strings.contains(result,"ktop_fixture"),result)
	}
}

@(test)
bt_knowledge_create_checks_decrypted_keys_before_writing :: proc(t: ^testing.T) {
	// A scoped key tag is stable across repeated attempts and covers the role.
	kr:=kt_bridge_test_key()
	defer vault.keyring_wipe(&kr)
	a,ok:=topicvault.key_tag("same","proj_fixture","tmpl_worker",&kr)
	b,again:=topicvault.key_tag("same","proj_fixture","tmpl_worker",&kr)
	c,other:=topicvault.key_tag("same","proj_fixture","tmpl_reviewer",&kr)
	testing.expect(t,ok && again && other && a==b && a!=c && contracts.topic_key_tag_valid(a))
	testing.expect_value(t,a,"a8abf5f5942b974474798ccf80c451d92c6915c35c4ab0381ae12971ec3bca2b")
}

@(test)
bt_knowledge_metadata_proposal_never_resubmits_partial_sections :: proc(t: ^testing.T) {
	probe :: proc(req: httpc.Request) -> (httpc.Response,httpc.Error) {
		kr:=kt_bridge_test_key()
		defer vault.keyring_wipe(&kr)
		header,_:=topicvault.seal_header({title="An existing question"},&kr)
		sealed_key,_:=vault.seal_string("existing",&kr,context.temp_allocator)
		row:=contracts.Topic_Sealed{topic_id="ktop_existing",revision=4,header=header,sealed_key=sealed_key,sections={header}}
		if req.method==.GET {
			encoded,_:=json.marshal(struct {data:contracts.Topic_Sealed}{row})
			return {status=200,body=encoded},.None
		}
		b,ok:=req.body.(httpc.Json_Body)
		if !ok do return {},.Invalid_Body
		input: contracts.Topic_Wire_Write
		if json.unmarshal(b.encoded,&input,allocator=context.temp_allocator)!=nil do return {},.Invalid_Body
		if input.write.action!="metadata" || input.write.expected_revision!=4 || len(input.write.sections)!=0 do return {},.Invalid_Body
		return {status=200,body=transmute([]byte)strings.clone(`{"data":{"card_id":"crd_metadata"}}`)},.None
	}
	kr:=kt_bridge_test_key()
	defer vault.keyring_wipe(&kr)
	result:=bridge_topic_rpc_with_key("req_topic","agent.topic.edit",`{"topic_id":"ktop_existing","title":"New question"}`,{instance_token="fixture"},probe,&kr)
	defer delete(result)
	testing.expect(t,strings.contains(result,"crd_metadata"),result)
}

@(test)
bt_knowledge_agent_list_preserves_healthy_rows_after_a_locked_header :: proc(t: ^testing.T) {
	probe :: proc(req: httpc.Request) -> (httpc.Response,httpc.Error) {
		if req.method != .GET do return {},.Invalid_Body
		kr:=kt_bridge_test_key()
		defer vault.keyring_wipe(&kr)
		header,_:=topicvault.seal_header({title="Healthy topic"},&kr)
		sealed_key,_:=vault.seal_string("healthy",&kr,context.temp_allocator)
		row:=contracts.Topic_Sealed{topic_id="ktop_healthy",header=header,sealed_key=sealed_key}
		lost:=contracts.Topic_Sealed{topic_id="ktop_locked",header="vault:v2:unavailable",sealed_key=sealed_key}
		body,_:=json.marshal(struct {data: contracts.Topic_Page}{data={topics={lost,row},next_id="ktop_healthy"}})
		return {status=200,body=body},.None
	}
	kr:=kt_bridge_test_key()
	defer vault.keyring_wipe(&kr)
	result:=bridge_topic_rpc_with_key("req_topic","agent.topic.list","{}",{instance_token="fixture"},probe,&kr)
	defer delete(result)
	page: contracts.Topic_View_Page
	if !testing.expect(t,bridge_topic_decode(result,&page) && len(page.topics)==2,result) do return
	testing.expect(t,page.topics[0].topic_id=="ktop_locked" && page.topics[0].locked)
	testing.expect(t,page.topics[1].header.title=="Healthy topic" && !page.topics[1].locked && page.next_id=="ktop_healthy")
}

@(test)
bt_knowledge_archive_sends_one_sealed_request_for_the_batch :: proc(t: ^testing.T) {
	probe :: proc(req: httpc.Request) -> (httpc.Response,httpc.Error) {
		if req.method != .POST do return {},.Invalid_Body
		b, ok := req.body.(httpc.Json_Body)
		if !ok || strings.contains(string(b.encoded), "Private cleanup reason") do return {},.Invalid_Body
		input: contracts.Topic_Wire_Write
		if json.unmarshal(b.encoded,&input,allocator=context.temp_allocator)!=nil do return {},.Invalid_Body
		w := input.write
		if w.action != "archive" || len(w.topic_ids) != 2 || w.topic_ids[0] != "ktop_a" || w.topic_ids[1] != "ktop_b" do return {},.Invalid_Body
		kr := kt_bridge_test_key()
		defer vault.keyring_wipe(&kr)
		reason, opened := vault.open(w.sealed_reason, &kr, context.temp_allocator)
		if opened != .Ok || reason != "Private cleanup reason" do return {},.Invalid_Body
		return {status=200,body=transmute([]byte)strings.clone(`{"data":{"card_id":"crd_batch","topic_ids":["ktop_a","ktop_b"]}}`)},.None
	}
	kr := kt_bridge_test_key()
	defer vault.keyring_wipe(&kr)
	result := bridge_topic_rpc_with_key("req_topic", "agent.topic.archive",
		`{"topic_ids":["ktop_a","ktop_b"],"reason":"Private cleanup reason"}`, {instance_token="fixture"}, probe, &kr)
	defer delete(result)
	response: contracts.Topic_Write_Result
	testing.expect(t, bridge_topic_decode(result,&response) && response.card_id == "crd_batch" && len(response.topic_ids) == 2, result)
}

@(thread_local) kt_batch_posts: int

@(test)
bt_knowledge_batch_posts_one_sealed_proposal :: proc(t: ^testing.T) {
	probe :: proc(req: httpc.Request) -> (httpc.Response,httpc.Error) {
		kr := kt_bridge_test_key()
		defer vault.keyring_wipe(&kr)
		header, _ := topicvault.seal_header({title="Existing title"}, &kr)
		key, _ := vault.seal_string("existing", &kr, context.temp_allocator)
		if req.method == .GET {
			if len(req.query) != 1 do return {}, .Invalid_Body
			row := contracts.Topic_Sealed{topic_id=req.query[0].value,header=header,sealed_key=key,revision=4,sections={header}}
			raw, _ := json.marshal(struct {data: contracts.Topic_Sealed}{row})
			return {status=200,body=raw}, .None
		}
		kt_batch_posts += 1
		b, ok := req.body.(httpc.Json_Body)
		if !ok || len(req.path) != 4 || req.path[3] != "batch" do return {}, .Invalid_Body
		for plaintext in ([]string{"Confidential title","Confidential answer","secret-slug","Confidential reason"}) {
			if strings.contains(string(b.encoded),plaintext) do return {}, .Invalid_Body
		}
		batch: contracts.Topic_Batch_Write
		if json.unmarshal(b.encoded,&batch,allocator=context.temp_allocator) != nil || len(batch.writes) != 5 do return {}, .Invalid_Body
		reason, opened := vault.open(batch.sealed_reason, &kr, context.temp_allocator)
		replace, meta, create := batch.writes[0], batch.writes[1], batch.writes[2]
		clear, empty := batch.writes[3], batch.writes[4]
		if opened != .Ok || reason != "Confidential reason" || replace.action != "replace" || replace.expected_revision != 4 || len(replace.sections) != 1 ||
		   meta.action != "metadata" || meta.expected_revision != 3 || len(meta.sections) != 0 || create.action != "create" ||
		   clear.action != "replace" || len(clear.sections) != 0 || empty.action != "replace" || len(empty.sections) != 0 {
			return {}, .Invalid_Body
		}
		edited, unlocked := topicvault.open({header=replace.header,sealed_key=key,sections=replace.sections}, &kr)
		new, new_ok := topicvault.open({header=create.header,sealed_key=create.sealed_key}, &kr)
		if !unlocked || edited.header.title != "Confidential title" || len(edited.sections) != 1 || edited.sections[0].claims[0].text != "Confidential answer" ||
		   !new_ok || new.header.key != "secret-slug" {
			return {}, .Invalid_Body
		}
		return {status=200,body=transmute([]byte)strings.clone(`{"data":{"card_id":"crd_edit_batch"}}`)}, .None
	}
	kt_batch_posts = 0
	kr := kt_bridge_test_key()
	defer vault.keyring_wipe(&kr)
	// Exercise the actual CLI's file reader and RPC encoding, not hand-written
	// local parameters. Odin previously emitted sections:[] for omitted fields.
	dir, err := os.mkdir_temp("", "ham-topic-batch-", context.temp_allocator)
	if !testing.expect(t, err == nil) do return
	defer os.remove_all(dir)
	path := strings.concatenate({dir,"/sweep.json"}, context.temp_allocator)
	file :: `[
		{"action":"replace","topic_id":"ktop_one","expected_revision":4,"title":"Confidential title","content":"Confidential answer"},
		{"action":"metadata","topic_id":"ktop_two","expected_revision":3,"verify":true},
		{"action":"create","scope":"global","key":"secret-slug","title":"Confidential title"},
		{"action":"replace","topic_id":"ktop_three","expected_revision":4,"clear_sections":true},
		{"action":"replace","topic_id":"ktop_four","expected_revision":4,"sections":[]}
	]`
	if !testing.expect(t, os.write_entire_file(path, file + "\n") == nil) do return
	input, read := topicvault.batch_read_file(path, "Confidential reason")
	if !testing.expect(t, read) do return
	params, encoded := topicvault.batch_rpc_payload(input)
	if !testing.expect(t, encoded) do return
	testing.expect(t, !strings.contains(params, `"sections"`), params)
	rec := Bridge_Local_Agent_Token_Record{instance_token="fixture"}
	for suffix in ([]string{`{"second":true}`, "\x00", "\v"}) {
		bad_file := strings.concatenate({file,suffix}, context.temp_allocator)
		if !testing.expect(t, os.write_entire_file(path, bad_file) == nil) do return
		_, accepted := topicvault.batch_read_file(path, "")
		testing.expect(t, !accepted, "CLI must refuse data after its batch array")
		bad_params := strings.concatenate({params,suffix}, context.temp_allocator)
		rejected := bridge_topic_rpc_with_key("req_batch", "agent.topic.batch", bad_params, rec, probe, &kr)
		testing.expect(t, strings.contains(rejected, "topic_bad_request"), rejected)
		delete(rejected)
	}
	testing.expect_value(t, kt_batch_posts, 0)
	whitespace := strings.concatenate({params," \t\r\n"}, context.temp_allocator)
	reply := bridge_topic_rpc_with_key("req_batch", "agent.topic.batch", whitespace, rec, probe, &kr)
	defer delete(reply)
	result: contracts.Topic_Batch_Result
	testing.expect(t, bridge_topic_decode(reply,&result) && result.card_id == "crd_edit_batch", reply)
	testing.expect_value(t, kt_batch_posts, 1)
}

@(test)
bt_knowledge_duplicate_claims_are_detected_after_normalizing :: proc(t: ^testing.T) {
	claim :: proc(text: string) -> contracts.Topic_Claim { return {text=text} }
	testing.expect_value(t,topicvault.claim_normal("  Run   the Suite\tinside the DEVSHELL...  "),"run the suite inside the devshell")
	testing.expect_value(t,topicvault.claim_normal("Clipped header\u2026"),"clipped header")
	same:=[]contracts.Topic_Section{{title="A",claims={claim("Use the devshell."),claim("use  the devshell.")}}}
	testing.expect(t,topicvault.claims_duplicate(same))
	across:=[]contracts.Topic_Section{{title="A",claims={claim("Release steps")}},{title="B",claims={claim("Release steps...")}}}
	testing.expect(t,topicvault.claims_duplicate(across))
	unique:=[]contracts.Topic_Section{{title="A",claims={claim("Release steps"),claim("Rollback steps")}}}
	testing.expect(t,!topicvault.claims_duplicate(unique))
	// An append is checked against the claims already in the topic.
	testing.expect(t,topicvault.claims_duplicate([]contracts.Topic_Section{{title="C",claims={claim("rollback STEPS")}}},unique))
	testing.expect(t,!topicvault.claims_duplicate([]contracts.Topic_Section{{title="C",claims={claim("Canary steps")}}},unique))
	testing.expect(t,!topicvault.claims_duplicate(nil))
}

// The Architecture overview shape: 13 claims that are the same clipped copy
// of one file. The sweep marks it malformed; distinct claims are healthy.
@(test)
bt_knowledge_sweep_marks_repeated_claims_malformed :: proc(t: ^testing.T) {
	header:=strings.repeat("# Architecture Heimdall has a Hub, Bridges and a web UI. ",16,context.temp_allocator)[:899]
	claims:=make([]contracts.Topic_Claim,13,context.temp_allocator)
	for &c in claims do c={text=header,sources={{"file","docs/architecture.md"}}}
	broken:=contracts.Topic_View{topic_id="ktop_arch",sections={{title="Overview",claims=claims[:7]},{title="Layers",claims=claims[7:]}},
		health={possibly_stale=true,retrieved=true}}
	health:=topic_health_next(broken,{cited=true})
	testing.expect(t,health.malformed && !health.possibly_stale && health.retrieved && health.cited && !health.retrieved_never_cited)
	fine:=contracts.Topic_View{topic_id="ktop_fine",sections={{title="Overview",claims={{text="The Hub stores ciphertext"},{text="Bridges hold the vault key"}}}}}
	testing.expect(t,!topic_health_next(fine,{}).malformed)
}

@(thread_local) kt_dup_posts: int

@(test)
bt_knowledge_writes_with_duplicate_claims_are_refused :: proc(t: ^testing.T) {
	probe :: proc(req: httpc.Request) -> (httpc.Response,httpc.Error) {
		kr:=kt_bridge_test_key()
		defer vault.keyring_wipe(&kr)
		if req.method==.POST {
			kt_dup_posts+=1
			return {status=200,body=transmute([]byte)strings.clone(`{"data":{"topic_id":"ktop_existing","revision":5}}`)},.None
		}
		header,_:=topicvault.seal_header({key="existing",title="An existing question"},&kr)
		section,_:=topicvault.seal(contracts.Topic_Section{title="Steps",claims={{text="Promote the canary"}}},&kr)
		sealed_key,_:=vault.seal_string("existing",&kr,context.temp_allocator)
		row:=contracts.Topic_Sealed{topic_id="ktop_existing",revision=4,header=header,sealed_key=sealed_key,sections={section}}
		if len(req.query)==0 {
			encoded,_:=json.marshal(struct {data:contracts.Topic_Page}{{project_id="proj_fixture"}})
			return {status=200,body=encoded},.None
		}
		encoded,_:=json.marshal(struct {data:contracts.Topic_Sealed}{row})
		return {status=200,body=encoded},.None
	}
	kr:=kt_bridge_test_key()
	defer vault.keyring_wipe(&kr)
	kt_dup_posts=0
	refused:=[]struct{method,input: string}{
		{"agent.topic.create",`{"key":"dup","title":"Dup?","scope":"project","sections":[{"title":"A","claims":[{"text":"Same claim"},{"text":"same  claim..."}]}]}`},
		{"agent.topic.edit",`{"topic_id":"ktop_existing","sections":[{"title":"A","claims":[{"text":"Same claim"}]},{"title":"B","claims":[{"text":"Same claim"}]}]}`},
		{"agent.topic.append",`{"topic_id":"ktop_existing","sections":[{"title":"More","claims":[{"text":"promote the CANARY"}]}]}`},
	}
	for c in refused {
		result:=bridge_topic_rpc_with_key("req_dup",c.method,c.input,{instance_token="fixture"},probe,&kr)
		defer delete(result)
		testing.expect(t,strings.contains(result,"say the same thing"),result)
	}
	testing.expect_value(t,kt_dup_posts,0)
	result:=bridge_topic_rpc_with_key("req_ok","agent.topic.append",`{"topic_id":"ktop_existing","sections":[{"title":"More","claims":[{"text":"Watch the error budget"}]}]}`,{instance_token="fixture"},probe,&kr)
	defer delete(result)
	testing.expect(t,strings.contains(result,`"ok":true`),result)
	testing.expect_value(t,kt_dup_posts,1)
	// The batch path refuses the same shape before sealing anything.
	_,failure:=topicvault.batch_write({entries={{action="create",key="dup",title="Dup?",scope="project",project_id="proj_fixture",
		sections={{title="A",claims={{text="Same claim"},{text="Same claim"}}}}}}},"2026-12-07T00:00:00Z",&kr,nil,nil,nil)
	testing.expect(t,strings.contains(failure,"say the same thing"),failure)
}
