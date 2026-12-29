package mcp

import "core:crypto"
import "core:encoding/json"
import "core:strings"
import "core:unicode/utf8"
import vault "odin_test:lib/vault"

// Chunked comment reads (P2a-2). U5 keeps a comment over CONTROL_COMMENT_MAX_BYTES
// stored out of the tasks.get comment page (body_error comment_too_large). It
// stays readable: tasks.get with its comment_id returns that comment alone and
// body_offset picks the part. The decrypting party (device or hosted) opens the
// whole sealed body exactly as for a page; the Hub cuts only the plaintext it has
// verified and already relays, so no new party sees plaintext and no client ever
// sees partial ciphertext.
//
// A chunk is at most MCP_COMMENT_CHUNK_BYTES of plaintext and also at most that
// many bytes once JSON-escaped, so a chunk reply always fits the result budget.
// It never splits a UTF-8 sequence. Offsets are byte offsets into the plaintext.
MCP_COMMENT_CHUNK_BYTES :: 48*1024
#assert(MCP_COMMENT_CHUNK_BYTES+16*1024<=MCP_RESULT_BUDGET_BYTES)
MCP_COMMENT_CHUNK_HINT :: "too large for a comment page: read it in parts with tasks.get chain_id, task_id, this comment_id and body_offset 0, then pass each body_next_offset as body_offset until body_complete is true"
MCP_COMMENT_OVER_LIMIT_HINT :: "over the 512 KiB (stored) MCP comment read limit: read it in the Ninjy app or with ham-ctl"
#assert(CONTROL_COMMENT_READ_MAX_BYTES==512*1024)
MCP_BODY_OFFSET_INVALID :: "invalid_arguments: body_offset is invalid: pass 0 or a body_next_offset from the previous part"

// The JSON-escaped size of s, without its quotes, as json.marshal writes it.
@(private="file")
escaped_len :: proc(s:string)->int {
	encoded,err:=json.marshal(json.String(s),allocator=context.temp_allocator)
	defer if len(encoded)>0 do crypto.zero_explicit(raw_data(encoded),len(encoded))
	if err!=nil do return max(int)
	return len(encoded)-2
}

// The next chunk of rest: the longest UTF-8-safe prefix of at most
// MCP_COMMENT_CHUNK_BYTES that is also at most that many bytes escaped. Never
// empty when rest is not: one code point escapes to at most 12 bytes.
comment_chunk :: proc(rest:string)->string {
	cut:=text_prefix(rest,MCP_COMMENT_CHUNK_BYTES)
	for len(cut)>0 {
		n:=escaped_len(cut)
		if n<=MCP_COMMENT_CHUNK_BYTES do return cut
		// Shrink by the share that is over, and always by at least one byte.
		target:=min(len(cut)-1,int(i64(len(cut))*i64(MCP_COMMENT_CHUNK_BYTES)/i64(n)))
		next:=text_prefix(cut,target)
		if len(next)==0 {
			// Unreachable with a 48 KiB chunk; keep one code point so reads advance.
			_,width:=utf8.decode_rune_in_string(cut)
			return cut[:max(width,1)]
		}
		cut=next
	}
	return cut
}

// A fresh shallow copy of a parsed object (never mutate the parsed tree).
@(private="file")
object_copy :: proc(src:json.Object,extra:int)->json.Object {
	out:=make(json.Object,len(src)+extra,context.temp_allocator)
	for key,value in src do out[key]=value
	return out
}

@(private="file")
marshal_comments :: proc(rows:json.Array)->(string,bool) {
	encoded,err:=json.marshal(struct {comments:json.Array}{rows},allocator=context.temp_allocator)
	if err!=nil {if len(encoded)>0 do crypto.zero_explicit(raw_data(encoded),len(encoded));return "",false}
	return string(encoded),true
}

