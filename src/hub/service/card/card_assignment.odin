package card

import "core:encoding/json"
import "core:fmt"
import "core:strings"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import agent "odin_test:hub/service/agent"
import taskv2 "odin_test:hub/service/taskv2"

assign_attention_card :: proc(s: ^Card_Service, auth: contracts.Auth_Context, id: domain.Card_ID, input: contracts.Attention_Assign_Input) -> (domain.Attention_Assignment, domain.Domain_Error) {
	if !contracts.is_user_auth(auth) do return {}, domain.domain_error(.Forbidden, "only the user may assign an attention card")
	if s == nil || s.taskchains == nil do return {}, domain.domain_error(.Internal_Error, "attention assignment is unavailable")
	return taskv2.attention_assign(s.taskchains.engine, auth, id, input, s, assignment_source)
}

take_back_attention_card :: proc(s: ^Card_Service, auth: contracts.Auth_Context, id: domain.Card_ID, input: contracts.Attention_Take_Back_Input) -> (domain.Attention_Assignment, domain.Domain_Error) {
	if !contracts.is_user_auth(auth) do return {}, domain.domain_error(.Forbidden, "only the user may take back an attention card")
	if s == nil || s.taskchains == nil do return {}, domain.domain_error(.Internal_Error, "attention assignment is unavailable")
	return taskv2.attention_take_back(s.taskchains.engine, auth, id, input.request_id)
}

@(private = "file")
assignment_source :: proc(ctx: rawptr, auth: contracts.Auth_Context, id: domain.Card_ID) -> (taskv2.Attention_Assignment_Source, domain.Domain_Error) {
	s := (^Card_Service)(ctx)
	owner := domain.User_ID(auth.user_id)
	item: Attention_Item
	if strings.has_prefix(string(id), "blk:") {
		for blk in agent.list_owner_blockers(s.agents, auth.user_id) {
			if blk.blocker_id != strings.trim_prefix(string(id), "blk:") do continue
			item = attention_blocker_item(blk)
			break
		}
		if item.card.card_id == "" do return {}, domain.domain_error(.Not_Found, "the prompt is no longer active")
	} else {
		c, exists, err := iface.card_get(s.cards, id)
		if !exists || c.owner_user_id != owner {
			if err.code != .None && err.code != .Not_Found do return {}, err
			return {}, domain.domain_error(.Not_Found, "card not found")
		}
		if c.status != domain.CARD_STATUS_PENDING && c.status != domain.CARD_STATUS_SNOOZED do return {}, domain.domain_error(.Conflict, "the card is no longer open")
		if ok, _ := evaluate_guard(s, owner, c); !ok do return {}, domain.domain_error(.Conflict, "the card changed; reload it")
		if c.provider == domain.CARD_PROVIDER_MESSAGE_OPTIONS {
			refs := c.action_refs_json
			msg, current, _, read_err := iface.attention_latest_actionable_message(s.attention_repo, owner, attention_json_field(refs, "agent_instance_id"))
			if read_err.code != .None do return {}, read_err
			if !current || msg.message_id != attention_json_field(refs, "message_id") do return {}, domain.domain_error(.Conflict, "the question is no longer current")
		}
		item = attention_item_for(c, {})
	}
	attention_attach_display(s, owner, &item, false)
	c := item.card
	refs := c.action_refs_json
	source := taskv2.Attention_Assignment_Source{
		chain_id=domain.Task_Chain_ID(attention_json_field(refs,"chain_id")), marker=assignment_marker(c),
		fix=item.type == "fix", review=c.kind == domain.CARD_KIND_TASK && item.type == "approve",
	}
	// Only trusted task-backed projections can confer Fix work targeting.
	if c.provider == domain.CARD_PROVIDER_TASK_VALIDATION || c.provider == CARD_PROVIDER_TASK_PLACEMENT {
		source.task_id = domain.Task_ID(attention_json_field(refs,"task_id"))
	}
	if source.chain_id == "" {
		if conv := attention_json_field(refs, "conversation_id"); conv != "" && s.content != nil {
			if conversation, exists, _ := iface.content_get_conversation(s.content.content, conv); exists && conversation.owner_user_id == owner {
				source.chain_id = domain.Task_Chain_ID(conversation.chain_id)
			}
		}
	}
	if source.chain_id == "" && s.agents != nil {
		id := attention_json_field(refs, "agent_instance_id")
		if id == "" && c.kind == domain.CARD_KIND_APPROVAL && s.content != nil {
			from, found, e := iface.content_action_card_sender(s.content.content, owner, string(c.card_id))
			if e.code != .None && e.code != .Not_Found do return {}, e
			if found do id = from
		}
		if id != "" {
			if inst, exists, _ := iface.agent_get_instance(s.agents.agents, id); exists {
				defer domain.agent_instance_destroy(&inst)
				if inst.owner_user_id == owner do source.chain_id = domain.Task_Chain_ID(inst.chain_id)
			}
		}
	}
	// Keep the brief bounded. Do not copy tool input, sealed chat text or a
	// plan into it. Existing source access rules still govern the references.
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintfln(&b, "%s", item.ask.headline if item.ask.headline != "" else attention_display_line(c.title, "Investigate this attention item"))
	for line in item.ask.gist do fmt.sbprintfln(&b, "%s", line)
	for option in item.ask.options do fmt.sbprintfln(&b, "- %s (option ID: %s)", option.label, option.id)
	for link in item.ask.links do fmt.sbprintfln(&b, "%s: %s", link.label, link.ref)
	for pin in item.plan_refs do fmt.sbprintfln(&b, "Plan: facet:%s:%d:%s", pin.task_id, pin.attempt_no, pin.kind)
	if memory := attention_json_field(refs,"memory_id"); memory != "" do fmt.sbprintfln(&b, "Memory proposal: %s", memory)
	if prompt := attention_json_field(refs,"blocker_id"); prompt != "" do fmt.sbprintfln(&b, "Prompt reference: %s", prompt)
	if len(item.ask.options) > 0 do fmt.sbprintln(&b, "If recommending a listed option, set recommended to its exact option ID in the structured ask.")
	source.targets = card_assignment_targets(c)
	source.brief = strings.to_string(b)
	return source, {}
}

