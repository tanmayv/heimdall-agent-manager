package vault

import "core:encoding/json"
import "core:strings"
import "core:testing"

// P2a-2: a chunked tasks.get comment read sends the decrypting device a payload
// with only comments (no tasks). The unchanged device transform must open the
// whole sealed body (well over a page's 64 KiB) and relay the comment-only shape.
@(test)
test_p2a2_device_transform_opens_a_comment_only_tasks_get_payload :: proc(t:^testing.T) {
	context.allocator=context.temp_allocator
	v:struct {keyring_hex:string,job:Control_Job}
	testing.expect(t,json.unmarshal_string(#load("../../../tests/fixtures/mcp_worker_v2.json",string),&v,.JSON,context.temp_allocator)==nil)
	raw:=make([]byte,len(v.keyring_hex)/2,context.temp_allocator)
	testing.expect(t,hex_decode_into(raw,v.keyring_hex))
	kr,parsed:=keyring_parse(raw,v.job.owner)
	defer keyring_wipe(&kr)
	if !testing.expect(t,parsed) do return
	b:=strings.builder_make(context.temp_allocator)
	for strings.builder_len(b)<300*1024 do strings.write_string(&b,"handoff é€😀 line\n")
	plain:=strings.to_string(b)
	sealed,sealed_ok:=seal_string(plain,&kr,context.temp_allocator)
	if !testing.expect(t,sealed_ok && len(sealed)>256*1024) do return
	Row :: struct {owner_user_id,comment_id,chain_id,task_id,body,created_at,author_kind:string}
	Big :: struct {owner_user_id,comment_id,body_error:string,body_bytes:int}
	payload,_:=json.marshal(struct {comments:[]Row}{{{v.job.owner,"cmt_big","chain_a","task_a",sealed,"2026-12-29T00:00:00Z","agent"}}},allocator=context.temp_allocator)
	job:=Control_Job{operation="read",tool="tasks.get",payload=string(payload)}
	result,opened:=control_job_transform(job,&kr)
	if !testing.expect(t,opened) do return
	testing.expect(t,!strings.contains(result,"vault:v2:") && !strings.contains(result,`"tasks"`))
	value,err:=json.parse_string(result,parse_integers=true,allocator=context.temp_allocator)
	root,typed:=value.(json.Object)
	if !testing.expect(t,err==nil && typed) do return
	comments:=root["comments"].(json.Array)
	testing.expect_value(t,len(comments),1)
	row:=comments[0].(json.Object)
	testing.expect(t,row["comment_id"].(json.String)=="cmt_big" && row["body"].(json.String)==json.String(plain))
	// An over-limit row (no body) passes through with its metadata.
	over,_:=json.marshal(struct {comments:[]Big}{{{v.job.owner,"cmt_over","comment_too_large",600000}}},allocator=context.temp_allocator)
	result,opened=control_job_transform({operation="read",tool="tasks.get",payload=string(over)},&kr)
	testing.expect(t,opened && strings.contains(result,`"body_error":"comment_too_large"`) && strings.contains(result,`"body_bytes":600000`) && !strings.contains(result,`"body":`))
}
