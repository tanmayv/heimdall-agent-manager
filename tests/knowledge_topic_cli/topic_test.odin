// Run separately so the real Hub/SQLite fixture does not link into ham-ctl.
// scripts/dev-odin.sh test tests/knowledge_topic_cli
package knowledge_topic_cli_test

import "core:testing"
import "core:encoding/json"
import "core:strings"
import contracts "odin_test:contracts"
import ctl "odin_test:ctl"
import http "odin_test:hub/transport/http"
import httpc "odin_test:lib/httpc"
import topicvault "odin_test:lib/topicvault"
import vault "odin_test:lib/vault"

@(thread_local) kt_cli_fixture: ^http.Knowledge_CLI_Fixture
@(thread_local) kt_cli_race: bool

kt_cli_transport :: proc(req: httpc.Request, allocator := context.allocator) -> (httpc.Response, httpc.Error) {
	headers:=make([dynamic]contracts.HTTP_Header,context.temp_allocator)
	for h in req.headers do append(&headers,contracts.HTTP_Header{name=h.name,value=h.value})
	origin: string
	for h in headers do if h.name=="Origin" do origin=h.value
	if origin!="https://hub.example" do return {status=403},.None
	pairs:=make([dynamic]string,context.temp_allocator)
	for q in req.query do append(&pairs,strings.concatenate({q.name,"=",q.value},context.temp_allocator))
	body: string
	if b,ok:=req.body.(httpc.Json_Body); ok do body=string(b.encoded)
	request:=http.Request{method=httpc.method_name(req.method), path=strings.concatenate({"/",strings.join(req.path,"/",context.temp_allocator)},context.temp_allocator),
		query=strings.join(pairs[:],"&",context.temp_allocator),body=body,headers=headers[:],remote_addr="127.0.0.1:4321"}
	if kt_cli_race && req.method==.POST {
		kt_cli_race=false
		// Another request commits precisely between our read and write.
		raced:=http.router_dispatch(&kt_cli_fixture.router,request)
		if raced.status!=200 do return {},.Invalid_Body
	}
	reply:=http.router_dispatch(&kt_cli_fixture.router,request)
	return {status=reply.status,body=transmute([]byte)strings.clone(reply.body,allocator)},.None
}