assignment_marker :: proc(c: domain.Card) -> string {
	return c.source_marker if c.source_marker != "" else c.attention_since
}

Attention_Assignment_View :: struct {
	request_id, status, agent_name, work_task_id: string,
	recommendation: string `json:"recommendation,omitempty"`,
	recommended_option_id: string `json:"recommended_option_id,omitempty"`,
}

attention_assignment_view :: proc(s: ^Card_Service, a: domain.Attention_Assignment) -> Attention_Assignment_View {
	recommendation := taskv2.attention_assignment_details(s.taskchains.engine, a)
	if recommendation != "" && !domain.is_vault_armored(recommendation) {
		display := contracts.user_ask_fallback("Agent recommendation", recommendation)
		if len(display.gist) > 0 do recommendation = display.gist[0]
	}
	return {
		request_id=a.request_id, status=a.status,
		agent_name=attention_display_name(a.agent_name, "Agent"),
		work_task_id=string(a.work_task_id),
		recommendation=recommendation,
		recommended_option_id=taskv2.attention_assignment_option(s.taskchains.engine, a),
	}
}

attention_lookup_assignment :: proc(s: ^Card_Service, owner: domain.User_ID, c: domain.Card) -> (domain.Attention_Assignment, bool, domain.Domain_Error) {
	if s.taskchains == nil || s.taskchains.engine == nil do return {}, false, {}
	rows, err := iface.attention_assignment_list(s.taskchains.repo, owner, .Card, string(c.card_id), false)
	if err.code != .None || len(rows) == 0 do return {}, false, err
	a := rows[0]
	return a, (a.status == "assigned" || a.status == "returned") && (a.source_marker == assignment_marker(c) || a.fix && a.status == "assigned"), {}
}

