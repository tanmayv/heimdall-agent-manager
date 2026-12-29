package mcp

import "core:encoding/json"
import "core:strings"
import "core:testing"
import domain "odin_test:hub/domain"
import vault "odin_test:lib/vault"

// REQ-NMU-5/6: every failure class has its own code and one plain next step.
@(test)
test_nmu5_each_device_failure_class_has_its_own_code_and_next_step :: proc(t:^testing.T) {
	context.allocator=context.temp_allocator
	sent:Bridge_Route
	testing.expect(t,bridge_route_add(&sent,"brg_a"))
	refused:=sent;refused.refused,refused.refusal=true,.Vault_Locked
	listed:Bridge_Route;listed.reason=.List_Failed
	none:Bridge_Route
	cases:=[]struct {route:^Bridge_Route,hint:string,browser:bool,want:string}{
		{&sent,"",false,MCP_DEVICE_TIMEOUT},
		{&sent,"",true,MCP_DEVICE_TIMEOUT},
		{&refused,"",false,MCP_BRIDGE_REFUSED_TEXT[.Vault_Locked]},
		{&none,"",true,MCP_DEVICE_TIMEOUT_BROWSER},
		{&none,"",false,MCP_NO_ELIGIBLE_DEVICE},
		{nil,"",false,MCP_NO_ELIGIBLE_DEVICE},
		{&listed,"",false,"decryption_unavailable"},
		// The cloud bridge's hint keeps its F3 meaning and wins.
		{&refused,"your cloud bridge is starting; retry in a few seconds",false,"decryption_unavailable: your cloud bridge is starting; retry in a few seconds"},
	}
	for c in cases do testing.expect_value(t,device_failure_error(c.route,c.hint,c.browser),c.want)
	testing.expect_value(t,device_begin_error(.Owner_Limit),MCP_OWNER_JOB_LIMIT)
	testing.expect_value(t,device_begin_error(.Hub_Full),MCP_HUB_JOB_LIMIT)
	// Distinct codes, each "<code>: <reason>; <one step>" and never bare.
	seen:=make(map[string]bool)
	texts:=make([dynamic]string)
	append(&texts,MCP_DEVICE_TIMEOUT,MCP_NO_ELIGIBLE_DEVICE,MCP_OWNER_JOB_LIMIT,MCP_HUB_JOB_LIMIT)
	for text in MCP_BRIDGE_REFUSED_TEXT do append(&texts,text)
	for text in texts {
		code:=text[:strings.index(text,": ")]
		testing.expectf(t,!seen[code],"code %s used twice",code);seen[code]=true
		testing.expectf(t,code!="decryption_unavailable" && strings.count(text,"; ")==1 && device_error_message(text)!="","%s",text)
	}
	for word,reason in vault.CONTROL_REFUSAL_REASON_TEXT do testing.expect(t,strings.has_prefix(MCP_BRIDGE_REFUSED_TEXT[reason],strings.concatenate({"bridge_refused:",word,": "})),word)
	testing.expect(t,device_error_timed_out(MCP_DEVICE_TIMEOUT) && device_error_timed_out(MCP_DEVICE_TIMEOUT_BROWSER) && device_error_timed_out(MCP_BRIDGE_REFUSED_TEXT[.Deadline_Passed]))
	testing.expect(t,!device_error_timed_out(MCP_BRIDGE_REFUSED_TEXT[.Not_Verified]) && !device_error_timed_out(MCP_NO_ELIGIBLE_DEVICE))
}

