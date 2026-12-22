package card

import "core:encoding/json"
import "core:fmt"
import "core:slice"
import "core:strings"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import taskv2 "odin_test:hub/service/taskv2"
import jsonx "odin_test:lib/jsonx"

Attention_Plan_Ref :: struct {
	label: string,
	task_id: domain.Task_ID,
	attempt_no: int,
	kind: string,
}

// What allowing a sandbox the shared browser means (§5.12); the UI says the same
// sentence: "Grants full control of the shared browser: it can open any page,
// including local and private addresses, and use the browser's signed-in sessions."
ATTENTION_BOUNDARY_BROWSER_RISK := [2]string{
	"Grants full control of the shared browser: it can open any page,",
	"including local and private addresses, and use the browser's signed-in sessions.",
}

// attention_boundary_resource: details.input.resource of a boundary_access item.
@(private = "file")
attention_boundary_resource :: proc(details_json: string) -> string {
	value, err := json.parse_string(details_json, allocator = context.temp_allocator)
	if err != .None do return ""
	root, _ := value.(json.Object)
	input, _ := root["input"].(json.Object)
	resource, _ := input["resource"].(json.String)
	return string(resource)
}

attention_display_line :: proc(text, fallback: string) -> string {
	line := contracts.user_ask_fallback(text, "").headline
	return fallback if line == "Task needs attention" else line
}

// Pass stored vault names through under the existing viewer ACL. Plaintext
// display names that are really raw IDs get a neutral human label.
attention_display_name :: proc(name, fallback: string) -> string {
	if name == "" || strings.has_prefix(name, "vault:") do return name
	if contracts.user_ask_validate({v = 1, headline = name, gist = {"Name"}}) == "" do return name
	return attention_display_line(name, fallback)
}

