package mcp

import "core:encoding/json"
import "core:strings"
import "core:testing"
import "core:unicode/utf8"

@(private="file")
chunk_text :: proc(n:int,prefix,fill:string)->string {
	b:=strings.builder_make(context.temp_allocator)
	strings.write_string(&b,prefix)
	for strings.builder_len(b)<n do strings.write_string(&b,fill)
	return strings.to_string(b)
}

// A verified single-comment reply, as the decrypting party returns it.
@(private="file")
chunk_reply :: proc(comment_id,body:string)->string {
	encoded,_:=json.marshal(struct {comments:[]struct {comment_id,task_id,body:string}}{{{comment_id,"task_a",body}}},allocator=context.temp_allocator)
	return string(encoded)
}

@(private="file")
chunk_root :: proc(text:string)->json.Object {
	value,_:=json.parse_string(text,parse_integers=true,allocator=context.temp_allocator)
	root,_:=value.(json.Object)
	return root
}

@(private="file")
chunk_row :: proc(text:string)->json.Object {
	rows,_:=chunk_root(text)["comments"].(json.Array)
	if len(rows)!=1 do return nil
	row,_:=rows[0].(json.Object)
	return row
}

@(private="file")
chunk_escaped :: proc(s:string)->int {
	encoded,_:=json.marshal(json.String(s),allocator=context.temp_allocator)
	return len(encoded)-2
}

// Reads body part by part from offset 0 and checks every part: UTF-8 safe, within
// the chunk size plain and escaped, offsets contiguous, and the end marked.
@(private="file")
chunk_read_all :: proc(t:^testing.T,body:string,loc:=#caller_location)->(parts:int) {
	reply:=chunk_reply("comment_big",body)
	b:=strings.builder_make(context.temp_allocator)
	offset:=0
	for parts<10000 {
		text,code:=control_shape_comment_chunk(reply,"comment_big",offset)
		if !testing.expectf(t,code=="","part at %d: %s",offset,code,loc=loc) do return
		value,err:=json.parse_string(text,parse_integers=true,allocator=context.temp_allocator)
		if !testing.expect(t,err==nil,loc=loc) do return
		testing.expect(t,len(text)<=MCP_RESULT_BUDGET_BYTES,loc=loc)
		rows:=value.(json.Object)["comments"].(json.Array)
		testing.expect_value(t,len(rows),1,loc=loc)
		row:=rows[0].(json.Object)
		chunk:=string(row["body"].(json.String))
		parts+=1
		testing.expect(t,utf8.valid_string(chunk),loc=loc)
		testing.expect(t,len(chunk)<=MCP_COMMENT_CHUNK_BYTES && chunk_escaped(chunk)<=MCP_COMMENT_CHUNK_BYTES,loc=loc)
		testing.expect_value(t,int(row["body_offset"].(json.Integer)),offset,loc=loc)
		testing.expect_value(t,int(row["body_total_bytes"].(json.Integer)),len(body),loc=loc)
		testing.expect_value(t,string(row["comment_id"].(json.String)),"comment_big",loc=loc)
		strings.write_string(&b,chunk)
		next,has_next:=row["body_next_offset"].(json.Integer)
		complete:=bool(row["body_complete"].(json.Boolean))
		if complete {
			testing.expect(t,!has_next && offset+len(chunk)==len(body),loc=loc)
			break
		}
		if !testing.expect(t,has_next && len(chunk)>0 && int(next)==offset+len(chunk),loc=loc) do return
		offset=int(next)
	}
	testing.expect(t,strings.to_string(b)==body,"the parts must reassemble the body exactly",loc=loc)
	return
}

@(test)
test_p2a2_chunked_read_of_a_100_kib_comment_is_complete :: proc(t:^testing.T) {
	context.allocator=context.temp_allocator
	body:=chunk_text(100*1024,"","test output: aé€😀 \"quoted\" \\ line\n")
	parts:=chunk_read_all(t,body)
	testing.expect(t,parts>=3 && parts<=4)
}

@(test)
test_p2a2_chunked_read_of_a_300_kib_comment_is_complete :: proc(t:^testing.T) {
	context.allocator=context.temp_allocator
	// Multi-byte characters straddle every 48 KiB boundary (the prefix misaligns them).
	for prefix,i in ([]string{"a","ab","abc"}) {
		fill:="€" if i==0 else "😀"
		body:=chunk_text(300*1024,prefix,fill)
		parts:=chunk_read_all(t,body)
		testing.expect(t,parts>=7)
	}
}

