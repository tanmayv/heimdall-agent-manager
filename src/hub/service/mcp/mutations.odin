package mcp

import iface "odin_test:hub/repository/iface"
import vd "odin_test:hub/service/vault_directory"
import tc "odin_test:hub/service/taskchain"
import tv2 "odin_test:hub/service/taskv2"
import domain "odin_test:hub/domain"
import "core:encoding/json"
import auth "odin_test:hub/service/auth"
import "core:crypto"
import "core:slice"

// Used only INSIDE the native task transaction, with authority and directory
// readers on that same connection. Replays also require a live original grant.
control_write_authorized :: proc(tx:iface.MCP_Transaction,s:^Delegation_Service,directory:^vd.Service,raw:string,expected:Access_View,tool:string)->string {
	c,opened:=credential_open(s.keys,raw,"access")
	defer credential_claims_wipe(&c)
	if !opened do return "invalid_token"
	op:=Access_Check{service=s,directory=directory,raw=raw,claims=c}
	if err:=access_transaction(tx,&op);err.code!=.None do return "request_failed"
	if !op.ok do return "invalid_token"
	if !access_same(expected,op.view) do return "decryption_unavailable"
	if !scope_allows_tool(op.view.scope,tool) do return "scope_missing"
	return ""
}
Control_Comment_Proc :: proc(ctx:rawptr,raw:string,view:Access_View,chain_id,task_id,request_id,digest,body:string)->(comment_id,error:string)

Control_Task_Command :: struct {
	tool,request_id,digest,expected_revision,action,reason:string,
	runner:string, // tasks.create/update: bridge, external or "" (the assignee's row decides)
	chain_id:domain.Task_Chain_ID,
	task_id:domain.Task_ID,
	create:tc.Create_Task_Input,
	update:tc.Update_Task_Input,
	fleet:tc.Upsert_Fleet_Input,
	caps:tc.Update_Chain_Input, // chains.configure action caps (REQ-SCHED-34)
	edit:tc.Update_Chain_Input, // chains.update title/description
	work_revision:i64, // chains.update action complete
	summary:string,
	applied_fields:[]string,
}
Control_Task_Mutate_Proc :: proc(ctx:rawptr,raw:string,view:Access_View,command:Control_Task_Command)->(result_id,error:string)

// Replayable public operation snapshot. No human prose or encrypted body is
// copied into a receipt; detailed blockers remain in the scoped task read.
Control_Mutation_Result :: struct {
	resource_id,chain_id,task_id,state,publish_state,revision,status:string,
	changed,checkpoint_requested,blocked:bool,
	applied_fields,actions,reasons:[]string,
	// Task tools: who works the task now, and whether a bridge runs that agent
	// or an external agent does the work.
	assignee_agent_id:string `json:"assignee_agent_id,omitempty"`,
	runner:string `json:"runner,omitempty"`,
}

// What one task waits for. Workflow stages keep their edges in the legacy table;
// every other edge is an active work dependency, which may also name a workflow
// run. Removed work dependencies are provenance only and are left out.
Control_Task_Dependencies :: struct {
	stage:[]domain.Task_Dependency,
	work:[]domain.Work_Dependency,
}
control_task_dependencies :: proc(s:^Control_Service,task:domain.Task)->(Control_Task_Dependencies,bool) {
	stage,err:=iface.taskchain_list_dependencies_by_task(s.chains.repo,task.task_id,task.owner_user_id)
	if err.code!=.None do return {},false
	edges,werr:=iface.taskchain_list_work_dependencies_by_dependent(s.chains.repo,task.chain_id,task.owner_user_id,tv2.task_item_ref(task.task_id))
	if werr.code!=.None do return {},false
	work:=make([dynamic]domain.Work_Dependency,0,len(edges),context.temp_allocator)
	for edge in edges do if edge.removed_at=="" do append(&work,edge)
	return {stage,work[:]},true
}
// depends_on as tasks.create and tasks.update take it: task ids, each once.
control_task_depends_on :: proc(s:^Control_Service,task:domain.Task)->(json.Array,bool) {
	deps,ok:=control_task_dependencies(s,task)
	if !ok do return nil,false
	ids:=make([dynamic]string,0,len(deps.stage)+len(deps.work),context.temp_allocator)
	for dep in deps.stage do if !slice.contains(ids[:],string(dep.depends_on_task_id)) do append(&ids,string(dep.depends_on_task_id))
	for edge in deps.work do if edge.prerequisite.kind==domain.WORK_ITEM_TASK && !slice.contains(ids[:],edge.prerequisite.id) do append(&ids,edge.prerequisite.id)
	out:=make(json.Array,0,len(ids),context.temp_allocator)
	for id in ids do append(&out,json.String(id))
	return out,true
}

// An opaque content revision covers native edits too, including same-timestamp
// updates. Checking only updated_at or the chain's topology revision loses edits.
control_task_revision :: proc(s:^Control_Service,task:domain.Task)->(string,bool) {
	deps,ok:=control_task_dependencies(s,task)
	if !ok do return "",false
	fleet,ferr:=iface.taskchain_list_fleets_by_chain(s.chains.repo,task.chain_id,task.owner_user_id)
	if ferr.code!=.None do return "",false
	encoded,eerr:=json.marshal(struct {task:domain.Task,dependencies:Control_Task_Dependencies,fleet:[]domain.Task_Chain_Fleet}{task,deps,fleet},allocator=context.temp_allocator)
	defer if len(encoded)>0 do crypto.zero_explicit(raw_data(encoded),len(encoded))
	if eerr!=nil do return "",false
	return auth.sha256_hex(string(encoded)),true
}
