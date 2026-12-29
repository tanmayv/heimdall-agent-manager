package mcp

import "core:crypto"
import "core:encoding/json"
import "core:fmt"
import "core:strconv"
import "core:strings"
import vault "odin_test:lib/vault"

// U5 (REQ-NMU-7): large reads are paged or summarised by default. A list or page
// result (result_budget_tool) stays under MCP_RESULT_BUDGET_BYTES of text.
MCP_RESULT_BUDGET_BYTES :: 96*1024
// chains.list and chains.get cut each description to this many bytes unless the
// caller passes full_descriptions true.
MCP_DESCRIPTION_EXCERPT_BYTES :: 480
// chains.get returns this many tasks per page by default (task_limit), at most
// CHAIN_TASK_PAGE_MAX.
CHAIN_TASK_PAGE_DEFAULT :: 20
CHAIN_TASK_PAGE_MAX :: 100
// The part of an oversized result kept in `partial`. JSON escaping can grow the
// text, so the kept part is well under the budget.
MCP_RESULT_PARTIAL_BYTES :: MCP_RESULT_BUDGET_BYTES/2

// The longest prefix of s that is at most n bytes and does not split a UTF-8 sequence.
text_prefix :: proc(s:string,n:int)->string {
	if len(s)<=n do return s
	cut:=max(n,0)
	for cut>0 && (s[cut]&0xC0)==0x80 do cut-=1
	return s[:cut]
}

// What to do next when a tool result was cut: the argument that narrows it.
result_budget_hint :: proc(tool:string)->string {
	switch tool {
	case "chains.list":return "pass next_cursor as cursor for the next rows, or a smaller limit"
	case "chains.get":return "pass next_cursor as task_cursor for the next tasks, a smaller task_limit, or read one task with tasks.get"
	case "tasks.list":return "pass a smaller limit and page with cursor"
	case "tasks.get":return "pass a smaller comment_limit and page with comment_cursor, or read one comment in parts with comment_id and body_offset"
	case "messages.read":return "pass a smaller limit and page with cursor"
	}
	return "narrow the request: a smaller limit, a cursor, or fewer included fields"
}

// A shallow copy of row whose description is cut to an excerpt, or row itself.
// The copy shares the other strings with row; the excerpt is added to wipe.
@(private="file")
excerpt_description :: proc(row:json.Object,wipe:^[dynamic]string)->(json.Object,bool) {
	text,typed:=row["description"].(json.String)
	if !typed || len(text)<=MCP_DESCRIPTION_EXCERPT_BYTES do return row,false
	out:=make(json.Object,len(row)+2,context.temp_allocator)
	for key,value in row do out[key]=value
	excerpt:=fmt.tprintf("%s…",text_prefix(string(text),MCP_DESCRIPTION_EXCERPT_BYTES))
	append(wipe,excerpt)
	out["description"]=json.String(excerpt)
	out["description_truncated"]=json.Boolean(true)
	out["description_bytes"]=json.Integer(len(text))
	return out,true
}

@(private="file")
marshal_wiped :: proc(value:json.Value,out:^string)->bool {
	encoded,err:=json.marshal(value,allocator=context.temp_allocator)
	if err!=nil {if len(encoded)>0 do crypto.zero_explicit(raw_data(encoded),len(encoded));return false}
	if out^!="" do crypto.zero_explicit(raw_data(out^),len(out^))
	out^=string(encoded)
	return true
}

