package http

import "base:runtime"
import "core:encoding/json"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import work_delivery "odin_test:hub/service/work_delivery"

WORK_DELIVERY_DETAILS_ROUTE :: "/api/v1/task-chains/*/directories/*/vcs/delivery-details"

chain_directory_handle_vcs_delivery_details :: proc(ctx: rawptr, req: Request) -> Response {
	result, ok, err := directory_vcs_relay((^Bridge_Handlers)(ctx),req,Project_Vcs_Command{
		command_type="vcs_delivery_details",
	})
	if !ok do return respond_error(err,req.request_id)
	return respond_success(result,req.request_id,auth_ctx_server_time(req))
}

directory_delivery_details :: proc(h: ^Bridge_Handlers, req: Request, auth: contracts.Auth_Context, chain: domain.Task_Chain_ID, dir: domain.Task_Chain_Directory, bridge: domain.Bridge, online: bool) -> (string, bool, domain.Domain_Error) {
	task := query_value(req.query,"task_id")
	orphans := query_value(req.query,"orphans")
	if (task!="" && (!work_delivery.valid_text(task,128) || orphans!="")) ||
	   (task=="" && orphans!="1") || query_value(req.query,"worktree_path")!="" {
		return "",false,work_delivery.invalid("select task_id or orphans=1 for the registered directory")
	}
	if h.work_delivery==nil || h.work_delivery.reads==nil || h.work_delivery.reads.directory_details==nil {
		return "",false,domain.domain_error(.Internal_Error,"directory delivery details are not configured")
	}
	repo := h.work_delivery.reads
	saved, err := repo.directory_details(repo.ctx,auth.user_id,string(chain),dir.directory_id,bridge.bridge_id,task)
	if err.code!=.None do return "",false,err
	reply := domain.Work_Detail_Cache_Reply{status="unavailable",unavailable_reason="not_cached"}
	bridge_result: string
	defer delete(bridge_result,runtime.default_allocator())
	if !online {
		reply.unavailable_reason="bridge_offline"
	} else {
		cmd := Project_Vcs_Command{command_type="vcs_delivery_details",directory_id=dir.directory_id,task_id=task,orphans=orphans=="1"}
		result, ok, command_err := project_vcs_send(h,bridge.bridge_id,cmd,dir.path)
		bridge_result=result
		if ok && len(result)<=1024*1024 {
			parsed: domain.Work_Detail_Cache_Reply
			if json.unmarshal_string(result,&parsed,allocator=context.temp_allocator)==nil && parsed.type=="vcs_delivery_details_result" {
				if parsed.status=="ok" && len(parsed.refs)<=domain.WORK_DETAILS_REF_LIMIT && len(parsed.orphans)<=domain.WORK_DETAILS_ORPHAN_LIMIT {
					reply=parsed
					reply.unavailable_reason=nil
				} else if why, found := parsed.unavailable_reason.?; found && why=="unsupported_vcs" {
					reply.unavailable_reason=why
				}
			}
		} else if command_err.code==.Bridge_Offline {
			reply.unavailable_reason="bridge_offline"
		}
	}
	body, encoded := delivery_details_json(saved,reply,bridge.bridge_id,orphans=="1")
	if !encoded do return "",false,domain.domain_error(.Internal_Error,"could not encode directory delivery details")
	return body,true,{}
}

delivery_details_json :: proc(saved: domain.Work_Detail_Saved, reply: domain.Work_Detail_Cache_Reply, bridge_id: string, orphans: bool) -> (string, bool) {
	if orphans {
		out := struct {
			v: int,
			status: string,
			unavailable_reason, as_of: Maybe(string),
			orphans: []domain.Work_Detail_Orphan,
		}{v=1,status=reply.status,unavailable_reason=reply.unavailable_reason,as_of=reply.as_of,orphans=[]domain.Work_Detail_Orphan{}}
		if reply.status=="ok" && saved.clone_id!="" {
			out.orphans=make([]domain.Work_Detail_Orphan,len(reply.orphans),context.temp_allocator)
			for row, i in reply.orphans {
				out.orphans[i]=row
				out.orphans[i].clone_id=saved.clone_id
				out.orphans[i].bridge_id=bridge_id
			}
		} else if reply.status=="ok" {
			out.status,out.unavailable_reason,out.as_of="unavailable","not_cached",nil
		}
		data, err := json.marshal(out,allocator=context.temp_allocator)
		return string(data),err==nil
	}

	cached := make(map[string]domain.Work_Detail_Ref,len(reply.refs),context.temp_allocator)
	if reply.status=="ok" {
		for row in reply.refs do cached[row.branch]=row
	}
	refs := make([]domain.Work_Detail_Ref,len(saved.refs),context.temp_allocator)
	matched := false
	for ref, i in saved.refs {
		out := domain.Work_Detail_Ref{head_sha=ref.head_sha}
		if ref.reported_at!="" do out.as_of=ref.reported_at
		if row, exists := cached[ref.branch]; exists && row.head_sha==ref.head_sha {
			out=row
			matched=true
		}
		out.clone_id,out.bridge_id,out.branch=saved.clone_id,bridge_id,ref.branch
		out.cross_copy=ref.cross_copy
		refs[i]=out
	}
	status, why, stamp := reply.status,reply.unavailable_reason,reply.as_of
	if status=="ok" && len(refs)>0 && !matched {
		status,why,stamp="unavailable","not_cached",nil
	}
	out := struct {
		v: int,
		status: string,
		unavailable_reason, as_of: Maybe(string),
		refs: []domain.Work_Detail_Ref,
	}{1,status,why,stamp,refs}
	data, err := json.marshal(out,allocator=context.temp_allocator)
	return string(data),err==nil
}
