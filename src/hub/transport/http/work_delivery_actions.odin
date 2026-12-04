package http

import "core:crypto/hash"
import "core:encoding/hex"
import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:sync"
import "core:time"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import bridge_runtime "odin_test:hub/service/bridge_runtime"
import project_service "odin_test:hub/service/project"
import taskv2 "odin_test:hub/service/taskv2"
import work_delivery "odin_test:hub/service/work_delivery"

ticket_preview_sequence: u64

Ticket_Git_Relay :: #type proc(registry: ^project_service.Bridge_Runtime_Registry, bridge: string, cmd: contracts.Work_Delivery_Git_Command) -> (contracts.Work_Delivery_Git_Result, domain.Domain_Error)

ticket_git_relay :: proc(registry: ^project_service.Bridge_Runtime_Registry, bridge: string, cmd: contracts.Work_Delivery_Git_Command) -> (contracts.Work_Delivery_Git_Result, domain.Domain_Error) {
	body, err := json.marshal(cmd,allocator=context.temp_allocator)
	if err!=nil do return {},domain.domain_error(.Internal_Error,"could not encode ticket action")
	raw, ok, refusal := bridge_runtime.send_runtime_command_wait(registry,project_service.Runtime_Command{
		bridge_id=bridge,command_id=cmd.command_id,body_json=string(body),
	},120_000)
	if !ok do return {},refusal
	result: contracts.Work_Delivery_Git_Result
	if json.unmarshal(transmute([]byte)raw,&result,allocator=context.temp_allocator)!=nil ||
		result.type!="work_delivery_git_result" || result.command_id!=cmd.command_id ||
		(result.ok && result.code!="") || (!result.ok && !work_delivery.valid_text(result.code,64)) {
		return {},domain.domain_error(.Internal_Error,"invalid ticket action result")
	}
	return result,{}
}

ticket_action_reply :: proc(req: Request, result: work_delivery.Action_Result, err: domain.Domain_Error) -> Response {
	if err.code!=.None do return respond_error(err,req.request_id)
	body, enc_err := json.marshal(result,allocator=context.temp_allocator)
	if enc_err!=nil do return respond_error(domain.domain_error(.Internal_Error,"could not encode ticket action result"),req.request_id)
	return respond_success(string(body),req.request_id,auth_ctx_server_time(req))
}

work_delivery_owner_action_handler :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Taskchain_Handlers)(ctx)
	auth, ok, refusal := require_auth_any(h.auth,req)
	if !ok do return refusal
	if !contracts.is_interactive_browser_auth(auth) {
		return respond_error(domain.domain_error(.Forbidden,"an interactive owner session is required"),req.request_id)
	}
	task := strings.trim_suffix(strings.trim_prefix(req.path,"/api/v1/tasks/"),"/owner-action")
	input: work_delivery.Action_Input
	if len(req.body)>32_768 || json.unmarshal(transmute([]byte)req.body,&input,allocator=context.temp_allocator)!=nil || !work_delivery.valid_text(task,128) {
		return respond_error(work_delivery.invalid("invalid ticket action"),req.request_id)
	}
	if input.action=="send_for_review" || input.action=="complete" {
		r,err := taskv2.owner_workflow_action(h.task_engine,auth,task,input)
		return ticket_action_reply(req,r,err)
	}
	r,err := ticket_git_action(h,auth.user_id,task,input)
	return ticket_action_reply(req,r,err)
}

ticket_git_action :: proc(h: ^Taskchain_Handlers, owner, task: string, input: work_delivery.Action_Input) -> (work_delivery.Action_Result, domain.Domain_Error) {
	if err := work_delivery.validate_git_action(input); err.code!=.None do return {},err
	if h.work_delivery==nil || h.work_delivery.reads==nil do return {},domain.domain_error(.Internal_Error,"ticket actions unavailable")
	repo := h.work_delivery.reads
	key: domain.Work_Action_Receipt
	if !input.preview {
		receipt, err := work_delivery.action_key(owner,task,input)
		if err.code!=.None do return {},err
		key=receipt
		if replay,found,replay_err := work_delivery.action_replay(repo,key); found || replay_err.code!=.None do return replay,replay_err
	}
	place, place_err := repo.action_placement(repo.ctx,owner,task)
	if place_err.code!=.None do return {},place_err
	branch := strings.trim_prefix(place.branch,"refs/heads/")
	// Bind approval to the full placement without exposing a local path.
	placement, _ := json.marshal(place,allocator=context.temp_allocator)
	sum: [32]byte
	hash.hash_string_to_buffer(.SHA256,string(placement),sum[:])
	binding := string(hex.encode(sum[:],context.temp_allocator))
	if !input.preview && input.action!="commit" && (input.bridge!=binding || input.branch!=branch) {
		return {},domain.domain_error(.Conflict,"ticket placement changed; confirm again")
	}
	command_id: string
	if input.preview {
		command_id=fmt.tprintf("cmd_ticket_preview_%d_%d",time.to_unix_nanoseconds(time.now()),sync.atomic_add(&ticket_preview_sequence,1))
	}
	if !input.preview {
		key.bridge,key.branch,key.target=place.bridge,branch,input.target
		key.requested_at=time.to_unix_nanoseconds(time.now())/1_000_000
		reserved, err := repo.action_reserve(repo.ctx,key)
		if err.code!=.None do return {},err
		if !reserved {
			replay,found,replay_err := work_delivery.action_replay(repo,key)
			if found || replay_err.code!=.None do return replay,replay_err
			return {},domain.domain_error(.Not_Found,"ticket not found")
		}
		// One durable reservation, one relay. Ambiguous results are not retried.
		hash.hash_string_to_buffer(.SHA256,strings.concatenate({key.owner,"\x00",key.task,"\x00",key.request_id},context.temp_allocator),sum[:])
		command_id=fmt.tprintf("cmd_ticket_%s",string(hex.encode(sum[:],context.temp_allocator)))
	}
	run := h.ticket_git_relay
	if run==nil do run=ticket_git_relay
	result, relay_err := run(h.bridge_runtime_registry,place.bridge,contracts.Work_Delivery_Git_Command{
		type="work_delivery_git",command_id=command_id,root=place.root,branch=branch,
		destination=place.destination,action=input.action,target=input.target,message=input.message,preview=input.preview,
	})
	if relay_err.code!=.None do return {},relay_err
	if !input.preview {
		if err := repo.action_finish(repo.ctx,key,result.code); err.code!=.None do return {},err
		// Keep replay identical, even if a changed target was discovered by Git.
		return {ok=result.ok,code=result.code,branch=branch,target=input.target},{}
	}
	return {ok=result.ok,code=result.code,bridge=binding,branch=branch,target=result.target},{}
}