// REQ-NMU-5: the per-owner cap says owner_job_limit (incident U1: a 5th parallel
// call got a bare decryption_unavailable), and a verified refusal is kept for the
// request after the bridge's claim is released.
@(test)
test_nmu5_owner_job_limit_and_refusal_survive_the_unclaim :: proc(t:^testing.T) {
	context.allocator=context.temp_allocator
	b:Worker_Broker
	ids:[WORKER_OWNER_JOB_MAX+1]string
	for i in 0..<WORKER_OWNER_JOB_MAX {
		ids[i]=strings.concatenate({"req_",string([]u8{'a'+u8(i)})})
		testing.expect_value(t,worker_begin_status(&b,{owner="alice",request_id=ids[i],generation="gen",deadline_ms=1000}),Worker_Begin_Status.Ok)
	}
	testing.expect_value(t,worker_begin_status(&b,{owner="alice",request_id="req_over",generation="gen",deadline_ms=1000}),Worker_Begin_Status.Owner_Limit)
	testing.expect_value(t,worker_begin_status(&b,{owner="bob",request_id="req_bob",generation="gen",deadline_ms=1000}),Worker_Begin_Status.Ok)
	for i in 0..<WORKER_OWNER_JOB_MAX do worker_end(&b,ids[i],"gen")
	worker_end(&b,"req_bob","gen")

	testing.expect(t,worker_begin(&b,{owner="alice",request_id="req_r",generation="gen_r",deadline_ms=1000}))
	// Not assigned yet, another device, another connection, expired: not recorded.
	testing.expect(t,!worker_refuse(&b,"alice","dev_b","req_r","gen_r",1000,.Vault_Locked,1,connection_generation=3))
	testing.expect(t,worker_assign(&b,"req_r","gen_r","dev_b",3))
	testing.expect(t,!worker_refuse(&b,"alice","dev_other","req_r","gen_r",1000,.Vault_Locked,1,connection_generation=3))
	testing.expect(t,!worker_refuse(&b,"alice","dev_b","req_r","gen_r",1000,.Vault_Locked,1,connection_generation=2))
	testing.expect(t,!worker_refuse(&b,"alice","dev_b","req_r","gen_r",999,.Vault_Locked,1,connection_generation=3))
	testing.expect(t,!worker_refuse(&b,"alice","dev_b","req_r","gen_r",1000,.Vault_Locked,1000,connection_generation=3))
	_,early:=worker_refused(&b,"req_r","gen_r");testing.expect(t,!early)
	testing.expect(t,worker_refuse(&b,"alice","dev_b","req_r","gen_r",1000,.Vault_Locked,1,connection_generation=3))
	worker_unclaim(&b,"req_r","gen_r","dev_b",5)
	reason,kept:=worker_refused(&b,"req_r","gen_r")
	testing.expect(t,kept && reason==.Vault_Locked)
	worker_end(&b,"req_r","gen_r")
	_,gone:=worker_refused(&b,"req_r","gen_r");testing.expect(t,!gone)
}

// U4 (REQ-NMU-6): bridges.list keeps its hub-public fields when the device
// transform fails; a sealed label is left out and flagged, and nothing sealed remains.
@(test)
test_nmu6_bridges_list_without_decryption_keeps_public_fields_and_flags_sealed_labels :: proc(t:^testing.T) {
	context.allocator=context.temp_allocator
	fixture:=#load("../../../../tests/fixtures/mcp_catalog_worker_v2.json",string)
	start,end:=vault.next_token(fixture,0)
	if !testing.expect(t,start>=0) do return
	sealed:=fixture[start:end]
	rows:=[]json.Object{
		catalog_bridge_record(domain.Bridge{owner_user_id="usr_a",bridge_id="brg_sealed",label=sealed,status=.Online,machine_os="darwin",machine_arch="arm64",version="0.5.175",created_at="2026-12-01T00:00:00Z",last_seen_at="2026-12-28T19:15:11Z"}),
		catalog_bridge_record(domain.Bridge{owner_user_id="usr_a",bridge_id="brg_plain",label="Desk",status=.Offline,plan_disabled_at="x",version="0.5.170"}),
	}
	text,ok:=catalog_bridges_public(Control_Data{records_kind="bridge",records=rows,next_cursor="cur_next"},MCP_DEVICE_TIMEOUT)
	if !testing.expect(t,ok) do return
	testing.expect(t,!vault.contains_token(text) && !strings.contains(text,"vault:v2:"),text)
	out:struct {records_kind,next_cursor,warning:string,records:[]json.Object}
	if !testing.expect(t,json.unmarshal_string(text,&out)==nil) do return
	testing.expect(t,out.records_kind=="bridge" && out.next_cursor=="cur_next" && len(out.records)==2)
	testing.expect(t,strings.contains(out.warning,"labels could not be decrypted") && strings.contains(out.warning,MCP_DEVICE_TIMEOUT),out.warning)
	first:=out.records[0]
	_,has_label:=first["label"]
	testing.expect(t,!has_label && first["label_sealed"].(json.Boolean)==true)
	for key in ([]string{"bridge_id","status","version","machine_os","machine_arch","plan_disabled","enrollment_pending","eligible","created_at","last_seen_at"}) {_,present:=first[key];testing.expect(t,present,key)}
	testing.expect(t,first["bridge_id"].(json.String)=="brg_sealed" && first["status"].(json.String)=="online" && first["last_seen_at"].(json.String)=="2026-12-28T19:15:11Z")
	// A plaintext label is already public and stays.
	second:=out.records[1]
	_,second_sealed:=second["label_sealed"]
	testing.expect(t,second["label"].(json.String)=="Desk" && !second_sealed && second["plan_disabled"].(json.Boolean)==true)
	_,other:=catalog_bridges_public(Control_Data{records_kind="agent"},MCP_DEVICE_TIMEOUT)
	testing.expect(t,!other)
}