@(test)
test_p2a2_chunks_are_sized_after_json_escaping :: proc(t:^testing.T) {
	context.allocator=context.temp_allocator
	// Control characters escape sixfold, newlines twice: parts get smaller, the
	// reply still fits the budget, and reads still reach the end.
	parts:=chunk_read_all(t,chunk_text(100*1024,"","\x01"))
	testing.expect(t,parts>=12)
	chunk_read_all(t,chunk_text(70*1024,"","\n"))
}

@(test)
test_p2a2_body_offset_must_be_a_returned_boundary :: proc(t:^testing.T) {
	context.allocator=context.temp_allocator
	body:=chunk_text(1000,"","é")
	reply:=chunk_reply("comment_big",body)
	for bad in ([]int{1,len(body)+1,-1}) {
		_,code:=control_shape_comment_chunk(reply,"comment_big",bad)
		testing.expect_value(t,code,MCP_BODY_OFFSET_INVALID)
	}
	// The end itself is a valid offset: an empty, complete part.
	text,code:=control_shape_comment_chunk(reply,"comment_big",len(body))
	testing.expect_value(t,code,"")
	row:=chunk_row(text)
	testing.expect(t,row["body"].(json.String)=="" &&bool(row["body_complete"].(json.Boolean)) && row["body_next_offset"]==nil)
	// A short comment is one complete part.
	text,code=control_shape_comment_chunk(chunk_reply("comment_big","short"),"comment_big",0)
	row=chunk_row(text)
	testing.expect(t,code=="" && row["body"].(json.String)=="short" && bool(row["body_complete"].(json.Boolean)) && row["body_next_offset"]==nil && row["body_total_bytes"].(json.Integer)==5)
}

@(test)
test_p2a2_chunk_refuses_a_reply_that_is_not_the_comment_asked_for :: proc(t:^testing.T) {
	context.allocator=context.temp_allocator
	_,code:=control_shape_comment_chunk(chunk_reply("comment_other","text"),"comment_big",0)
	testing.expect_value(t,code,"decryption_unavailable")
	_,code=control_shape_comment_chunk(`{"comments":[{"comment_id":"comment_big","body":"a"},{"comment_id":"comment_big","body":"b"}]}`,"comment_big",0)
	testing.expect_value(t,code,"decryption_unavailable")
	_,code=control_shape_comment_chunk(`{"comments":[{"comment_id":"comment_big"}]}`,"comment_big",0)
	testing.expect_value(t,code,"decryption_unavailable")
	_,code=control_shape_comment_chunk(`not json`,"comment_big",0)
	testing.expect_value(t,code,"decryption_unavailable")
}

@(test)
test_p2a2_comment_over_the_read_limit_says_where_to_read_it :: proc(t:^testing.T) {
	context.allocator=context.temp_allocator
	reply:=`{"comments":[{"comment_id":"comment_big","body_error":"comment_too_large","body_bytes":600000}]}`
	text,code:=control_shape_comment_chunk(reply,"comment_big",0)
	testing.expect_value(t,code,"")
	root:=chunk_root(text)
	row:=chunk_row(text)
	testing.expect(t,row["body"]==nil && row["body_error"].(json.String)=="comment_too_large")
	hints:=root["comment_body_hints"].(json.Array)
	testing.expect(t,len(hints)==1 && hints[0].(json.Object)["comment_id"].(json.String)=="comment_big" && hints[0].(json.Object)["body_hint"].(json.String)==MCP_COMMENT_OVER_LIMIT_HINT)
	_,code=control_shape_comment_chunk(reply,"comment_big",10)
	testing.expect_value(t,code,MCP_BODY_OFFSET_INVALID)
}

@(private="file")
chunk_hint_for :: proc(root:json.Object,id:string)->string {
	hints,_:=root["comment_body_hints"].(json.Array)
	for item in hints do if hint,ok:=item.(json.Object);ok && hint["comment_id"].(json.String)==json.String(id) do return string(hint["body_hint"].(json.String))
	return ""
}