// Shapes a verified tasks.get comment_id reply (one comment, full plaintext) into
// the part that starts at offset. code is "" on success, MCP_BODY_OFFSET_INVALID
// for an offset past the end or inside a UTF-8 sequence, or
// decryption_unavailable when the reply is not the one comment asked for.
// The returned text is a new buffer the caller must wipe.
control_shape_comment_chunk :: proc(response,comment_id:string,offset:int)->(string,string) {
	value,err:=json.parse_string(response,parse_integers=true,allocator=context.temp_allocator)
	defer vault.control_wipe_value(value)
	root,object:=value.(json.Object)
	if err!=nil || !object do return "","decryption_unavailable"
	comments,typed:=root["comments"].(json.Array)
	if !typed || len(comments)!=1 do return "","decryption_unavailable"
	parsed,row_typed:=comments[0].(json.Object)
	if !row_typed do return "","decryption_unavailable"
	if id,id_typed:=parsed["comment_id"].(json.String);!id_typed || string(id)!=comment_id do return "","decryption_unavailable"
	if _,too_large:=parsed["body_error"];too_large {
		// Over the read limit: nothing to cut; say where it can be read, the same
		// way a page does.
		if offset!=0 do return "",MCP_BODY_OFFSET_INVALID
		size,_:=parsed["body_bytes"].(json.Integer)
		out,ok:=splice_comment_hints(response,[]Comment_Body_Hint{{comment_id,comment_body_hint(int(size))}},false)
		return out,"" if ok else "request_failed"
	}
	row:=object_copy(parsed,6)
	rows:=make(json.Array,1,context.temp_allocator)
	body,body_typed:=parsed["body"].(json.String)
	if !body_typed do return "","decryption_unavailable"
	total:=len(body)
	if offset<0 || offset>total || offset<total && (body[offset]&0xC0)==0x80 do return "",MCP_BODY_OFFSET_INVALID
	chunk:=comment_chunk(string(body)[offset:])
	next:=offset+len(chunk)
	row["body"]=json.String(chunk)
	row["body_offset"]=json.Integer(offset)
	row["body_total_bytes"]=json.Integer(total)
	row["body_complete"]=json.Boolean(next==total)
	if next<total do row["body_next_offset"]=json.Integer(next)
	rows[0]=row
	out,ok:=marshal_comments(rows)
	return out,"" if ok else "request_failed"
}

// One entry of comment_body_hints: how to read a comment_too_large row.
Comment_Body_Hint :: struct {comment_id,body_hint:string}

// The hint for a comment_too_large row of body_bytes stored bytes.
@(private="file")
comment_body_hint :: proc(body_bytes:int)->string {
	return MCP_COMMENT_CHUNK_HINT if body_bytes<=CONTROL_COMMENT_READ_MAX_BYTES else MCP_COMMENT_OVER_LIMIT_HINT
}

// Adds "comment_body_hints":[…] to a verified reply object WITHOUT re-encoding
// the rest of it. Decrypting parties encode differently (the browser worker's
// JSON.stringify keeps raw UTF-8; Odin escapes non-ASCII up to sixfold), so
// re-marshalling a page could push one that fit the budget over it. The hints
// hold only ids and fixed ASCII text, so the reply grows by their size alone.
// The text is a new buffer the caller must wipe.
@(private="file")
splice_comment_hints :: proc(response:string,hints:[]Comment_Body_Hint,root_empty:bool)->(string,bool) {
	trimmed:=strings.trim_right_space(response)
	if len(trimmed)<2 || trimmed[len(trimmed)-1]!='}' do return "",false
	encoded,err:=json.marshal(hints,allocator=context.temp_allocator)
	if err!=nil do return "",false
	sep:="" if root_empty else ","
	return strings.concatenate({trimmed[:len(trimmed)-1],sep,`"comment_body_hints":`,string(encoded),"}"},context.temp_allocator),true
}

// A verified tasks.get page whose oversized comments (body_error
// comment_too_large) gets comment_body_hints naming how to read each: in parts
// when it is within CONTROL_COMMENT_READ_MAX_BYTES stored, else outside MCP. The
// hints are added here, after verification, because decrypting parties relay
// only the fields they know; control_result_ok refuses any other top-level key,
// so a reply can never carry its own comment_body_hints.
// allocated=true means the text is a new buffer to wipe.
control_hint_oversized_comments :: proc(response:string)->(out:string,allocated,ok:bool) {
	if !strings.contains(response,"comment_too_large") do return response,false,true
	value,err:=json.parse_string(response,parse_integers=true,allocator=context.temp_allocator)
	defer vault.control_wipe_value(value)
	parsed,object:=value.(json.Object)
	if err!=nil || !object do return "",false,false
	source,typed:=parsed["comments"].(json.Array)
	if !typed do return response,false,true
	hints:=make([dynamic]Comment_Body_Hint,context.temp_allocator)
	for item in source {
		row,row_typed:=item.(json.Object)
		if !row_typed do continue
		if code,coded:=row["body_error"].(json.String);!coded || string(code)!="comment_too_large" do continue
		id,id_typed:=row["comment_id"].(json.String)
		if !id_typed do continue
		size,_:=row["body_bytes"].(json.Integer)
		append(&hints,Comment_Body_Hint{strings.clone(string(id),context.temp_allocator),comment_body_hint(int(size))})
	}
	if len(hints)==0 do return response,false,true
	spliced,spliced_ok:=splice_comment_hints(response,hints[:],len(parsed)==0)
	if !spliced_ok do return "",false,false
	return spliced,true,true
}
