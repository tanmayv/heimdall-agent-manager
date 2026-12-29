#+feature dynamic-literals
package mcp

import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:testing"

@(private="file")
long_text :: proc(n:int,fill:string="x")->string {
	b:=strings.builder_make(context.temp_allocator)
	for strings.builder_len(b)<n do strings.write_string(&b,fill)
	return strings.to_string(b)
}

@(test)
test_nmu7_text_prefix_never_splits_a_utf8_sequence :: proc(t:^testing.T) {
	context.allocator=context.temp_allocator
	text:="aé€😀" // 1 + 2 + 3 + 4 bytes
	testing.expect_value(t,text_prefix(text,100),text)
	testing.expect_value(t,text_prefix(text,1),"a")
	testing.expect_value(t,text_prefix(text,2),"a")
	testing.expect_value(t,text_prefix(text,3),"aé")
	testing.expect_value(t,text_prefix(text,5),"aé")
	testing.expect_value(t,text_prefix(text,6),"aé€")
	testing.expect_value(t,text_prefix(text,9),"aé€")
	testing.expect_value(t,text_prefix(text,0),"")
}

@(test)
test_nmu7_chains_list_descriptions_are_excerpts_unless_full :: proc(t:^testing.T) {
	context.allocator=context.temp_allocator
	long:=long_text(4000,"€")
	reply:=fmt.tprintf(`{{"chains":[{{"chain_id":"chain_a","description":"%s"}},{{"chain_id":"chain_b","description":"short"}}],"next_cursor":"2"}}`,long)
	shaped,ok:=control_shape_chain_result("chains.list",reply,0,false)
	testing.expect(t,ok)
	value,err:=json.parse_string(shaped,parse_integers=true)
	testing.expect(t,err==nil)
	root:=value.(json.Object)
	rows:=root["chains"].(json.Array)
	a:=rows[0].(json.Object);b:=rows[1].(json.Object)
	cut:=string(a["description"].(json.String))
	testing.expectf(t,len(cut)<=MCP_DESCRIPTION_EXCERPT_BYTES+len("…") && strings.has_suffix(cut,"…") && strings.has_prefix(long,strings.trim_suffix(cut,"…")),"excerpt %d bytes",len(cut))
	testing.expect(t,a["description_truncated"].(json.Boolean)==true && a["description_bytes"].(json.Integer)==json.Integer(len(long)))
	testing.expect(t,b["description"].(json.String)=="short" && b["description_truncated"]==nil)
	testing.expect(t,root["next_cursor"].(json.String)=="2" && root["truncated"]==nil && strings.contains(string(root["descriptions"].(json.String)),"full_descriptions"))
	full,full_ok:=control_shape_chain_result("chains.list",reply,0,true)
	testing.expect(t,full_ok && !strings.contains(full,"description_truncated"))
	full_value,_:=json.parse_string(full,parse_integers=true)
	full_row:=full_value.(json.Object)["chains"].(json.Array)[0].(json.Object)
	testing.expect(t,string(full_row["description"].(json.String))==long)
	_,bad:=control_shape_chain_result("chains.list","not json",0,false)
	testing.expect(t,!bad)
}

