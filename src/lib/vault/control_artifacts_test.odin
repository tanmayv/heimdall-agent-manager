#+feature dynamic-literals
package vault

import "core:testing"
import "core:encoding/json"
import "core:strings"

@(test)
test_artifact_browser_native_signed_content_jobs :: proc(t:^testing.T) {
	context.allocator=context.temp_allocator
	v:struct {now_ms:i64,keyring_hex,device_id,bridge_device_id:string,entries:[]struct {job:Control_Job,result:string}}
	if !testing.expect(t,json.unmarshal_string(#load("../../../tests/fixtures/mcp_artifacts_worker_v2.json",string),&v,.JSON,context.temp_allocator)==nil) do return
	bytes:=make([]byte,len(v.keyring_hex)/2,context.temp_allocator);if !testing.expect(t,hex_decode_into(bytes,v.keyring_hex)) do return
	kr,parsed:=keyring_parse(bytes,v.entries[0].job.owner);if !testing.expect(t,parsed) do return
	defer keyring_wipe(&kr)
	for entry in v.entries {
		if !strings.has_prefix(entry.job.tool,"artifacts.") do continue
		for device in ([]string{v.device_id,v.bridge_device_id}) do testing.expect(t,control_job_verify(entry.job,entry.job.owner,entry.job.resource,device,&kr,v.now_ms))
		out,ok:=control_job_transform(entry.job,&kr);if !testing.expect(t,ok) do continue
		if entry.job.operation=="seal_resource" {
			value,_:=json.parse_string(out,parse_integers=true,allocator=context.temp_allocator);obj,_:=value.(json.Object)
			input,_:=json.parse_string(entry.job.payload,parse_integers=true,allocator=context.temp_allocator);original,_:=input.(json.Object)
			for key,text in obj {token,typed:=text.(json.String);plain,status:=open(string(token),&kr,context.temp_allocator);testing.expect(t,typed && status==.Ok && plain==string(original[key].(json.String)))}
		} else {testing.expect(t,!strings.contains(out,"vault:v2:") && !strings.contains(out,"never expose") && strings.contains(out,"artifact://art_a") && strings.contains(out,"worker secret title"))}
	}
	for scope in ([]string{"mcp:chains","mcp:chains mcp:artifacts:read","mcp:chains mcp:tasks:write"}) do testing.expect(t,!control_job_scope_ok(scope,"artifacts.create","seal_resource"))
	testing.expect(t,!control_job_scope_ok("mcp:chains mcp:artifacts:write","artifacts.get","read"))
	for fields in ([]json.Object{json.Object{"path"=json.String("/etc/passwd")},json.Object{"content"=json.String(strings.repeat("x",65537,context.temp_allocator))}}) {_,ok:=control_seal_resource_fields(&kr,"artifacts.create",fields);testing.expect(t,!ok)}
	// artifacts.update seals a new version's content (REQ-ART-P5) but never a bundle.
	_,ok:=control_seal_resource_fields(&kr,"artifacts.update",json.Object{"content_base64"=json.String("UEsDBA==")});testing.expect(t,!ok)
	_,ok=control_record_json(&kr,.Artifact,json.Object{"owner_user_id"=json.String("system"),"read_only"=json.Boolean(true),"content"=json.String("No system exception")});testing.expect(t,!ok)
	_,ok=control_record_json(&kr,.Artifact,json.Object{"owner_user_id"=json.String(keyring_user_id(&kr)),"content_type"=json.String("text/plain"),"content"=json.String(strings.repeat("x",65537,context.temp_allocator))});testing.expect(t,!ok)
}
// REQ-ART-P5: artifacts.update new versions and artifacts.comments.create seal
// only their prose; versions/threads reads open change_summary, quotes and
// nested comment bodies, and nothing else leaves the projection.
@(test)
test_artifact_versions_and_comments_vault_tables :: proc(t:^testing.T) {
	context.allocator=context.temp_allocator
	v:struct {now_ms:i64,keyring_hex,device_id,bridge_device_id:string,entries:[]struct {job:Control_Job,result:string}}
	if !testing.expect(t,json.unmarshal_string(#load("../../../tests/fixtures/mcp_artifacts_worker_v2.json",string),&v,.JSON,context.temp_allocator)==nil) do return
	bytes:=make([]byte,len(v.keyring_hex)/2,context.temp_allocator);if !testing.expect(t,hex_decode_into(bytes,v.keyring_hex)) do return
	kr,parsed:=keyring_parse(bytes,v.entries[0].job.owner);if !testing.expect(t,parsed) do return
	defer keyring_wipe(&kr)
	opened :: proc(t:^testing.T,kr:^Vault_Keyring,out,key,want:string) {
		value,_:=json.parse_string(out,parse_integers=true,allocator=context.temp_allocator);obj,_:=value.(json.Object)
		token,_:=obj[key].(json.String);plain,status:=open(string(token),kr,context.temp_allocator)
		testing.expectf(t,status==.Ok && plain==want,"%s did not round-trip",key)
	}
	// Seal: a new version and a comment.
	out,ok:=control_seal_resource_fields(&kr,"artifacts.update",json.Object{"content"=json.String("v2 body"),"change_summary"=json.String("tighten intro")})
	if testing.expect(t,ok) {opened(t,&kr,out,"content","v2 body");opened(t,&kr,out,"change_summary","tighten intro")}
	out,ok=control_seal_resource_fields(&kr,"artifacts.comments.create",json.Object{"body"=json.String("fix @inst_a"),"text_quote"=json.String("quoted"),"prefix"=json.String("pre"),"suffix"=json.String("suf")})
	if testing.expect(t,ok) {opened(t,&kr,out,"body","fix @inst_a");opened(t,&kr,out,"text_quote","quoted");opened(t,&kr,out,"suffix","suf")}
	refused:=[]struct {tool:string,fields:json.Object}{
		{"artifacts.update",json.Object{"change_summary"=json.String(strings.repeat("s",CONTROL_ARTIFACT_CHANGE_SUMMARY_MAX+1,context.temp_allocator))}},
		{"artifacts.comments.create",json.Object{"body"=json.String("ok"),"text_quote"=json.String("   ")}},
		{"artifacts.comments.create",json.Object{"body"=json.String("ok"),"prefix"=json.String(strings.repeat("p",CONTROL_ARTIFACT_QUOTE_MAX+1,context.temp_allocator))}},
		{"artifacts.comments.create",json.Object{"body"=json.String(strings.repeat("b",CONTROL_ARTIFACT_COMMENT_BODY_MAX+1,context.temp_allocator))}},
		{"artifacts.comments.create",json.Object{"body"=json.String("ok"),"name"=json.String("not a comment field")}},
		{"artifacts.comments.create",json.Object{"body"=json.String(" ")}},
	}
	for r in refused {_,refused_ok:=control_seal_resource_fields(&kr,r.tool,r.fields);testing.expectf(t,!refused_ok,"%s sealed a refused field set",r.tool)}
	// Reads: open the sealed prose, keep plaintext structure, drop unknown keys.
	owner:=json.String(keyring_user_id(&kr))
	seal :: proc(kr:^Vault_Keyring,text:string)->json.String {token,_:=seal_string(text,kr,context.temp_allocator);return json.String(token)}
	version,vok:=control_record_json(&kr,.Artifact_Version,json.Object{"owner_user_id"=owner,"artifact_id"=json.String("art_a"),"version_no"=json.Integer(2),"change_summary"=seal(&kr,"tighten intro"),"content"=json.String("never projected")})
	if testing.expect(t,vok) {testing.expect(t,strings.contains(version,`"change_summary":"tighten intro"`) && strings.contains(version,`"version_no":2`) && !strings.contains(version,"never projected"))}
	comment:=json.Object{"owner_user_id"=owner,"comment_id"=json.String("acmt_1"),"body"=seal(&kr,"please fix"),"mentions"=json.Array{json.Object{"kind"=json.String("instance"),"id"=json.String("inst_a")}}}
	thread:=json.Object{"owner_user_id"=owner,"thread_id"=json.String("ath_1"),"anchor_kind"=json.String("text"),"anchor"=json.Object{"line_start"=json.Integer(3)},"text_quote"=seal(&kr,"the quote"),"comments"=json.Array{comment}}
	text,tok:=control_record_json(&kr,.Artifact_Thread,thread)
	if testing.expect(t,tok) {testing.expect(t,strings.contains(text,`"text_quote":"the quote"`) && strings.contains(text,`"body":"please fix"`) && strings.contains(text,`"line_start":3`) && strings.contains(text,`"id":"inst_a"`) && !strings.contains(text,"vault:v2:"))}
	// A nested comment of another owner, or malformed mentions, fail closed.
	other_owner:=json.Object{"owner_user_id"=json.String("someone_else"),"body"=seal(&kr,"x")}
	_,ok=control_record_json(&kr,.Artifact_Thread,json.Object{"owner_user_id"=owner,"comments"=json.Array{other_owner}});testing.expect(t,!ok)
	bad_mentions:=json.Object{"owner_user_id"=owner,"body"=seal(&kr,"x"),"mentions"=json.Array{json.String("inst_a")}}
	_,ok=control_record_json(&kr,.Artifact_Thread,json.Object{"owner_user_id"=owner,"comments"=json.Array{bad_mentions}});testing.expect(t,!ok)
	_,ok=control_record_json(&kr,.Artifact_Thread,json.Object{"owner_user_id"=owner,"anchor"=json.String("not an object")});testing.expect(t,!ok)
	// Scope rows and catalog kinds.
	testing.expect(t,control_job_scope_ok("mcp:chains mcp:artifacts:read","artifacts.versions","read"))
	testing.expect(t,control_job_scope_ok("mcp:chains mcp:artifacts:read","artifacts.comments.list","read"))
	testing.expect(t,!control_job_scope_ok("mcp:chains mcp:artifacts:read","artifacts.comments.create","seal_resource"))
	testing.expect(t,control_job_scope_ok("mcp:chains mcp:artifacts:write","artifacts.comments.create","seal_resource"))
	testing.expect(t,!control_job_scope_ok("mcp:chains mcp:artifacts:write","artifacts.comments.resolve","seal_resource"))
	testing.expect_value(t,control_catalog_tool_kind("artifacts.versions"),"artifact_version")
	testing.expect_value(t,control_catalog_tool_kind("artifacts.comments.list"),"artifact_thread")
	kind,known:=control_catalog_kind("artifact_thread");testing.expect(t,known && kind==.Artifact_Thread)
}
// Artifact jobs (html-bundle capable) may carry a deadline up to 20 s out; every
// other job keeps the 5 s window.
@(test)
test_control_job_deadline_window_is_per_job_kind :: proc(t:^testing.T) {
	context.allocator=context.temp_allocator
	testing.expect_value(t,control_job_deadline_max_ms("seal_resource","artifacts.create"),i64(CONTROL_JOB_ARTIFACT_DEADLINE_MAX_MS))
	testing.expect_value(t,control_job_deadline_max_ms("read","artifacts.get"),i64(CONTROL_JOB_ARTIFACT_DEADLINE_MAX_MS))
	testing.expect_value(t,control_job_deadline_max_ms("read","artifacts.list"),i64(CONTROL_JOB_DEADLINE_MAX_MS))
	testing.expect_value(t,control_job_deadline_max_ms("seal_resource","memories.create"),i64(CONTROL_JOB_DEADLINE_MAX_MS))
	testing.expect_value(t,control_job_deadline_max_ms("read","chains.get"),i64(CONTROL_JOB_DEADLINE_MAX_MS))
	v:struct {now_ms:i64,keyring_hex,device_id,bridge_device_id:string,entries:[]struct {job:Control_Job,result:string}}
	if !testing.expect(t,json.unmarshal_string(#load("../../../tests/fixtures/mcp_artifacts_worker_v2.json",string),&v,.JSON,context.temp_allocator)==nil) do return
	bytes:=make([]byte,len(v.keyring_hex)/2,context.temp_allocator);if !testing.expect(t,hex_decode_into(bytes,v.keyring_hex)) do return
	kr,parsed:=keyring_parse(bytes,v.entries[0].job.owner);if !testing.expect(t,parsed) do return
	defer keyring_wipe(&kr)
	checked:=0
	for entry in v.entries {
		job:=entry.job
		long:=control_job_deadline_max_ms(job.operation,job.tool)==CONTROL_JOB_ARTIFACT_DEADLINE_MAX_MS
		// Deadline 6 s out: allowed only for artifact bundle-capable jobs.
		testing.expectf(t,control_job_verify(job,job.owner,job.resource,v.device_id,&kr,job.deadline_ms-6000)==long,"%s %s at -6s",job.operation,job.tool)
		if long {
			testing.expect(t,control_job_verify(job,job.owner,job.resource,v.device_id,&kr,job.deadline_ms-CONTROL_JOB_ARTIFACT_DEADLINE_MAX_MS))
			testing.expect(t,!control_job_verify(job,job.owner,job.resource,v.device_id,&kr,job.deadline_ms-CONTROL_JOB_ARTIFACT_DEADLINE_MAX_MS-1))
			checked+=1
		}
	}
	testing.expect(t,checked>0)
}

// Opened prose may mention the bare "vault:v2:" prefix (a report about vault
// bugs does); a complete token, or a damaged stored envelope, still fails closed.
@(test)
test_artifact_text_may_mention_the_vault_prefix :: proc(t:^testing.T) {
	context.allocator=context.temp_allocator
	v:struct {keyring_hex:string,entries:[]struct {job:Control_Job}}
	if !testing.expect(t,json.unmarshal_string(#load("../../../tests/fixtures/mcp_artifacts_worker_v2.json",string),&v,.JSON,context.temp_allocator)==nil) do return
	bytes:=make([]byte,len(v.keyring_hex)/2,context.temp_allocator);if !testing.expect(t,hex_decode_into(bytes,v.keyring_hex)) do return
	kr,parsed:=keyring_parse(bytes,v.entries[0].job.owner);if !testing.expect(t,parsed) do return
	defer keyring_wipe(&kr)
	read :: proc(kr:^Vault_Keyring,content:string)->(string,bool) {
		return control_record_json(kr,.Artifact,json.Object{"owner_user_id"=json.String(keyring_user_id(kr)),"content_type"=json.String("text/markdown"),"content"=json.String(content)})
	}
	seal :: proc(kr:^Vault_Keyring,text:string)->string {token,_:=seal_string(text,kr,context.temp_allocator);return token}
	for prose in ([]string{"names show as vault:v2: here","names show as `vault:v2:...`","vault:v2:<vault_id>:e<epoch>:<b64>"}) {
		out,ok:=read(&kr,seal(&kr,prose))
		testing.expectf(t,ok && strings.contains(out,"vault:v2:"),"%s: %s",prose,out)
	}
	token:=seal(&kr,"never expose")
	for bad in ([]string{seal(&kr,token),token[:len(token)-8],"vault:v2:broken"}) {_,ok:=read(&kr,bad);testing.expectf(t,!ok,"%s",bad)}
}
