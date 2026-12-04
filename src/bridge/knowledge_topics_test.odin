package main

import "core:encoding/json"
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
			row,opened:=topicvault.open({topic_id="ktop_fixture",header=write.header,sections=write.sections},&test_key)
			if !opened || row.header.key!="my-key" || row.header.title!="Secret question?" ||
			   row.header.last_updated=="" || write.project_id!="proj_fixture" || len(row.sections)>1 { return {},.Invalid_Body }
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
	probe :: proc(req: httpc.Request) -> (httpc.Response,httpc.Error) {
		if req.method != .GET do return {},.Invalid_Body
		kr:=kt_bridge_test_key()
		defer vault.keyring_wipe(&kr)
		header,ok:=topicvault.seal(contracts.Topic_Header{key="same",title="Already answered?"},&kr)
		if !ok do return {},.Invalid_Body
		page:=struct {data: contracts.Topic_Page}{data={topics={{topic_id="ktop_same",header=header}}}}
		body,enc_err:=json.marshal(page)
		if enc_err!=nil do return {},.Invalid_Body
		return {status=200,body=body},.None
	}
	kr:=kt_bridge_test_key()
	defer vault.keyring_wipe(&kr)
	result:=bridge_topic_rpc_with_key("req_topic","agent.topic.create",`{"key":"same","title":"New title?","scope":"global"}`,{instance_token="fixture"},probe,&kr)
	defer delete(result)
	testing.expect(t,strings.contains(result,"already has a topic with that key"),result)
}