attention_attach_display :: proc(s: ^Card_Service, owner: domain.User_ID, item: ^Attention_Item, legacy: bool) {
	context.allocator = context.temp_allocator
	if !legacy {
		item.ctx.chain_title = attention_display_name(item.ctx.chain_title, "Task chain")
		item.ctx.agent_name = attention_display_name(item.ctx.agent_name, "Agent")
		item.ctx.project_name = attention_display_name(item.ctx.project_name, "Project")
	}
	c := item.card
	if attach_chat_question(s, owner, item) do return
	if (c.kind == domain.CARD_KIND_TASK || c.kind == domain.CARD_KIND_MEMORY) && domain.is_vault_armored(c.title) {
		item.sealed_title = c.title
	}
	title := c.title
	body := c.rationale
	switch c.kind {
	case domain.CARD_KIND_TASK:
		item.type = "approve"
		badge := attention_json_field(c.details_json, "badge")
		if item.primary_op == "task.answer" {
			item.type = "answer"
		}
		if c.provider == CARD_PROVIDER_TASK_PLACEMENT || item.primary_op == "agent.start" || badge == "merge_conflict" || badge == "budget_exhausted" || badge == "oscillation" || badge == taskv2.RECOVERY_ESCALATED {
			item.type = "fix"
		}
		attention_task_display(s, owner, item, legacy)
		return
	case domain.CARD_KIND_MESSAGE:
		item.type = "answer"
		title = "Answer the agent"
		body = c.title
	case domain.CARD_KIND_APPROVAL:
		item.type = "approve"
		if domain.is_vault_armored(title) do item.sealed_title = title
		title = attention_display_line(title, "Approve the proposed action")
		item.operation_labels = approval_operation_labels(c.operations_json)
	case domain.CARD_KIND_MEMORY:
		item.type = "approve"
		title = attention_display_line(title, "Approve a memory proposal")
		body = attention_json_field(c.details_json, "description")
		if body == "" do body = "Review the proposed memory before saving it."
		if target := attention_json_field(c.details_json, "supersedes"); target != "" {
			// Keep replacements out of bulk approval; show the exact retirement
			// on the standalone card before a user can act.
			body = fmt.tprintf("Approving will supersede %s.", target)
		} else {
			item.memory_group = attention_json_field(c.action_refs_json, "chain_id")
		}
	case domain.CARD_KIND_AUTOMATION:
		// Something to fix: the automation fails on every run until it is.
		item.type = "fix"
		title = attention_display_line(title, "An automation keeps failing")
		body = attention_json_field(c.details_json, "reason_text")
		if body == "" do body = c.rationale
	case ATTENTION_KIND_AGENT_BLOCKER:
		item.type = "allow"
		title = "Allow the agent's request"
		if item.reason == ATTENTION_REASON_TERMINAL_PROMPT do title = "Open the agent terminal"
		if item.reason == "startup" do title = "The agent needs help starting"
		if item.reason == ATTENTION_REASON_BOUNDARY_ACCESS do title = "Sandbox access request"
		body = c.title
	}
	item.ask = contracts.user_ask_fallback(title, body)
	switch c.kind {
	case ATTENTION_KIND_AGENT_BLOCKER:
		if item.reason == "startup" {
			item.ask.options = slice.clone([]contracts.User_Ask_Option{{id = "open", label = "Open agent"}}, context.temp_allocator)
			if item.ask.gist[0] == "Open the task for details." do item.ask.gist[0] = "Open its chat to see how to continue."
		} else if item.reason == ATTENTION_REASON_BOUNDARY_ACCESS {
			// The answer's scope rides on the option id; the UI resolves with
			// {decision, scope}: allow_once|allow_chain|allow_project -> allow, deny -> deny (once).
			// The shared browser is never offered for a whole project (§5.12).
			if attention_boundary_resource(c.details_json) == "browser" {
				item.ask.options = slice.clone([]contracts.User_Ask_Option{
					{id = "allow_once", label = "Allow once"},
					{id = "allow_chain", label = "Allow for this chain"},
					{id = "deny", label = "Deny"},
				}, context.temp_allocator)
				// Always the risk, in two gist lines (each at most USER_ASK_GIST_LINE_MAX).
				item.ask.gist = slice.clone(ATTENTION_BOUNDARY_BROWSER_RISK[:], context.temp_allocator)
			} else {
				item.ask.options = slice.clone([]contracts.User_Ask_Option{
					{id = "allow_once", label = "Allow once"},
					{id = "allow_chain", label = "Allow for this chain"},
					{id = "allow_project", label = "Allow for this project"},
					{id = "deny", label = "Deny"},
				}, context.temp_allocator)
				if item.ask.gist[0] == "Open the task for details." do item.ask.gist[0] = "A sandboxed agent asks to reach something outside its box."
			}
		} else if item.reason == ATTENTION_REASON_TERMINAL_PROMPT {
			item.ask.options = slice.clone([]contracts.User_Ask_Option{{id = "open", label = "Open terminal"}}, context.temp_allocator)
			if item.ask.gist[0] == "Open the task for details." do item.ask.gist[0] = "The agent is waiting for terminal input."
		} else {
			item.ask.options = slice.clone([]contracts.User_Ask_Option{{id = "allow", label = "Allow"}, {id = "deny", label = "Deny"}}, context.temp_allocator)
			if item.ask.gist[0] == "Open the task for details." do item.ask.gist[0] = "The agent is waiting for your permission."
		}
	case domain.CARD_KIND_APPROVAL:
		item.ask.options = slice.clone([]contracts.User_Ask_Option{{id = "approve", label = "Approve"}, {id = "reject", label = "Reject"}}, context.temp_allocator)
		if item.ask.gist[0] == "Open the task for details." do item.ask.gist[0] = "Review the proposed action before approving it."
	case domain.CARD_KIND_MEMORY:
		item.ask.options = slice.clone([]contracts.User_Ask_Option{{id = "approve", label = "Approve"}, {id = "reject", label = "Reject"}}, context.temp_allocator)
		if item.ask.gist[0] == "Open the task for details." do item.ask.gist[0] = "Review the proposed memory before saving it."
	case domain.CARD_KIND_MESSAGE:
		if item.ask.gist[0] == "Open the task for details." do item.ask.gist[0] = "Open the chat to read the question."
	case domain.CARD_KIND_AUTOMATION:
		if item.ask.gist[0] == "Open the task for details." do item.ask.gist[0] = "Its deliveries to the target agent keep failing."
		// What to do, and that the card goes away by itself once runs work.
		next := "Start the agent, or open the automation to check its target." if item.primary_op == "agent.start" else "Open the automation to check its target."
		item.ask.gist = slice.clone([]string{item.ask.gist[0], next, "This clears when a run is delivered."}, context.temp_allocator)
	}
	if c.kind == domain.CARD_KIND_MESSAGE {
		if conv := attention_json_field(c.action_refs_json, "conversation_id"); conv != "" {
			item.ask.links = slice.clone([]contracts.User_Ask_Link{{label = "Chat", ref = fmt.tprintf("chat:%s", conv)}}, context.temp_allocator)
		}
		labels := attention_json_list(c.details_json, "options")
		opts := make([dynamic]contracts.User_Ask_Option, 0, min(len(labels), contracts.USER_ASK_OPTIONS_MAX), context.temp_allocator)
		for label, i in labels[:min(len(labels), contracts.USER_ASK_OPTIONS_MAX)] {
			text := attention_display_line(label, "")
			if text == "" do continue
			opt := contracts.User_Ask_Option{id = fmt.tprintf("%d", i), label = text}
			if contracts.user_ask_validate({v = 1, headline = item.ask.headline, gist = item.ask.gist, options = {opt}}) == "" do append(&opts, opt)
		}
		item.ask.options = opts[:]
	}
}