@(test)
test_ctl_owner_topic_auth_status_and_metadata_preserves_opaque_sections :: proc(t: ^testing.T) {
	context.allocator=context.temp_allocator
	f: http.Knowledge_CLI_Fixture
	http.knowledge_cli_fixture_open(&f,t)
	defer http.knowledge_cli_fixture_close(&f)
	kt_cli_fixture=&f
	defer kt_cli_fixture=nil
	ctl.ctl_hub_send=kt_cli_transport
	defer ctl.ctl_hub_send=nil

	bytes: [32]byte
	bytes[0]=51
	kr,_:=vault.keyring_from_single_key(f.owner,{1,2,3,4,5,6,7,9},1,bytes[:])
	defer vault.keyring_wipe(&kr)
	bytes[0]=52
	missing_epoch,_:=vault.keyring_from_single_key(f.owner,{1,2,3,4,5,6,7,9},2,bytes[:])
	defer vault.keyring_wipe(&missing_epoch)
	hub,ok:=ctl.ctl_topic_hub_make("https://hub.example",f.cookie,f.owner)
	if !testing.expect(t,ok) do return
	denied,_:=ctl.ctl_topic_hub_make("https://hub.example","0123456789012345678901234567890123456789",f.owner)
	_, refusal:=ctl.ctl_hub_topic_run(denied,"list",{},&kr)
	testing.expect(t,strings.contains(refusal,"HTTP 401"),refusal)
	created, create_err:=ctl.ctl_hub_topic_run(hub,"create",{scope="global",key="ops",title="How does it roll out?",content="Known answer"},&kr)
	if !testing.expect(t,create_err=="",create_err) do return
	result: contracts.Topic_Write_Result
	if !testing.expect(t,ctl.ctl_topic_read_body(created,&result) && result.topic_id!="",created) do return
	id:=result.topic_id
	unreadable,_:=topicvault.seal(contracts.Topic_Section{title="Unopened claim",claims={{text="Unavailable epoch"}}},&missing_epoch)
	freshness,_:=topicvault.seal("2090-01-01T00:00:00Z",&kr)
	_, append_err:=ctl.ctl_topic_fetch(hub,{method=.POST,path=ctl.ctl_api("knowledge-topics"),body=httpc.json_body(contracts.Topic_Wire_Write{write={
		action="append",topic_id=id,expected_revision=1,sections={unreadable},freshness=freshness,
	}})})
	if !testing.expect(t,append_err=="",append_err) do return

	// List and show agree after an append even with an unreadable section.
	list,list_err:=ctl.ctl_hub_topic_run(hub,"list",{},&kr)
	page: contracts.Topic_View_Page
	if !testing.expect(t,list_err=="" && json.unmarshal_string(list,&page)==nil && len(page.topics)==1,list_err) do return
	show,show_err:=ctl.ctl_hub_topic_run(hub,"show",{topic_id=id},&kr)
	view: contracts.Topic_View
	if !testing.expect(t,show_err=="" && json.unmarshal_string(show,&view)==nil,show_err) do return
	testing.expect(t,view.unreadable_sections==1 && view.header.last_updated=="2090-01-01T00:00:00Z" && page.topics[0].header.last_updated==view.header.last_updated)
	_, edit_err:=ctl.ctl_hub_topic_run(hub,"edit",{topic_id=id,title="Updated question",verify=true},&kr)
	if !testing.expect(t,edit_err=="",edit_err) do return
	_, pin_err:=ctl.ctl_hub_topic_run(hub,"pin",{topic_id=id,pinned=true},&kr)
	if !testing.expect(t,pin_err=="",pin_err) do return
	read_back,read_err:=ctl.ctl_topic_fetch(hub,{method=.GET,path=ctl.ctl_api("knowledge-topics"),query={{"topic_id",id}}})
	raw: contracts.Topic_Sealed
	if !testing.expect(t,read_err=="" && ctl.ctl_topic_read_body(read_back,&raw),read_err) do return
	if !testing.expect(t,len(raw.sections)==2 && raw.sections[1]==unreadable,"metadata edits preserve unknown ciphertext exactly") do return
	got,opened:=topicvault.open(raw,&kr)
	testing.expect(t,opened && got.header.pinned && got.header.title=="Updated question" && got.header.key=="ops" && got.header.last_verified!="")
	kt_cli_race=true
	_, stale:=ctl.ctl_hub_topic_run(hub,"pin",{topic_id=id},&kr)
	testing.expect(t,strings.contains(stale,"HTTP 409"),stale)
}

@(test)
test_ctl_owner_topic_archive_round_trip_keeps_answer_and_reserves_key :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	f: http.Knowledge_CLI_Fixture
	http.knowledge_cli_fixture_open(&f,t)
	defer http.knowledge_cli_fixture_close(&f)
	kt_cli_fixture = &f
	defer kt_cli_fixture = nil
	ctl.ctl_hub_send = kt_cli_transport
	defer ctl.ctl_hub_send = nil
	key: [32]byte
	key[1] = 57
	kr, _ := vault.keyring_from_single_key(f.owner, {1,2,3,4,5,6,7,9}, 1, key[:])
	defer vault.keyring_wipe(&kr)
	hub, ok := ctl.ctl_topic_hub_make("https://hub.example", f.cookie, f.owner)
	if !testing.expect(t, ok) do return
	create := contracts.Topic_Input{scope="global",key="rotation",title="How to rotate?",content="Run the staged rotation."}
	raw, created := ctl.ctl_hub_topic_run(hub, "create", create, &kr)
	result: contracts.Topic_Write_Result
	if !testing.expect(t, created == "" && ctl.ctl_topic_read_body(raw, &result) && result.topic_id != "", created) do return
	id := result.topic_id
	_, archived := ctl.ctl_hub_topic_run(hub, "archive", {topic_ids={id},reason="Old but useful"}, &kr)
	if !testing.expect(t, archived == "", archived) do return
	hidden, hide_err := ctl.ctl_hub_topic_run(hub, "list", {}, &kr)
	page: contracts.Topic_View_Page
	testing.expect(t, hide_err == "" && json.unmarshal_string(hidden, &page) == nil && len(page.topics) == 0)
	all, list_err := ctl.ctl_hub_topic_run(hub, "list", {include_archived=true}, &kr)
	testing.expect(t, list_err == "" && json.unmarshal_string(all, &page) == nil && len(page.topics) == 1 && page.topics[0].archived)
	_, duplicate := ctl.ctl_hub_topic_run(hub, "create", create, &kr)
	testing.expect(t, strings.contains(duplicate, "HTTP 409"), duplicate)
	_, restored := ctl.ctl_hub_topic_run(hub, "unarchive", {topic_ids={id}}, &kr)
	if !testing.expect(t, restored == "", restored) do return
	shown, show_err := ctl.ctl_hub_topic_run(hub, "show", {topic_id=id}, &kr)
	view: contracts.Topic_View
	if !testing.expect(t, show_err == "" && json.unmarshal_string(shown, &view) == nil, show_err) do return
	testing.expect(t, !view.archived && view.revision == 3 && len(view.sections) == 1 && view.sections[0].claims[0].text == create.content)
}