// A large chain: 60 tasks of 4 KiB, with comments. Even with full descriptions the
// page fits the budget, the cursor points at the first task left out, and the
// comments of a dropped task go with it.
@(test)
test_nmu7_chains_get_page_over_budget_drops_trailing_tasks_with_their_comments :: proc(t:^testing.T) {
	context.allocator=context.temp_allocator
	b:=strings.builder_make()
	strings.write_string(&b,`{"chain":{"chain_id":"chain_big","description":"chain text","task_count":100},"tasks":[`)
	for i in 0..<60 {if i>0 do strings.write_byte(&b,',');fmt.sbprintf(&b,`{{"task_id":"task_%02d","description":"%s"}}`,i,long_text(4096))}
	strings.write_string(&b,`],"comments":[`)
	for i in 0..<60 {if i>0 do strings.write_byte(&b,',');fmt.sbprintf(&b,`{{"comment_id":"c_%02d","task_id":"task_%02d","body":"note"}}`,i,i)}
	strings.write_string(&b,`],"next_cursor":"80"}`)
	reply:=strings.to_string(b)
	testing.expect(t,len(reply)>MCP_RESULT_BUDGET_BYTES*2)
	shaped,ok:=control_shape_chain_result("chains.get",reply,20,true)
	testing.expect(t,ok)
	testing.expectf(t,len(shaped)<=MCP_RESULT_BUDGET_BYTES,"shaped %d bytes",len(shaped))
	value,_:=json.parse_string(shaped,parse_integers=true)
	root:=value.(json.Object)
	tasks:=root["tasks"].(json.Array);comments:=root["comments"].(json.Array)
	kept:=len(tasks)
	testing.expect(t,kept>0 && kept<60)
	testing.expect_value(t,string(root["next_cursor"].(json.String)),fmt.tprintf("%d",20+kept))
	testing.expect(t,root["truncated"].(json.Boolean)==true && strings.contains(string(root["hint"].(json.String)),"task_cursor"))
	testing.expect_value(t,len(comments),kept)
	last:=tasks[kept-1].(json.Object)["task_id"].(json.String)
	testing.expect(t,comments[kept-1].(json.Object)["task_id"].(json.String)==last)
	// Default excerpts make the same page fit with no rows dropped.
	small,small_ok:=control_shape_chain_result("chains.get",reply,20,false)
	testing.expect(t,small_ok && len(small)<=MCP_RESULT_BUDGET_BYTES && !strings.contains(small,`"truncated"`) && strings.contains(small,`"next_cursor":"80"`))
}

// Review blocker: one task alone over the budget must not give back the incoming
// cursor. The task is kept, its comments go (marked), and the cursor advances.
@(test)
test_nmu7_one_task_over_budget_keeps_the_task_and_the_cursor_advances :: proc(t:^testing.T) {
	context.allocator=context.temp_allocator
	b:=strings.builder_make()
	strings.write_string(&b,`{"chain":{"chain_id":"chain_big","task_count":9},"tasks":[{"task_id":"task_07","description":"heavy"},{"task_id":"task_08","description":"next"}],"comments":[`)
	for i in 0..<40 {if i>0 do strings.write_byte(&b,',');fmt.sbprintf(&b,`{{"comment_id":"c_%02d","task_id":"task_07","body":"%s"}}`,i,long_text(3000))}
	strings.write_string(&b,`],"next_cursor":"9"}`)
	shaped,ok:=control_shape_chain_result("chains.get",strings.to_string(b),7,false)
	testing.expect(t,ok && len(shaped)<=MCP_RESULT_BUDGET_BYTES)
	value,_:=json.parse_string(shaped,parse_integers=true)
	root:=value.(json.Object)
	tasks:=root["tasks"].(json.Array)
	testing.expect(t,len(tasks)==1 && tasks[0].(json.Object)["task_id"].(json.String)=="task_07")
	testing.expect_value(t,string(root["next_cursor"].(json.String)),"8")
	testing.expect(t,root["comments_truncated"].(json.Boolean)==true && len(root["comments"].(json.Array))==0)
	testing.expect(t,strings.contains(string(root["hint"].(json.String)),"tasks.get include_comments"))
	// The last page: one task with comments over the budget and no next page.
	// The task is still returned and no cursor is invented.
	last:=strings.builder_make()
	strings.write_string(&last,`{"chain":{"chain_id":"chain_big"},"tasks":[{"task_id":"task_08","description":"x"}],"comments":[`)
	for i in 0..<40 {if i>0 do strings.write_byte(&last,',');fmt.sbprintf(&last,`{{"comment_id":"d_%02d","task_id":"task_08","body":"%s"}}`,i,long_text(3000))}
	strings.write_string(&last,`]}`)
	end,end_ok:=control_shape_chain_result("chains.get",strings.to_string(last),8,false)
	end_value,_:=json.parse_string(end,parse_integers=true)
	end_root:=end_value.(json.Object)
	testing.expect(t,end_ok && len(end)<=MCP_RESULT_BUDGET_BYTES && len(end_root["tasks"].(json.Array))==1 && end_root["next_cursor"]==nil)
}