// Use the same argument reader as the executor, including its legacy aliases.
// An agent can create another card, but it cannot use that card to exercise
// the decision it was assigned to recommend on.
card_assignment_targets :: proc(c: domain.Card) -> []domain.Attention_Assignment_Target {
	targets := make([dynamic]domain.Attention_Assignment_Target, context.temp_allocator)
	if id := attention_json_field(c.action_refs_json, "task_id"); id != "" do append(&targets, domain.Attention_Assignment_Target{kind="task", id=id})
	if id := attention_json_field(c.action_refs_json, "memory_id"); id != "" do append(&targets, domain.Attention_Assignment_Target{kind="memory", id=id})
	if c.provider == domain.CARD_PROVIDER_MEMORY_PROPOSAL && strings.has_prefix(string(c.card_id), "crd_mem_") {
		append(&targets, domain.Attention_Assignment_Target{kind="memory", id=strings.trim_prefix(string(c.card_id), "crd_mem_")})
	}
	value, err := json.parse_string(c.operations_json, allocator=context.temp_allocator)
	if err != .None do return targets[:]
	arr, array := value.(json.Array)
	if !array do return targets[:]
	for v in arr {
		op, object := v.(json.Object)
		if !object do continue
		name := json_obj_string(op, "op")
		switch name {
		case "task.review", "task.answer", "agent.start":
			if id := op_arg_string(op, "task_id"); id != "" do append(&targets, domain.Attention_Assignment_Target{kind="task", id=id, review=name == "task.review"})
		case "memory.approve", "memory.reject", "memory.update", "memory.archive", "memory.delete":
			id := op_arg_string(op, "memory_id")
			if id == "" do id = op_arg_string(op, "id")
			if id != "" do append(&targets, domain.Attention_Assignment_Target{kind="memory", id=id})
		}
	}
	return targets[:]
}

card_assignment_guard :: proc(s: ^Card_Service, auth: contracts.Auth_Context, c: domain.Card) -> domain.Domain_Error {
	if auth.kind != .Instance_Token || s == nil || s.taskchains == nil || s.taskchains.repo == nil || s.taskchains.repo.assignments.list == nil do return {}
	inst, found, err := iface.agent_get_instance(s.taskchains.agents, auth.agent_instance_id)
	if !found do return err if err.code != .None else domain.domain_error(.Forbidden, "card actor instance not found")
	defer domain.agent_instance_destroy(&inst)
	if inst.owner_user_id != c.owner_user_id || inst.agent_id == "" do return domain.domain_error(.Forbidden, "card actor does not have a matching agent identity")
	open, read_err := iface.attention_assignment_list(s.taskchains.repo, c.owner_user_id, .Agent, inst.agent_id)
	if read_err.code != .None do return read_err
	if len(open) == 0 do return {}
	targets := card_assignment_targets(c)
	denied := domain.domain_error(.Forbidden, "the assigned agent may recommend but cannot decide this card", `{"code":"assigned_agent_cannot_decide"}`)
	for a in open {
		if a.card_id == c.card_id do return denied
		if a.source_task_id != "" {
			for target in targets do if target.kind == "task" && target.id == string(a.source_task_id) do return denied
		}
		if len(targets) == 0 do continue
		for original_target in taskv2.attention_assignment_targets(a.decision_targets_json) {
			for target in targets do if target.kind == original_target.kind && target.id == original_target.id do return denied
		}
	}
	return {}
}

// Reject/discard and an empty accept have no existing unit of work. Serialize
// their final guard and status write with Assign for instance callers only.
Card_Assigned_Mutation :: proc(s: ^Card_Service, auth: contracts.Auth_Context, c: domain.Card, decision: Card_Decision) -> (domain.Card, bool, domain.Domain_Error)

card_assignment_mutate :: proc(s: ^Card_Service, auth: contracts.Auth_Context, c: domain.Card, decision: Card_Decision, run: Card_Assigned_Mutation) -> (domain.Card, bool, domain.Domain_Error) {
	if auth.kind != .Instance_Token || s.uow_factory == nil {
		if e := card_assignment_guard(s, auth, c); e.code != .None do return {}, false, e
		return run(s, auth, c, decision)
	}
	u, begun, err := iface.unit_of_work_begin(s.uow_factory)
	if !begun do return {}, false, err
	if e := card_assignment_guard(s, auth, c); e.code != .None {
		iface.unit_of_work_rollback(&u)
		return {}, false, e
	}
	result, ok, e := run(s, auth, c, decision)
	if !ok {
		iface.unit_of_work_rollback(&u)
		return {}, false, e
	}
	if committed, commit_err := iface.unit_of_work_commit(&u); !committed do return {}, false, commit_err
	return result, true, {}
}