@(test)
test_ctl_owner_topic_batch_applies_directly_and_reports_stale_entries :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	f: http.Knowledge_CLI_Fixture
	http.knowledge_cli_fixture_open(&f,t)
	defer http.knowledge_cli_fixture_close(&f)
	kt_cli_fixture = &f
	defer kt_cli_fixture = nil
	ctl.ctl_hub_send = kt_cli_transport
	defer ctl.ctl_hub_send = nil
	key: [32]byte
	key[1] = 51
	kr, _ := vault.keyring_from_single_key(f.owner, {1,2,3,4,5,6,7,9}, 1, key[:])
	defer vault.keyring_wipe(&kr)
	hub, ok := ctl.ctl_topic_hub_make("https://hub.example", f.cookie, f.owner)
	if !testing.expect(t, ok) do return
	initial, why := ctl.ctl_hub_topic_run(hub, "create", {scope="global",key="example",title="Initial question?",content="Initial answer"}, &kr)
	created: contracts.Topic_Write_Result
	if !testing.expect(t, why == "" && ctl.ctl_topic_read_body(initial, &created), why) do return
	entries := [2]contracts.Topic_Batch_Entry{
		{action="metadata",topic_id=created.topic_id,expected_revision=1,title="Retitled question?"},
		{action="create",scope="global",key="another",title="Another question?"},
	}
	payload := contracts.Topic_Batch_Input{entries=entries[:],reason="One maintenance pass"}
	raw, failure := ctl.ctl_hub_topic_batch_run(hub, payload, &kr)
	result: contracts.Topic_Batch_Result
	if !testing.expect(t, failure == "" && ctl.ctl_topic_read_body(raw, &result) && len(result.results) == 2 && result.card_id == "", failure) do return
	testing.expect_value(t, result.results[0].revision, 2)
	testing.expect_value(t, result.results[1].revision, 1)
	view_raw, view_failure := ctl.ctl_hub_topic_run(hub, "show", {topic_id=created.topic_id}, &kr)
	view: contracts.Topic_View
	if !testing.expect(t, view_failure == "" && json.unmarshal_string(view_raw, &view) == nil && len(view.sections) == 1, view_failure) do return
	testing.expect_value(t, view.header.title, "Retitled question?")
	testing.expect_value(t, view.sections[0].claims[0].text, "Initial answer")
	entries[1].key = "not-applied"
	_, stale := ctl.ctl_hub_topic_batch_run(hub, payload, &kr)
	testing.expect(t, strings.contains(stale, created.topic_id) && strings.contains(stale, "expected revision 1, current 2"), stale)
	list, list_failure := ctl.ctl_hub_topic_run(hub, "list", {}, &kr)
	page: contracts.Topic_View_Page
	testing.expect(t, list_failure == "" && json.unmarshal_string(list, &page) == nil && len(page.topics) == 2)
}