// A full description alone over the budget becomes an excerpt that says where
// the full text is, for chains.get and chains.list.
@(test)
test_nmu7_one_row_with_a_full_description_over_budget_becomes_an_excerpt :: proc(t:^testing.T) {
	context.allocator=context.temp_allocator
	huge:=long_text(MCP_RESULT_BUDGET_BYTES*2)
	for tool in ([]string{"chains.get","chains.list"}) {
		field:="tasks" if tool=="chains.get" else "chains"
		reply:=fmt.tprintf(`{{"%s":[{{"task_id":"task_a","chain_id":"chain_a","description":"%s"}}],"next_cursor":"4"}}`,field,huge)
		shaped,ok:=control_shape_chain_result(tool,reply,3,true)
		testing.expectf(t,ok && len(shaped)<=MCP_RESULT_BUDGET_BYTES,"%s: %d bytes",tool,len(shaped))
		value,_:=json.parse_string(shaped,parse_integers=true)
		root:=value.(json.Object)
		row:=root[field].(json.Array)[0].(json.Object)
		testing.expect(t,row["description_truncated"].(json.Boolean)==true && row["description_bytes"].(json.Integer)==json.Integer(len(huge)))
		testing.expect(t,root["next_cursor"].(json.String)=="4" && root["truncated"].(json.Boolean)==true)
		testing.expect(t,strings.contains(string(root["descriptions"].(json.String)),"tasks.get" if tool=="chains.get" else "chains.get"))
	}
}

@(test)
test_nmu7_last_guard_marks_truncation_and_names_the_next_step :: proc(t:^testing.T) {
	context.allocator=context.temp_allocator
	small,allocated:=result_budget_text("tasks.get",`{"tasks":[]}`)
	testing.expect(t,small==`{"tasks":[]}` && !allocated)
	big:=long_text(MCP_RESULT_BUDGET_BYTES*3,"\"q\"")
	out,cut:=result_budget_text("tasks.get",big)
	testing.expect(t,cut && len(out)<=MCP_RESULT_BUDGET_BYTES)
	value,err:=json.parse_string(out,parse_integers=true)
	testing.expect(t,err==nil)
	root:=value.(json.Object)
	testing.expect(t,root["truncated"].(json.Boolean)==true && root["result_bytes"].(json.Integer)==json.Integer(len(big)) && root["budget_bytes"].(json.Integer)==MCP_RESULT_BUDGET_BYTES)
	testing.expect(t,strings.contains(string(root["hint"].(json.String)),"comment_cursor"))
	testing.expect(t,strings.has_prefix(big,string(root["partial"].(json.String))))
	// The paging cursors survive the cut (review nit).
	paged:=fmt.tprintf(`{{"comments_next_cursor":"cur_c","next_cursor":"cur_n","body":"%s"}}`,long_text(MCP_RESULT_BUDGET_BYTES*2))
	kept_text,kept_cut:=result_budget_text("tasks.get",paged)
	kept_value,_:=json.parse_string(kept_text,parse_integers=true)
	kept_root:=kept_value.(json.Object)
	testing.expect(t,kept_cut && kept_root["comments_next_cursor"].(json.String)=="cur_c" && kept_root["next_cursor"].(json.String)=="cur_n")
	// Single-record reads keep their own field caps (64 KiB of agent instructions,
	// an html-bundle download) and pass as is.
	for tool in ([]string{"artifacts.get","agents.get","memories.get"}) {
		same,same_cut:=result_budget_text(tool,big)
		testing.expectf(t,!same_cut && len(same)==len(big),"%s was cut",tool)
	}
	for tool in ([]string{"chains.list","chains.get","tasks.list","tasks.get","messages.read"}) do testing.expectf(t,result_budget_tool(tool),"%s has no budget",tool)
}