attention_task_display :: proc(s: ^Card_Service, owner: domain.User_ID, item: ^Attention_Item, legacy: bool) {
	c := item.card
	id := domain.Task_ID(attention_json_field(c.action_refs_json, "task_id"))
	title := c.title
	body := c.rationale
	item.ask = contracts.user_ask_fallback(title, body)
	if id == "" do return
	item.ask.links = slice.clone([]contracts.User_Ask_Link{{label = "Ticket", ref = fmt.tprintf("task:%s", id)}}, context.temp_allocator)
	if s.taskchains == nil || s.taskchains.engine == nil do return
	eng := s.taskchains.engine
	task, found, _ := iface.taskchain_get_task(s.taskchains.repo, id)
	if !found || task.owner_user_id != owner do return

	if !legacy {
		refs := struct {
			chain_id, task_id, agent_instance_id: string,
			attempt_no: int,
			block_id: string `json:"block_id,omitempty"`,
			recovery_path: string `json:"recovery_path,omitempty"`,
		}{
			chain_id = attention_json_field(c.action_refs_json, "chain_id"),
			task_id = string(id),
			agent_instance_id = attention_json_field(c.details_json, "holder_instance_id"),
			block_id = attention_json_field(c.details_json, "block_id"),
			recovery_path = attention_json_field(c.action_refs_json, "recovery_path"),
		}
		attempt, _ := jsonx.extract_int_found(c.details_json, "attempt_no", true)
		refs.attempt_no = int(attempt)
		wire, err := json.marshal(refs, allocator = context.temp_allocator)
		if err == nil do item.card.action_refs_json = string(wire)
	}

	// The page lists persisted cards, so never attach a newer attempt's ask
	// to a card that still carries the old action guard.
	attempt, has_attempt := jsonx.extract_int_found(c.details_json, "attempt_no", true)
	if has_attempt && int(attempt) != task.attempt_no do return
	if block := attention_json_field(c.details_json, "block_id"); block != "" && block != attention_block_id(task.blocked_on_json) do return
	// The hub's own problem, or a coordinator's question about a recovery.
	fix, hub_fix := taskv2.fix_card_for(eng, task)
	if c.provider == CARD_PROVIDER_TASK_PLACEMENT {
		failures, ferr := taskv2.placement_failures(eng, task)
		fix, hub_fix = (taskv2.fix_card_placement_for(eng, failures) if ferr.code == .None else taskv2.fix_card_placement(false)), true
	}
	if item.type == "answer" && hub_fix do item.type = "fix"
	raw, legacy_shots_facet := "", ""
	switch {
	case task.kind == .Gate && item.type == "approve":
		body = jsonx.extract_string(task.brief_json, "prompt", body, true, context.temp_allocator)
		pins := taskv2.gate_plan_pins(task)
		item.plan_count = len(pins)
		item.plan_refs = make([]Attention_Plan_Ref, min(len(pins), contracts.USER_ASK_LINKS_MAX), context.temp_allocator)
		for &ref, i in item.plan_refs {
			ref = {label = "Plan" if len(pins) == 1 else fmt.tprintf("Plan %d", i+1), task_id = pins[i].task_id, attempt_no = pins[i].attempt_no, kind = taskv2.FACET_PLAN}
		}
		current, plan_err := taskv2.gate_plans_current(eng, task, pins)
		item.plan_stale = !current
		if plan_err.code != .None {
			body = "The plan could not be verified. Reload before approving."
		} else if item.plan_stale {
			body = "The plan changed. Ask for a new gate before approving."
		}
		if legacy {
			prompt := contracts.user_ask_fallback(title, body)
			attention_legacy_task_excerpt(item, "Plan", prompt.gist[0], task.updated_at)
		}
	case item.type == "answer" || item.type == "fix":
		if item.type == "answer" || hub_fix && c.provider != CARD_PROVIDER_TASK_PLACEMENT {
			raw, _ = jsonx.extract_raw_object(task.blocked_on_json, "user_ask", true, context.temp_allocator)
			if item.type == "answer" {
				reason := jsonx.extract_string(task.blocked_on_json, "reason", "", true, context.temp_allocator)
				if reason != "" do body = reason
				if legacy do attention_legacy_task_excerpt(item, item.ctx.agent_name, reason, task.updated_at)
			}
		}
	case:
		if ask, ok := taskv2.get_facet(eng, task, task.attempt_no, taskv2.FACET_USER_ASK); ok do raw = ask.body_json
		if _, ok := taskv2.get_facet(eng, task, task.attempt_no, taskv2.FACET_PLAN); ok {
			item.plan_refs = slice.clone([]Attention_Plan_Ref{{label = "Plan", task_id = task.task_id, attempt_no = task.attempt_no, kind = taskv2.FACET_PLAN}}, context.temp_allocator)
			item.plan_count = 1
		}
		if !legacy && raw == "" {
			if artifacts, ok := taskv2.get_facet(eng, task, task.attempt_no, taskv2.FACET_ARTIFACTS); ok do legacy_shots_facet = artifacts.body_json
		}
		if raw == "" || legacy {
			if handoff, ok := taskv2.get_facet(eng, task, task.attempt_no, taskv2.FACET_HANDOFF); ok {
				summary := jsonx.extract_string(handoff.body_json, "summary", "", true, context.temp_allocator)
				if summary != "" do body = summary
				if legacy do attention_legacy_task_excerpt(item, item.ctx.agent_name, summary, handoff.written_at)
			}
		}
	}
	if raw != "" {
		if ask, why := contracts.user_ask_parse(raw); why == "" {
			item.ask = ask
			item.sealed_title = "" // The authored headline takes precedence over the fallback title.
			if item.type == "fix" && len(ask.options) == 0 do attention_fix_options(item, fix)
			return
		}
	}
	links := item.ask.links
	item.ask = contracts.user_ask_fallback(title, body)
	item.ask.links = links
	if item.type == "fix" && hub_fix {
		if attention_json_field(c.details_json, "badge") == "question" {
			// The coordinator's own words, when they are readable on a card.
			fix.sentence = contracts.user_ask_fallback(title, jsonx.extract_string(task.blocked_on_json, "reason", "", true, context.temp_allocator)).gist[0]
			if fix.sentence == "Open the task for details." do fix.sentence = "The coordinator needs your help to recover a ticket."
			fix.error = ""
		}
		item.launch_error = fix.error
		item.ask.gist = slice.clone([]string{fix.sentence}, context.temp_allocator)
		attention_fix_options(item, fix)
	}
	if !legacy && item.type == "approve" && task.kind != .Gate do item.ask.shots = attention_legacy_shots(legacy_shots_facet, body)
	if item.type == "approve" && !item.plan_stale {
		item.ask.options = slice.clone([]contracts.User_Ask_Option{{id = "approve", label = "Approve"}, {id = "request_changes", label = "Request changes"}}, context.temp_allocator)
	}
}

