package work_delivery

import "core:crypto/hash"
import "core:encoding/hex"
import "core:encoding/json"
import "core:strings"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"

Action_Input :: struct {
	request_id, action, bridge, branch, target, message: string,
	preview: bool,
}

Action_Result :: struct {
	ok: bool,
	code, bridge, branch, target: string,
}

action_key :: proc(owner, task: string, input: Action_Input) -> (domain.Work_Action_Receipt, domain.Domain_Error) {
	if !valid_text(task,128) || !valid_text(input.request_id,128) do return {},invalid("ticket and request ID are required")
	data, err := json.marshal(input,allocator=context.temp_allocator)
	if err!=nil do return {},invalid("invalid ticket action")
	digest: [32]byte
	hash.hash_string_to_buffer(.SHA256,string(data),digest[:])
	return {task=task,owner=owner,request_id=input.request_id,action=input.action,
		fingerprint=string(hex.encode(digest[:],context.temp_allocator))},{}
}

action_replay :: proc(repo: ^iface.Work_Delivery_Repository, key: domain.Work_Action_Receipt) -> (Action_Result, bool, domain.Domain_Error) {
	old, found, err := repo.action_find(repo.ctx,key)
	if err.code!=.None || !found do return {},found,err
	if old.fingerprint!=key.fingerprint do return {},true,domain.domain_error(.Conflict,"request ID already belongs to a different action")
	code, finished := old.result.?
	if !finished do return {},true,domain.domain_error(.Conflict,"ticket action result is pending or unknown; inspect delivery before trying again")
	return {ok=code=="",code=code,branch=old.branch,target=old.target},true,{}
}

validate_git_action :: proc(input: Action_Input) -> domain.Domain_Error {
	switch input.action {
	case "commit":
		if input.preview || input.bridge!="" || input.branch!="" || input.target!="" ||
			strings.trim_space(input.message)=="" || len(input.message)>4096 || strings.contains(input.message,"\x00") {
			return invalid("a commit message is required")
		}
	case "push","merge":
		if input.message!="" do return invalid("unexpected commit message")
		if input.preview {
			if input.request_id!="" || input.bridge!="" || input.branch!="" || input.target!="" do return invalid("preview does not accept a confirmation")
		} else if !valid_text(input.bridge,128) || !valid_text(input.branch,255) || !valid_text(input.target,512) {
			return invalid("confirm the branch and target first")
		}
	case: return invalid("unknown ticket action")
	}
	return {}
}
