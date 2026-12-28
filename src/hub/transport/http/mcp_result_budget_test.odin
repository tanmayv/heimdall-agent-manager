#+feature dynamic-literals
package http

import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:testing"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import mcp "odin_test:hub/service/mcp"

// The text of one tool result, and whether it was an error.
@(private="file")
nmu7_text :: proc(t:^testing.T,resp:Response)->(string,bool) {
	envelope:struct {result:struct {content:[]struct {type,text:string},isError:bool}}
	if !testing.expectf(t,json.unmarshal_string(resp.body,&envelope,.JSON,context.temp_allocator)==nil && len(envelope.result.content)==1,"envelope: %s",resp.body) do return "",true
	return envelope.result.content[0].text,envelope.result.isError
}
@(private="file")
nmu7_call :: proc(t:^testing.T,f:^MCP_Control_Fixture,tool,arguments:string)->(json.Object,string) {
	text,is_error:=nmu7_text(t,mcp_control_request(&f.h,f.token,fmt.tprintf(`{{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{{"name":"%s","arguments":%s}}}}`,tool,arguments)))
	if is_error do return nil,text
	testing.expectf(t,len(text)<=mcp.MCP_RESULT_BUDGET_BYTES,"%s %s: %d bytes over the budget",tool,arguments,len(text))
	value,err:=json.parse_string(text,parse_integers=true,allocator=context.temp_allocator)
	obj,ok:=value.(json.Object)
	testing.expectf(t,err==nil && ok,"result: %s",text)
	return obj,text
}

@(private="file")
nmu7_str :: proc(o:json.Object,key:string)->string {s,_:=o[key].(json.String);return string(s)}
@(private="file")
nmu7_int :: proc(o:json.Object,key:string)->i64 {n,_:=o[key].(json.Integer);return i64(n)}
@(private="file")
nmu7_bool :: proc(o:json.Object,key:string)->bool {b,_:=o[key].(json.Boolean);return bool(b)}

// U5 (REQ-NMU-7): a large chain (60 tasks of 6 KB, 180 comments of 4 KB, more than
// 1 MB unpaged) is read in pages of excerpts, each page under the result budget.
@(test)
test_nmu7_chains_get_on_a_large_chain_is_paged_summarised_and_under_budget :: proc(t:^testing.T) {
	context.allocator=context.temp_allocator
	f:=mcp_control_fixture(t);defer mcp_control_close(f)
	owner:=domain.User_ID(f.state.vector.request.owner)
	now:=mcp_test_now(nil)
	description:=strings.repeat("d",6000)
	body:=strings.repeat("c",4000)
	for i in 0..<60 {
		task_id:=domain.Task_ID(fmt.tprintf("task_big_%02d",i))
		_,ok,err:=iface.taskchain_save_task(&f.trepo,{task_id=task_id,chain_id="chain_fixture",owner_user_id=owner,title=fmt.tprintf("Task %d",i),description=description,state=.Ready,brief_json="{}",created_at=now,updated_at=now})
		testing.expectf(t,ok && err.code==.None,"seed task: %s",err.message)
		for j in 0..<3 {
			_,cok,_:=iface.taskchain_save_comment(&f.trepo,{comment_id=fmt.tprintf("cmt_big_%02d_%d",i,j),task_id=task_id,chain_id="chain_fixture",owner_user_id=owner,body=body,created_at=now,updated_at=now})
			testing.expect(t,cok)
		}
	}
	// Default: 20 tasks, excerpts, no comments, the total and a cursor.
	first,_:=nmu7_call(t,f,"chains.get",`{"chain_id":"chain_fixture"}`)
	if first==nil do return
	tasks,_:=first["tasks"].(json.Array)
	chain,_:=first["chain"].(json.Object)
	testing.expect_value(t,len(tasks),mcp.CHAIN_TASK_PAGE_DEFAULT)
	testing.expect_value(t,nmu7_int(chain,"task_count"),61)
	testing.expect(t,nmu7_str(first,"next_cursor")=="20" && first["comments"]==nil && first["truncated"]==nil)
	cut:=0
	for item in tasks {
		row:=item.(json.Object)
		if nmu7_bool(row,"description_truncated") {cut+=1;testing.expect(t,nmu7_int(row,"description_bytes")==6000 && len(nmu7_str(row,"description"))<=mcp.MCP_DESCRIPTION_EXCERPT_BYTES+len("…"))}
	}
	testing.expect(t,cut>=19,"every 6 KB description is an excerpt")
	// Following the cursor reads every task exactly once.
	seen:=make(map[string]bool)
	for item in tasks do seen[string(item.(json.Object)["task_id"].(json.String))]=true
	cursor:=first["next_cursor"].(json.String)
	for page in 0..<10 {
		next,_:=nmu7_call(t,f,"chains.get",fmt.tprintf(`{{"chain_id":"chain_fixture","task_cursor":"%s"}}`,cursor))
		if next==nil do return
		for item in next["tasks"].(json.Array) {
			id:=string(item.(json.Object)["task_id"].(json.String))
			testing.expectf(t,!seen[id],"task %s seen twice",id);seen[id]=true
		}
		value,more:=next["next_cursor"].(json.String)
		if !more do break
		cursor=value
	}
	testing.expect_value(t,len(seen),61)
	// Comments only on request, for this page's tasks, with their task_id.
	with,_:=nmu7_call(t,f,"chains.get",`{"chain_id":"chain_fixture","task_limit":5,"task_cursor":"1","include_comments":true}`)
	if with==nil do return
	page_ids:=make(map[string]bool)
	expected_comments:=0
	for item in with["tasks"].(json.Array) {
		id:=string(item.(json.Object)["task_id"].(json.String))
		page_ids[id]=true
		expected_comments+=3 if strings.has_prefix(id,"task_big_") else 1
	}
	comments,_:=with["comments"].(json.Array)
	testing.expect(t,len(page_ids)==5)
	testing.expect_value(t,len(comments),expected_comments)
	for item in comments do testing.expect(t,page_ids[string(item.(json.Object)["task_id"].(json.String))])
	// Full text on a 100-task page does not fit: trailing tasks wait for the cursor.
	full,_:=nmu7_call(t,f,"chains.get",`{"chain_id":"chain_fixture","task_limit":100,"full_descriptions":true,"include_comments":true}`)
	if full==nil do return
	kept:=len(full["tasks"].(json.Array))
	testing.expect(t,kept>0 && kept<61 && nmu7_bool(full,"truncated"))
	testing.expect_value(t,nmu7_str(full,"next_cursor"),fmt.tprintf("%d",kept))
	testing.expect(t,strings.contains(string(full["hint"].(json.String)),"task_cursor"))
	// Bad paging arguments name the field.
	past:=mcp_control_request(&f.h,f.token,`{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"chains.get","arguments":{"chain_id":"chain_fixture","task_cursor":"999"}}}`)
	testing.expectf(t,strings.contains(past.body,"task_cursor is invalid"),"past the end: %s",past.body)
	zero:=mcp_control_request(&f.h,f.token,`{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"chains.get","arguments":{"chain_id":"chain_fixture","task_limit":0}}}`)
	testing.expectf(t,strings.contains(zero.body,"task_limit is invalid"),"zero limit: %s",zero.body)
}