// The hub's own buttons, marked so the client runs open, start and cancel
// itself instead of sending them as an answer.
attention_fix_options :: proc(item: ^Attention_Item, fix: taskv2.Fix_Card) {
	item.ask.options = fix.options
	item.hub_options = len(fix.options) > 0
}

// Preserve the legacy excerpt on the old wire view without copying handoff
// or plan text into the persisted card. Sealed text stays sealed.
attention_legacy_task_excerpt :: proc(item: ^Attention_Item, author, body, at: string) {
	if body == "" do return
	excerpt, err := json.marshal(struct {author_name, body, at: string}{author, body, at}, allocator = context.temp_allocator)
	if err != nil do return
	const_key :: `"excerpt":null`
	value := fmt.tprintf(`"excerpt":%s`, string(excerpt))
	item.card.details_json = strings.replace_all(item.card.details_json, const_key, value, context.temp_allocator) or_else item.card.details_json
}

// The page exposes group fragments, keyed by chain, so clients merge fragments
// across pages without dropping any memory or acting on the group key itself.
// Unscoped proposals remain standalone. Each member carries its own action IDs.
Attention_Memory_Group :: struct {
	chain_id, chain_title: string,
	members: []Attention_Memory_Member,
}

Attention_Memory_Member :: struct {
	card_id: domain.Card_ID,
	memory_id: string,
	headline: string,
	sealed_title: string `json:"sealed_title,omitempty"`,
}

