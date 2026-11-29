package card

import "core:encoding/json"
import "core:strings"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"

created_approval_refs :: proc(s: ^Card_Service, auth: contracts.Auth_Context, owner: domain.User_ID, provider, guard: string) -> string {
	if domain.card_kind_for_provider(provider) != domain.CARD_KIND_APPROVAL do return ""
	refs: struct {
		chain_id, agent_instance_id, task_id: string,
	}
	if auth.kind == .Instance_Token && s.agents != nil {
		if inst, found, _ := iface.agent_get_instance(s.agents.agents, auth.agent_instance_id); found && inst.owner_user_id == owner {
			refs.chain_id = inst.chain_id
			refs.agent_instance_id = inst.agent_instance_id
		}
	}
	if id := attention_json_field(guard, "task_id"); id != "" && s.taskchains != nil {
		if task, found, _ := iface.taskchain_get_task(s.taskchains.repo, domain.Task_ID(id)); found && task.owner_user_id == owner {
			refs.chain_id = string(task.chain_id)
			refs.task_id = id
		}
	}
	raw, err := json.marshal(refs, allocator = context.temp_allocator)
	return string(raw) if err == nil else ""
}

// Validate new action proposals at the HTTP write boundary. Already persisted
// operations remain executable under their original validation and guards.
validate_action_labels :: proc(raw: string) -> bool {
	if strings.trim_space(raw) == "" do return true
	value, err := json.parse_string(raw, allocator = context.temp_allocator)
	if err != nil do return false
	ops, ok := value.(json.Array)
	if !ok do return false
	for op in ops {
		obj, is_object := op.(json.Object)
		if !is_object do return false
		label := strings.trim_space(json_obj_string(obj, "label"))
		if label == "" || domain.is_vault_armored(label) do return false
	}
	return true
}