@(test)
test_nmu7_chains_list_returns_description_excerpts_unless_full :: proc(t:^testing.T) {
	context.allocator=context.temp_allocator
	f:=mcp_control_fixture(t);defer mcp_control_close(f)
	owner:=domain.User_ID(f.state.vector.request.owner)
	now:=mcp_test_now(nil)
	long:=strings.repeat("L",20000)
	for i in 0..<40 {
		_,ok,_:=iface.taskchain_save_chain(&f.trepo,{chain_id=domain.Task_Chain_ID(fmt.tprintf("chain_long_%02d",i)),owner_user_id=owner,title=fmt.tprintf("Long %d",i),description=long,status=.Active,kind="mixed_work",defaults_json="{}",created_at=now,updated_at=now})
		testing.expect(t,ok)
	}
	// 40 x 20 KB was 800 KB per page; now it is excerpts.
	page,_:=nmu7_call(t,f,"chains.list",`{"limit":40}`)
	if page==nil do return
	rows:=page["chains"].(json.Array)
	testing.expect_value(t,len(rows),40)
	for item in rows {
		row:=item.(json.Object)
		if nmu7_int(row,"description_bytes")==20000 do testing.expect(t,nmu7_bool(row,"description_truncated"))
	}
	// Full text keeps the page under the budget by leaving rows for the cursor.
	full,_:=nmu7_call(t,f,"chains.list",`{"limit":40,"full_descriptions":true}`)
	if full==nil do return
	kept:=len(full["chains"].(json.Array))
	testing.expect(t,kept>0 && kept<40 && nmu7_bool(full,"truncated"))
	testing.expect_value(t,nmu7_str(full,"next_cursor"),fmt.tprintf("%d",kept))
	next,_:=nmu7_call(t,f,"chains.list",fmt.tprintf(`{{"limit":40,"full_descriptions":true,"cursor":"%d"}}`,kept))
	testing.expect(t,next!=nil && len(next["chains"].(json.Array))>0)
}