attention_memory_groups :: proc(items: []Attention_Item) -> []Attention_Memory_Group {
	index := make(map[string]int, context.temp_allocator)
	groups := make([dynamic]Attention_Memory_Group, context.temp_allocator)
	members := make([dynamic][dynamic]Attention_Memory_Member, context.temp_allocator)
	for item in items {
		if item.memory_group == "" do continue
		id := attention_json_field(item.card.action_refs_json, "memory_id")
		if id == "" do continue
		i, found := index[item.memory_group]
		if !found {
			i = len(groups)
			index[item.memory_group] = i
			append(&groups, Attention_Memory_Group{chain_id = item.memory_group, chain_title = item.ctx.chain_title})
			append(&members, make([dynamic]Attention_Memory_Member, context.temp_allocator))
		}
		append(&members[i], Attention_Memory_Member{card_id = item.card.card_id, memory_id = id, headline = item.ask.headline, sealed_title = item.sealed_title})
	}
	for &group, i in groups do group.members = members[i][:]
	return groups[:]
}


@(private)
attention_attach_task_link_routes :: proc(s: ^Card_Service, owner: domain.User_ID, item: ^Attention_Item) {
	if s.taskchains == nil do return
	for link in item.ask.links {
		if !strings.has_prefix(link.ref, "task:") do continue
		id := link.ref[len("task:"):]
		if id == attention_json_field(item.card.action_refs_json, "task_id") do continue
		t, found, err := iface.taskchain_get_task(s.taskchains.repo, domain.Task_ID(id))
		if err.code != .None || !found || t.owner_user_id != owner do continue
		if item.link_task_chains == nil do item.link_task_chains = make(map[string]string, context.temp_allocator)
		item.link_task_chains[id] = string(t.chain_id)
	}
}