@(test)
test_p2a2_page_hints_name_the_chunked_read :: proc(t:^testing.T) {
	context.allocator=context.temp_allocator
	plain:=`{"tasks":[{"task_id":"task_a"}],"comments":[{"comment_id":"c1","body":"hi"}]}`
	out,allocated,ok:=control_hint_oversized_comments(plain)
	testing.expect(t,ok && !allocated && out==plain)
	page:=`{"tasks":[{"task_id":"task_a"}],"comments":[{"comment_id":"c1","body":"hi"},{"comment_id":"c2","body_error":"comment_too_large","body_bytes":102400},{"comment_id":"c3","body_error":"comment_too_large","body_bytes":600000}],"comments_next_cursor":"next"}`
	out,allocated,ok=control_hint_oversized_comments(page)
	testing.expect(t,ok && allocated)
	root:=chunk_root(out)
	rows:=root["comments"].(json.Array)
	testing.expect(t,len(rows)==3 && root["comments_next_cursor"].(json.String)=="next" && len(root["tasks"].(json.Array))==1)
	// The page itself is untouched: the hints are one added top-level field.
	testing.expect(t,strings.has_prefix(out,page[:len(page)-1]) && strings.has_prefix(out[len(page)-1:],`,"comment_body_hints":[`))
	testing.expect_value(t,chunk_hint_for(root,"c1"),"")
	testing.expect_value(t,chunk_hint_for(root,"c2"),MCP_COMMENT_CHUNK_HINT)
	testing.expect_value(t,chunk_hint_for(root,"c3"),MCP_COMMENT_OVER_LIMIT_HINT)
	testing.expect(t,strings.contains(MCP_COMMENT_CHUNK_HINT,"comment_id") && strings.contains(MCP_COMMENT_CHUNK_HINT,"body_offset"))
}

// The browser worker (JSON.stringify) relays raw UTF-8, which Odin would escape
// up to sixfold. A page that fits the budget as relayed must still fit with its
// hints (review round 1: re-marshalling it turned it into a truncation marker).
@(test)
test_p2a2_page_hints_keep_a_raw_utf8_page_under_the_budget :: proc(t:^testing.T) {
	context.allocator=context.temp_allocator
	b:=strings.builder_make(context.temp_allocator)
	strings.write_string(&b,`{"tasks":[{"task_id":"task_a","title":"`)
	strings.write_string(&b,chunk_text(8*1024,"","日本語"))
	strings.write_string(&b,`"}],"comments":[`)
	for i in 0..<4 {
		strings.write_string(&b,`{"comment_id":"c`);strings.write_int(&b,i);strings.write_string(&b,`","body":"`)
		strings.write_string(&b,chunk_text(12*1024,"","é€😀"))
		strings.write_string(&b,`"},`)
	}
	strings.write_string(&b,`{"comment_id":"c_big","body_error":"comment_too_large","body_bytes":200000}],"comments_next_cursor":"next"}`)
	page:=strings.to_string(b)
	testing.expect(t,len(page)<=MCP_RESULT_BUDGET_BYTES)
	// Odin would escape this page over the budget: the case the review found.
	if value,err:=json.parse_string(page,parse_integers=true,allocator=context.temp_allocator);testing.expect(t,err==nil) {
		escaped,_:=json.marshal(value,allocator=context.temp_allocator)
		testing.expect(t,len(escaped)>MCP_RESULT_BUDGET_BYTES)
	}
	out,allocated,ok:=control_hint_oversized_comments(page)
	testing.expect(t,ok && allocated)
	testing.expect(t,len(out)-len(page)<512,"only the hints are added")
	testing.expect(t,len(out)<=MCP_RESULT_BUDGET_BYTES)
	bounded,cut:=result_budget_text("tasks.get",out)
	testing.expect(t,!cut && bounded==out,"the hinted page must not become a truncation marker")
	root:=chunk_root(out)
	testing.expect_value(t,chunk_hint_for(root,"c_big"),MCP_COMMENT_CHUNK_HINT)
	testing.expect(t,len(root["comments"].(json.Array))==5 && root["comments"].(json.Array)[0].(json.Object)["body"].(json.String)==json.String(chunk_text(12*1024,"","é€😀")))
}

// A single comment relayed as raw UTF-8 (browser worker) is cut by its escaped
// size too, so every part fits the budget.
@(test)
test_p2a2_chunks_of_a_raw_utf8_reply_fit_the_budget :: proc(t:^testing.T) {
	context.allocator=context.temp_allocator
	body:=chunk_text(150*1024,"a","日本語😀")
	reply:=strings.concatenate({`{"comments":[{"comment_id":"comment_big","body":"`,body,`"}]}`})
	offset:=0;parts:=0
	b:=strings.builder_make(context.temp_allocator)
	for parts<100 {
		text,code:=control_shape_comment_chunk(reply,"comment_big",offset)
		if !testing.expect_value(t,code,"") do return
		testing.expect(t,len(text)<=MCP_RESULT_BUDGET_BYTES)
		row:=chunk_row(text)
		strings.write_string(&b,string(row["body"].(json.String)))
		parts+=1
		if bool(row["body_complete"].(json.Boolean)) do break
		offset=int(row["body_next_offset"].(json.Integer))
	}
	testing.expect(t,strings.to_string(b)==body)
}