// Review blocker: a task whose comments alone pass the budget. Following
// next_cursor one task at a time still reaches every task, and the heavy task is
// returned with its comments left for tasks.get.
@(test)
test_nmu7_chains_get_cursor_advances_past_a_task_whose_comments_exceed_the_budget :: proc(t:^testing.T) {
	context.allocator=context.temp_allocator
	f:=mcp_control_fixture(t);defer mcp_control_close(f)
	owner:=domain.User_ID(f.state.vector.request.owner)
	now:=mcp_test_now(nil)
	for i in 0..<3 {
		task_id:=domain.Task_ID(fmt.tprintf("task_heavy_%d",i))
		_,ok,_:=iface.taskchain_save_task(&f.trepo,{task_id=task_id,chain_id="chain_fixture",owner_user_id=owner,title="Heavy",description="d",state=.Ready,brief_json="{}",created_at=now,updated_at=now})
		testing.expect(t,ok)
		if i!=1 do continue
		for j in 0..<40 {
			_,cok,_:=iface.taskchain_save_comment(&f.trepo,{comment_id=fmt.tprintf("cmt_heavy_%02d",j),task_id=task_id,chain_id="chain_fixture",owner_user_id=owner,body=strings.repeat("h",3000),created_at=now,updated_at=now})
			testing.expect(t,cok)
		}
	}
	seen:=make(map[string]bool)
	cursor:=""
	heavy_marked:=false
	for step in 0..<8 {
		args:=`{"chain_id":"chain_fixture","task_limit":1,"include_comments":true}` if cursor=="" else fmt.tprintf(`{{"chain_id":"chain_fixture","task_limit":1,"include_comments":true,"task_cursor":"%s"}}`,cursor)
		page,_:=nmu7_call(t,f,"chains.get",args)
		if page==nil do return
		tasks:=page["tasks"].(json.Array)
		if !testing.expectf(t,len(tasks)==1,"step %d: %d tasks",step,len(tasks)) do return
		id:=nmu7_str(tasks[0].(json.Object),"task_id")
		seen[id]=true
		if id=="task_heavy_1" do heavy_marked=nmu7_bool(page,"comments_truncated")
		next,more:=page["next_cursor"].(json.String)
		if !more do break
		testing.expectf(t,string(next)!=cursor,"next_cursor %s did not advance",next)
		cursor=string(next)
	}
	testing.expect_value(t,len(seen),4)
	testing.expect(t,heavy_marked,"the heavy task's comments are marked as left out")
}

// U6: a draft chain's coordinator runs; the reply and the tool texts say so.
@(test)
test_nmu7_draft_chain_wording_matches_what_runs :: proc(t:^testing.T) {
	context.allocator=context.temp_allocator
	note:=mcp_chain_create_state_note({chain_id="chain_a",publish_state="draft"},"")
	testing.expect(t,strings.contains(note,"coordinator is running") && strings.contains(note,"publishes the chain"))
	testing.expect(t,strings.contains(mcp_chain_create_state_note({chain_id="chain_a",publish_state="draft",pending_start="remote_bridge"},""),"pending_start"))
	testing.expect_value(t,mcp_chain_create_state_note({chain_id="chain_a",publish_state="published"},""),"")
	testing.expect_value(t,mcp_chain_create_state_note({publish_state="draft"},""),"")
	// Review blocker: a launch error never comes with "the coordinator is running"
	// (mcp_chain_create.odin returns the chain with these codes).
	not_started:=mcp_chain_create_state_note({chain_id="chain_a",publish_state="draft"},"coordinator_launch_not_dispatched")
	testing.expect(t,!strings.contains(not_started,"is running") && strings.contains(not_started,"was not started") && strings.contains(not_started,"instances.get"))
	unconfirmed:=mcp_chain_create_state_note({chain_id="chain_a",publish_state="draft"},"coordinator_launch_unconfirmed")
	testing.expect(t,!strings.contains(unconfirmed,"is running now") && strings.contains(unconfirmed,"not confirmed") && strings.contains(unconfirmed,"instances.get"))
	testing.expect_value(t,mcp_chain_create_state_note({chain_id="chain_a",publish_state="draft"},"request_failed"),"")
	tools:=mcp_argument_tools(t)
	for tool in tools {
		switch tool.name {
		case "chains.list","chains.get","chains.create":
			testing.expectf(t,!strings.contains(tool.description,"runs nothing"),"%s still says a draft runs nothing",tool.name)
			testing.expectf(t,strings.contains(tool.description,"coordinator") && strings.contains(tool.description,"publishes the chain"),"%s does not say what runs while draft",tool.name)
		}
	}
}
