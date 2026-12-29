#+feature dynamic-literals
package mcp

import "core:encoding/json"
import domain "odin_test:hub/domain"
import vault "odin_test:lib/vault"

// Stored (sealed) bytes, which bound the plaintext. A page stays under the MCP
// result budget (U5, REQ-NMU-7): a longer comment is listed with body_error
// comment_too_large and its body_bytes, and the page ends early with a cursor.
// Such a comment is read alone, in parts (control_comment_read below).
CONTROL_COMMENT_MAX_BYTES :: 64*1024
CONTROL_COMMENT_PAGE_BYTES :: 64*1024
#assert(CONTROL_COMMENT_MAX_BYTES<=CONTROL_COMMENT_PAGE_BYTES)
#assert(CONTROL_COMMENT_PAGE_BYTES<MCP_RESULT_BUDGET_BYTES)
// A comment too large for a page is read alone, in parts (tasks.get comment_id +
// body_offset, comment_chunks.odin), up to this many stored bytes: twice the
// 256 KiB single-comment limit MCP had before U5. The whole sealed body goes to
// the decrypting party in one job, as today; only its verified plaintext is cut.
// Even if every plaintext byte were escaped sixfold, the reply stays under the
// device reply limit.
// Cost: every part decrypts the whole comment, so a full read is
// ceil(plaintext/48 KiB) jobs, quadratic in the size (a 512 KiB stored comment
// is about 9-11 jobs and ~5 MiB decrypted). Acceptable at this limit; do not
// raise it without revisiting that (for example a per-read plaintext cache or a
// chunked seal format).
CONTROL_COMMENT_READ_MAX_BYTES :: 512*1024
#assert(CONTROL_COMMENT_READ_MAX_BYTES>=256*1024)
#assert(CONTROL_COMMENT_READ_MAX_BYTES*6+64*1024<=vault.CONTROL_JOB_PAYLOAD_MAX)
CONTROL_COMMENT_NOT_FOUND :: "not_found: check comment_id with tasks.get include_comments"

// The one comment a chunked read names, bound to the owner and the exact
// chain/task pair. A body over CONTROL_COMMENT_READ_MAX_BYTES stored is not read
// and comes back as comment_too_large with its body_bytes.
control_comment_read :: proc(s:^Control_Service,owner:string,args:Control_Arguments)->(json.Object,string) {
	if s.chains.repo.read_comment==nil do return nil,"request_failed"
	item,found,err:=s.chains.repo.read_comment(s.chains.repo.ctx,domain.Task_ID(args.task_id),domain.User_ID(owner),args.comment_id,CONTROL_COMMENT_READ_MAX_BYTES)
	if err.code!=.None do return nil,"request_failed"
	if !found do return nil,CONTROL_COMMENT_NOT_FOUND
	c:=item.comment
	if string(c.owner_user_id)!=owner || string(c.chain_id)!=args.chain_id || string(c.task_id)!=args.task_id || c.comment_id!=args.comment_id do return nil,"request_failed"
	row:=control_comment(c)
	if item.body_bytes>CONTROL_COMMENT_READ_MAX_BYTES {delete_key(&row,"body");row["body_error"]=json.String("comment_too_large");row["body_bytes"]=json.Integer(item.body_bytes)}
	return row,""
}
control_comment :: proc(c:domain.Task_Comment)->json.Object {
	kind:="agent" if c.author_agent_instance_id!="" else "user"
	if c.delegated_client_id!="" do kind="external_agent" if c.author_agent_instance_id!="" else "delegated_user"
	return json.Object{"owner_user_id"=json.String(c.owner_user_id),"comment_id"=json.String(c.comment_id),"chain_id"=json.String(c.chain_id),"task_id"=json.String(c.task_id),"body"=json.String(c.body),"created_at"=json.String(c.created_at),"author_kind"=json.String(kind),"author_user_id"=json.String(c.owner_user_id),"author_agent_instance_id"=json.String(c.author_agent_instance_id),"delegated_client_id"=json.String(c.delegated_client_id),"delegated_grant_id"=json.String(c.delegated_grant_id)}
}
control_comment_page :: proc(s:^Control_Service,owner:string,args:Control_Arguments)->([]json.Object,string,string) {
	cursor,valid:=task_cursor(owner,"comments",args,args.comment_cursor)
	if !valid do return nil,"","invalid_arguments: comment_cursor is invalid"
	limit:=args.comment_limit;if limit==0 do limit=50
	if s.chains.repo.list_comments_page==nil do return nil,"","request_failed"
	rows,err:=s.chains.repo.list_comments_page(s.chains.repo.ctx,domain.Task_ID(args.task_id),domain.User_ID(owner),cursor.created_at,cursor.id,limit+1,CONTROL_COMMENT_MAX_BYTES,CONTROL_COMMENT_PAGE_BYTES)
	if err.code!=.None do return nil,"","request_failed"
	out:=make([dynamic]json.Object,context.temp_allocator)
	bytes:=0;next:string
	for item,i in rows {
		if i>=limit {break}
		c:=item.comment
		if item.body_bytes<=CONTROL_COMMENT_MAX_BYTES && bytes+item.body_bytes>CONTROL_COMMENT_PAGE_BYTES do break
		if string(c.owner_user_id)!=owner || string(c.chain_id)!=args.chain_id || string(c.task_id)!=args.task_id do return nil,"","request_failed"
		row:=control_comment(c)
		if item.body_bytes>CONTROL_COMMENT_MAX_BYTES {delete_key(&row,"body");row["body_error"]=json.String("comment_too_large");row["body_bytes"]=json.Integer(item.body_bytes)} else {bytes+=item.body_bytes}
		append(&out,row)
		next=task_cursor_encode(cursor,c.created_at,c.comment_id)
	}
	if len(out)==len(rows) do next=""
	return out[:],next,""
}
