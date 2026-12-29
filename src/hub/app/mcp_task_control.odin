package app

import sqlite "odin_test:hub/repository/sqlite"
import iface "odin_test:hub/repository/iface"
import domain "odin_test:hub/domain"
import agent "odin_test:hub/service/agent"
import mcp "odin_test:hub/service/mcp"
import vd "odin_test:hub/service/vault_directory"
import tc "odin_test:hub/service/taskchain"
import contracts "odin_test:contracts"

MCP_Task_Authority :: struct {conn:^sqlite.Conn,directory:^vd.Service}
mcp_task_authority :: proc(ctx:rawptr,grant:domain.MCP_Record)->(bool,domain.Domain_Error) {
	op:=(^MCP_Task_Authority)(ctx)
	impl:sqlite.User_Repo_SQLite
	repo:=sqlite.new_user_repository(&impl,op.conn)
	user,found,err:=iface.user_get_by_id(&repo,domain.User_ID(grant.owner))
	if err.code!=.None do return false,err
	if !found || user.status!=.Active do return false,{}
	return mcp.delegation_vault_authority(op.directory,grant)
}

mcp_comment_task :: proc(ctx:rawptr,raw:string,view:mcp.Access_View,chain_id,task_id,request_id,digest,body:string)->(string,string) {
	graph:=(^App_Graph)(ctx)
	uow,begun,err:=iface.unit_of_work_begin(&graph.uow_factory)
	if !begun || err.code!=.None do return "","request_failed"
	finished:=false
	defer if !finished do iface.unit_of_work_rollback(&uow)
	// All authority reads, the native mutation, engine events, and receipt share
	// one connection. Nested task-engine effects run only after outer COMMIT.
	impl:sqlite.Vault_Directory_Repo_SQLite
	repo:=sqlite.new_vault_directory_repository(&impl,&graph.db)
	directory:=vd.Service{repo=&repo,clock=&graph.clock}
	authority:=MCP_Task_Authority{conn=&graph.db,directory=&directory}
	service:=graph.mcp_delegation
	service.authority_ctx=&authority;service.authority=mcp_task_authority
	code:=mcp.control_write_authorized(sqlite.mcp_transaction_view(&graph.db),&service,&directory,raw,view,"tasks.comment")
	if code!="" do return "",code
	task,owned,terr:=tc.get_task_for_read(&graph.taskchains,mcp.control_auth(view.owner),domain.Task_ID(task_id))
	if !owned || terr.code!=.None || string(task.chain_id)!=chain_id do return "","not_found"
	prior,result,found,rerr:=sqlite.mcp_receipt_get(&graph.db,view.owner,view.grant,"tasks.comment",request_id)
	if rerr.code!=.None do return "","request_failed"
	if found {
		if prior!=digest do return "","idempotency_conflict"
		return result,""
	}
	chains:=graph.taskchains
	// Native write-through card projection must not run under this outer UOW.
	chains.attention=nil
	// While this connection's external agent holds the task (work.start), the
	// comment is that agent's, so the task shows who wrote it.
	external,_,working:=mcp_work_holder(graph,view,domain.Task_ID(task_id))
	comment,_,ok,cerr:=tc.comment_task(&chains,mcp.control_auth(view.owner),{task_id=domain.Task_ID(task_id),body=body,delegated_client_id=view.client,delegated_grant_id=view.grant,delegated_agent_instance_id=external.agent_instance_id if working else ""})
	if !ok || cerr.code!=.None {
		if cerr.code==.Not_Found || cerr.code==.Forbidden do return "","not_found"
		if cerr.code==.Conflict do return "",mcp_task_error(cerr)
		return "","request_failed"
	}
	if perr:=sqlite.mcp_receipt_put(&graph.db,view.owner,view.grant,"tasks.comment",request_id,digest,string(comment.comment_id));perr.code!=.None do return "","request_failed"
	commit_ok,commit_err:=iface.unit_of_work_commit(&uow)
	// COMMIT consumes the UOW even on failure (SQLite rolls back and frees it).
	finished=true
	if !commit_ok || commit_err.code!=.None do return "","request_failed"
	// The holder logged a milestone: work.pending shows it as recent activity
	// (holder_last_seen_at), so an overlapping run can tell it is still busy (N6).
	if working do agent.touch_external_instance(&graph.agents,domain.User_ID(view.owner),external.agent_instance_id)
	contracts.attention_notify(graph.taskchains.attention,view.owner,contracts.ATTENTION_SOURCE_TASK,task_id)
	return string(comment.comment_id),""
}
