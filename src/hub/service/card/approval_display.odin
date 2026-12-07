package card

import "core:encoding/json"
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


// Read-time only: legacy operations remain executable and we never write a
// fallback display label into the operation payload or change its guard.
approval_operation_labels :: proc(raw: string) -> []string {
	value, err := json.parse_string(raw, allocator = context.temp_allocator)
	if err != nil do return nil
	ops, ok := value.(json.Array)
	if !ok do return nil
	out := make([dynamic]string, 0, len(ops), context.temp_allocator)
	for op in ops {
		obj, is_object := op.(json.Object)
		if !is_object do continue
		// The batch preview lists each topic once, with its decrypted titles.
		if json_obj_string(obj, "op") == "topic.batch-change" do continue
		label := json_obj_string(obj, "label")
		if domain.is_vault_armored(label) do label = ""
		label = attention_display_line(label, approval_operation_fallback(json_obj_string(obj, "op")))
		append(&out, label)
	}
	return out[:]
}

approval_operation_fallback :: proc(op: string) -> string {
	switch op {
	case "agent.start": return "Start the agent"
	case "agent.prompt": return "Send an agent prompt"
	case "agent.update": return "Update the agent"
	case "agent.delete": return "Delete the agent"
	case "task.review": return "Review the task"
	case "task.answer": return "Answer the task question"
	case "memory.approve": return "Approve the memory"
	case "memory.reject": return "Reject the memory"
	case "memory.update": return "Update the memory"
	case "memory.rescope": return "Move the memory to the selected project, role and agent scope"
	case "memory.delete": return "Delete the memory"
	case "memory.archive": return "Archive the memory"
	case "memory.create": return "Create a memory"
	case APP_LINK_CREATE_OP: return "Create a secret link to an app"
	case "issue.create": return "Create an issue"
	case "task_chain.set_status": return "Change the chain status"
	case "project.update": return "Update the project"
	case "project.delete": return "Delete the project"
	}
	return "Apply the proposed change"
}
