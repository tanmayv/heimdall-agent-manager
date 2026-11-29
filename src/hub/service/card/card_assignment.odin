package card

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