// Shapes a verified chains.list or chains.get reply: descriptions become excerpts
// (unless full), and trailing rows are dropped until the text fits the budget, with
// next_cursor moved back to the first dropped row. start is the offset this page
// began at. Runs on the plaintext the Hub already relays; it adds no access.
// ok=false means the reply could not be parsed (the caller refuses it).
// The parsed reply is never mutated: a fresh root holds shallow copies.
control_shape_chain_result :: proc(tool,response:string,start:int,full_descriptions:bool)->(string,bool) {
	value,err:=json.parse_string(response,parse_integers=true,allocator=context.temp_allocator)
	defer vault.control_wipe_value(value)
	wipe:=make([dynamic]string,context.temp_allocator)
	defer for text in wipe do crypto.zero_explicit(raw_data(text),len(text))
	parsed,object:=value.(json.Object)
	if err!=nil || !object do return "",false
	root:=make(json.Object,len(parsed)+4,context.temp_allocator)
	for key,item in parsed do root[key]=item
	field:="chains" if tool=="chains.list" else "tasks"
	source,_:=parsed[field].(json.Array)
	rows:=make(json.Array,len(source),context.temp_allocator)
	copy(rows[:],source[:])
	excerpted:=false
	if !full_descriptions {
		if chain,typed:=parsed["chain"].(json.Object);typed {
			cut,did:=excerpt_description(chain,&wipe)
			if did {root["chain"]=cut;excerpted=true}
		}
		for item,i in rows do if row,typed:=item.(json.Object);typed {
			cut,did:=excerpt_description(row,&wipe)
			if did {rows[i]=cut;excerpted=true}
		}
	}
	if _,present:=parsed[field];present do root[field]=rows
	if excerpted do root["descriptions"]=json.String("excerpt: pass full_descriptions true for the full text")
	out:string
	if !marshal_wiped(root,&out) do return "",false
	total:=len(rows)
	kept:=total
	// The first row is never dropped: an empty page would hand back the incoming
	// cursor, and a client following next_cursor would loop forever.
	for len(out)>MCP_RESULT_BUDGET_BYTES && kept>1 {
		// Drop about the share of rows that is over the budget, at least one.
		over:=len(out)-MCP_RESULT_BUDGET_BYTES
		drop:=max(1,min(kept-1,over*kept/max(len(out),1)+1))
		kept-=drop
		// rows is this proc's own copy, so it can shrink in place.
		resize(&rows,kept)
		root[field]=rows
		// A dropped task's comments go with it.
		if tool=="chains.get" do keep_page_comments(&root,rows[:])
		root["next_cursor"]=json.String(fmt.tprintf("%d",start+kept))
		root["truncated"]=json.Boolean(true)
		root["hint"]=json.String(fmt.tprintf("%d of %d rows fit the %d-byte result budget; %s",kept,total,MCP_RESULT_BUDGET_BYTES,result_budget_hint(tool)))
		if !marshal_wiped(root,&out) do return "",false
	}
	if len(out)<=MCP_RESULT_BUDGET_BYTES || kept==0 do return out,true
	// One row is left and it alone is over the budget: shrink it instead. First
	// its comments (chains.get), then its full description becomes an excerpt.
	// Each step is marked and says where the full content is.
	root["truncated"]=json.Boolean(true)
	if tool=="chains.get" {
		if comments,typed:=root["comments"].(json.Array);typed && len(comments)>0 {
			root["comments"]=make(json.Array,0,context.temp_allocator)
			root["comments_truncated"]=json.Boolean(true)
			root["hint"]=json.String("this task's comments do not fit the result budget; read them with tasks.get include_comments true and page with comment_cursor")
			if !marshal_wiped(root,&out) do return "",false
			if len(out)<=MCP_RESULT_BUDGET_BYTES do return out,true
		}
	}
	if chain,typed:=root["chain"].(json.Object);typed {
		cut,did:=excerpt_description(chain,&wipe)
		if did do root["chain"]=cut
	}
	if row,typed:=rows[0].(json.Object);typed {
		cut,did:=excerpt_description(row,&wipe)
		if did {rows[0]=cut;root[field]=rows}
	}
	full_read:="tasks.get" if tool=="chains.get" else "chains.get"
	root["descriptions"]=json.String(fmt.tprintf("excerpt: the full text does not fit the result budget; read it with %s",full_read))
	if _,has_hint:=root["hint"];!has_hint do root["hint"]=json.String(fmt.tprintf("this row does not fit the result budget in full; read it with %s",full_read))
	if !marshal_wiped(root,&out) do return "",false
	// Anything still over (pathological escaping) meets the last guard, which keeps
	// next_cursor.
	return out,true
}

// Keeps only the comments of the tasks still on the page.
@(private="file")
keep_page_comments :: proc(root:^json.Object,rows:[]json.Value) {
	comments,typed:=root^["comments"].(json.Array)
	if !typed do return
	keep_ids:=make(map[string]bool,len(rows),context.temp_allocator)
	for item in rows do if row,ok:=item.(json.Object);ok {if id,s:=row["task_id"].(json.String);s do keep_ids[string(id)]=true}
	filtered:=make(json.Array,0,len(comments),context.temp_allocator)
	for item in comments do if row,ok:=item.(json.Object);ok {if id,s:=row["task_id"].(json.String);s && keep_ids[string(id)] do append(&filtered,item)}
	root^["comments"]=filtered
}

// Offset cursor shared by chains.list and chains.get task paging: a decimal
// position into the current order, at most max_value.
control_offset_cursor :: proc(cursor:string,max_value:int)->(int,bool) {
	if cursor=="" do return 0,true
	value,ok:=strconv.parse_int(cursor)
	if !ok || value<0 || value>max_value do return 0,false
	return value,true
}

// The reads whose size grows with the amount of work recorded: lists and pages.
// A single-record read (agents.get, artifacts.get, memories.get, ...) is bounded
// by its own field caps, which its tool text states (for example 64 KiB of agent
// instructions or artifact text), and an html-bundle download is an explicit file
// transfer; those are not cut.
result_budget_tool :: proc(tool:string)->bool {
	switch tool {case "chains.list","chains.get","tasks.list","tasks.get","messages.read":return true}
	return false
}

// The last guard for a paged read: a result over the budget becomes a bounded
// object with a truncation marker, the result size and the next step. The pages
// are sized to stay under the budget, so this only fires on pathological text
// (for example control characters, which JSON escapes sixfold).
// allocated=true means the returned text is a new buffer the caller must wipe.
result_budget_text :: proc(tool,text:string)->(out:string,allocated:bool) {
	if len(text)<=MCP_RESULT_BUDGET_BYTES || !result_budget_tool(tool) do return text,false
	// Keep the reply's paging cursors (ids and offsets, never content), so the
	// client can still read on past the cut.
	next,comments_next:string
	if value,err:=json.parse_string(text,parse_integers=true,allocator=context.temp_allocator);err==nil {
		if root,typed:=value.(json.Object);typed {
			if s,ok:=root["next_cursor"].(json.String);ok do next=strings.clone(string(s),context.temp_allocator)
			if s,ok:=root["comments_next_cursor"].(json.String);ok do comments_next=strings.clone(string(s),context.temp_allocator)
		}
		vault.control_wipe_value(value)
	}
	encoded,err:=json.marshal(struct {truncated:bool,result_bytes,budget_bytes:int,hint,partial:string,next_cursor:string `json:"next_cursor,omitempty"`,comments_next_cursor:string `json:"comments_next_cursor,omitempty"`}{true,len(text),MCP_RESULT_BUDGET_BYTES,result_budget_hint(tool),text_prefix(text,MCP_RESULT_PARTIAL_BYTES),next,comments_next},allocator=context.temp_allocator)
	if err!=nil {
		if len(encoded)>0 do crypto.zero_explicit(raw_data(encoded),len(encoded))
		return `{"truncated":true,"partial":""}`,false
	}
	return string(encoded),true
}
