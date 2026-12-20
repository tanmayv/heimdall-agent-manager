package http

import "core:encoding/json"
import "core:strconv"
import "core:strings"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import card_service "odin_test:hub/service/card"

// Attention deck v1 (REQ-AT-1..3): one read for everything the deck renders in a
// time range, and a counts-only read for the always-visible bar. Served by the
// card service; mounted on Card_Handlers.
//
//   GET /api/v1/attention?since=6h|24h|7d|all&kind=message|task|memory|approval|automation|agent_blocker|assigned
//
// agent_blocker items are live agent blockers (permission prompts / terminal
// prompts) merged in at read time from the agent service's in-memory map.
// chain_id and agent_instance_id scope both items and counts. limit defaults to
// 20 in the light view, else 50 (max 100); use next_cursor with the same filters to continue.
// view=light omits the old display payload but keeps guarded action context.
// The original unscoped request without view, limit or cursor keeps per-kind
// limits. If restart_required is true, a fenced change may be missing from
// the traversal: do not append this as complete, refetch from the first page.
//   GET /api/v1/attention/summary?since=...
// Both responses carry the announced version they are at least as new as.
//   GET /api/v1/attention/changes?card_ids=a,b&scopes=24h~~,all~<chain>~<instance>
// After an attention_changed event: only the named cards (light), and per scope
// its counts and which of the cards are in it. No card_ids: counts only. A list
// patched this way continues with cursor=...&revision=<the response's revision>.
//
// A row says has_body when its ask has a Markdown body; the text itself is read
// for one card, by the owner, for the request on screen:
//   GET /api/v1/attention/{card_id}/body?request_key=<the row's request_key>
// 409 when the card now asks something else (a new attempt or block).

attention_handler :: proc(ctx: rawptr, req: Request) -> Response {
	return attention_respond(ctx, req, true)
}

attention_summary_handler :: proc(ctx: rawptr, req: Request) -> Response {
	return attention_respond(ctx, req, false)
}

attention_body_handler :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Card_Handlers)(ctx)
	auth, ok, resp := require_auth(h.auth, req)
	if !ok do return resp
	id := attention_assignment_path_card(req.path)
	key := query_value(req.query, "request_key")
	body, err := card_service.attention_ask_body(h.cards, auth, id, key)
	if err.code != .None do return respond_error(err, req.request_id)
	wire, _ := json.marshal(struct {card_id, request_key, body: string}{string(id), key, body}, allocator = context.temp_allocator)
	return respond_success(string(wire), req.request_id, auth_ctx_server_time(req))
}

attention_respond :: proc(ctx: rawptr, req: Request, with_items: bool) -> Response {
	h := (^Card_Handlers)(ctx)
	auth, ok, resp := require_auth(h.auth, req)
	if !ok do return resp
	kind := query_value(req.query, "kind") if with_items else ""
	view := query_value(req.query, "view")
	if view != "" && view != "light" {
		return respond_error(domain.domain_error(.Validation_Failed, "view must be light"), req.request_id)
	}
	filters := card_service.Attention_Filters{
		chain_id = query_value(req.query, "chain_id"),
		instance_id = query_value(req.query, "agent_instance_id"),
		cursor = query_value(req.query, "cursor"),
		light = view == "light",
	}
	if raw := query_value(req.query, "revision"); raw != "" {
		n, valid := strconv.parse_i64(raw)
		if !valid || n < 0 do return respond_error(domain.domain_error(.Validation_Failed, "invalid attention revision"), req.request_id)
		filters.revision = n
	}
	if raw := query_value(req.query, "limit"); raw != "" {
		n, valid := strconv.parse_int(raw)
		if !valid || n <= 0 || n > card_service.ATTENTION_MAX_PAGE_SIZE {
			return respond_error(domain.domain_error(.Validation_Failed, "invalid attention page size"), req.request_id)
		}
		filters.limit = int(n)
	}
	filters.legacy_unpaged = !filters.light && filters.limit == 0 && filters.cursor == "" && filters.chain_id == "" && filters.instance_id == ""
	result, err := card_service.list_attention(h.cards, auth, query_value(req.query, "since"), kind, with_items, filters)
	if err.code != .None do return respond_error(err, req.request_id)
	defer delete(result.items)

	if with_items && filters.light && !result.restart_required do card_service.attention_quality_observe(result.items)
	return respond_success(attention_result_json(result, with_items, filters.light), req.request_id, auth_ctx_server_time(req))
}

attention_result_json :: proc(result: card_service.Attention_Result, with_items, light: bool) -> string {
	b := strings.builder_make()
	strings.write_string(&b, `{"since":"`)
	write_handler_json_string(&b, result.since)
	strings.write_string(&b, `","counts":`)
	write_attention_counts_json(&b, result.counts)
	write_attention_version_json(&b, result.epoch, result.version)
	if with_items {
		strings.write_string(&b, `,"items":[`)
		for item, i in result.items {
			if i > 0 do strings.write_byte(&b, ',')
			write_attention_item_json(&b, item, light)
		}
		strings.write_string(&b, `],"next_cursor":"`)
		write_handler_json_string(&b, result.next_cursor)
		strings.write_byte(&b, '"')
		strings.write_string(&b, `,"restart_required":`)
		strings.write_string(&b, "true" if result.restart_required else "false")
		strings.write_string(&b, `,"memory_groups":`)
		groups := card_service.attention_memory_groups(result.items)
		if len(groups) == 0 {
			strings.write_string(&b, "[]")
		} else {
			wire, _ := json.marshal(groups, allocator = context.temp_allocator)
			strings.write_string(&b, string(wire))
		}
	}
	strings.write_byte(&b, '}')
	return strings.to_string(b)
}

attention_changes_handler :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Card_Handlers)(ctx)
	auth, ok, resp := require_auth(h.auth, req)
	if !ok do return resp
	card_ids: []string
	if raw := query_value(req.query, "card_ids"); raw != "" do card_ids = strings.split(raw, ",", context.temp_allocator)
	scopes, scopes_ok := card_service.attention_parse_scopes(query_value(req.query, "scopes"))
	if !scopes_ok do return respond_error(domain.domain_error(.Validation_Failed, "invalid attention scope"), req.request_id)
	changes, err := card_service.list_attention_changes(h.cards, auth, card_ids, scopes)
	if err.code != .None do return respond_error(err, req.request_id)

	return respond_success(attention_changes_json(changes), req.request_id, auth_ctx_server_time(req))
}

attention_changes_json :: proc(changes: card_service.Attention_Changes) -> string {
	b := strings.builder_make()
	strings.write_string(&b, `{"items":[`)
	for item, i in changes.items {
		if i > 0 do strings.write_byte(&b, ',')
		write_attention_item_json(&b, item, true)
	}
	strings.write_string(&b, `],"views":[`)
	for view, i in changes.views {
		if i > 0 do strings.write_byte(&b, ',')
		strings.write_string(&b, `{"counts":`)
		write_attention_counts_json(&b, view.counts)
		strings.write_string(&b, `,"card_ids":`)
		write_attention_name_list(&b, view.card_ids)
		strings.write_byte(&b, '}')
	}
	strings.write_string(&b, `],"revision":`)
	strings.write_i64(&b, changes.revision)
	write_attention_version_json(&b, changes.epoch, changes.version)
	strings.write_byte(&b, '}')
	return strings.to_string(b)
}

// write_attention_version_json appends the version fields to an open object.
write_attention_version_json :: proc(b: ^strings.Builder, epoch: string, version: u64) {
	if epoch == "" do return
	strings.write_string(b, `,"epoch":"`)
	write_handler_json_string(b, epoch)
	strings.write_string(b, `","version":`)
	strings.write_u64(b, version)
}

write_attention_counts_json :: proc(b: ^strings.Builder, c: iface.Attention_Counts) {
	// Built piecewise: fmt treats a literal '{' as a format directive.
	strings.write_string(b, `{"total":`)
	strings.write_int(b, c.message + c.task + c.memory + c.approval + c.automation + c.agent_blocker)
	strings.write_string(b, `,"older":`)
	strings.write_int(b, c.older)
	strings.write_string(b, `,"message":`)
	strings.write_int(b, c.message)
	strings.write_string(b, `,"task":`)
	strings.write_int(b, c.task)
	strings.write_string(b, `,"memory":`)
	strings.write_int(b, c.memory)
	strings.write_string(b, `,"approval":`)
	strings.write_int(b, c.approval)
	strings.write_string(b, `,"automation":`)
	strings.write_int(b, c.automation)
	// Snooze was removed; older clients still read the fields.
	strings.write_string(b, `,"snoozed":0,"agent_blocker":`)
	strings.write_int(b, c.agent_blocker)
	if c.assigned > 0 {
		strings.write_string(b, `,"assigned":`)
		strings.write_int(b, c.assigned)
	}
	strings.write_byte(b, '}')
}

// write_attention_item_json emits only what a card renders and acts on. ids
// appear only in card_id / action_refs (for actions), never in display fields.
write_attention_item_json :: proc(b: ^strings.Builder, item: card_service.Attention_Item, light := false) {
	c := item.card
	strings.write_string(b, `{"card_id":"`)
	write_handler_json_string(b, string(c.card_id))
	strings.write_string(b, `","kind":"`)
	write_handler_json_string(b, c.kind)
	strings.write_string(b, `","provider":"`)
	write_handler_json_string(b, c.provider)
	strings.write_string(b, `","reason":"`)
	write_handler_json_string(b, item.reason)
	strings.write_string(b, `","urgency":"`)
	write_handler_json_string(b, item.urgency)
	strings.write_string(b, `","status":"`)
	write_handler_json_string(b, c.status)
	strings.write_string(b, `","snoozed":false,"snooze_until":"`)
	if item.request_key != "" {
		strings.write_string(b, `","request_key":"`)
		write_handler_json_string(b, item.request_key)
	}
	strings.write_string(b, `","attention_since":"`)
	write_handler_json_string(b, c.attention_since)
	strings.write_byte(b, '"')
	if !light {
		strings.write_string(b, `,"title":"`)
		write_handler_json_string(b, c.title)
		strings.write_string(b, `","rationale":"`)
		write_handler_json_string(b, c.rationale)
		strings.write_byte(b, '"')
	}
	if light {
		// Where the card sorts, so a client can place a changed one.
		strings.write_string(b, `,"order":[`)
		strings.write_int(b, item.order.rank)
		strings.write_string(b, `,"`)
		write_handler_json_string(b, item.order.at)
		strings.write_string(b, `"]`)
	}
	strings.write_string(b, `,"primary_op":`)
	if item.primary_op != "" {
		strings.write_byte(b, '"')
		write_handler_json_string(b, item.primary_op)
		strings.write_byte(b, '"')
	} else {
		strings.write_string(b, "null")
	}
	if !light {
		strings.write_string(b, `,"operations":`)
		strings.write_string(b, c.operations_json if c.operations_json != "" else "[]")
		strings.write_string(b, `,"details":`)
		strings.write_string(b, c.details_json if c.details_json != "" else "{}")
	}
	if light && item.boundary_resource != "" {
		// details is omitted here; a boundary_access card still needs its target.
		strings.write_string(b, `,"boundary":{"resource":"`)
		write_handler_json_string(b, item.boundary_resource)
		strings.write_string(b, `","target_sealed":"`)
		write_handler_json_string(b, item.boundary_target_sealed)
		strings.write_string(b, `"}`)
	}
	strings.write_string(b, `,"action_refs":`)
	strings.write_string(b, c.action_refs_json if c.action_refs_json != "" else "{}")
	strings.write_string(b, `,"context":{"chain_id":"`)
	write_handler_json_string(b, item.ctx.chain_id)
	strings.write_string(b, `","chain_title":"`)
	write_handler_json_string(b, item.ctx.chain_title)
	strings.write_string(b, `","agent_name":"`)
	write_handler_json_string(b, item.ctx.agent_name)
	strings.write_string(b, `","project_name":"`)
	write_handler_json_string(b, item.ctx.project_name)
	strings.write_byte(b, '"')
	if item.ctx.has_scope {
		strings.write_string(b, `,"scope":{"legacy":`)
		strings.write_string(b, "true" if item.ctx.legacy_scope else "false")
		strings.write_string(b, `,"projects":`)
		write_attention_name_list(b, item.ctx.scope_projects)
		strings.write_string(b, `,"templates":`)
		write_attention_name_list(b, item.ctx.scope_templates)
		strings.write_string(b, `,"agents":`)
		write_attention_name_list(b, item.ctx.scope_agents)
		strings.write_byte(b, '}')
	}
	strings.write_byte(b, '}')
	if item.type != "" {
		// Splice typed, compact fields without wrapping them under legacy details.
		// Empty lists use arrays as on the legacy side of the response.
		display := struct {
			type, headline: string,
			sealed_title: string `json:"sealed_title,omitempty"`,
			gist: []string,
			options: []contracts.User_Ask_Option,
			recommended: string `json:"recommended,omitempty"`,
			links: []contracts.User_Ask_Link,
			shots: []string,
			plan_refs: []card_service.Attention_Plan_Ref,
			plan_count: int,
			plan_stale: bool,
			tool_input_preview: string `json:"tool_input_preview,omitempty"`,
			tool_input_preview_incomplete: bool `json:"tool_input_preview_incomplete,omitempty"`,
			link_task_chains: map[string]string `json:"link_task_chains,omitempty"`,
			memory_group: string `json:"memory_group,omitempty"`,
			question_options: []contracts.Chat_Question_Option `json:"question_options,omitempty"`,
			operation_labels: []string `json:"operation_labels,omitempty"`,
			launch_error: string `json:"launch_error,omitempty"`,
			hub_options: bool `json:"hub_options,omitempty"`,
			has_body: bool `json:"has_body,omitempty"`,
		}{item.type, item.ask.headline, item.sealed_title if light else "", item.ask.gist, item.ask.options, item.ask.recommended, item.ask.links, item.ask.shots,
		  item.plan_refs, item.plan_count, item.plan_stale, item.tool_input_preview if light else "",
		  light && item.tool_input_preview_incomplete, item.link_task_chains, item.memory_group, item.question_options, item.operation_labels, item.launch_error, item.hub_options, item.ask.body != ""}
		wire, _ := json.marshal(display, allocator = context.temp_allocator)
		if len(wire) > 2 {
			strings.write_byte(b, ',')
			strings.write_string(b, string(wire[1:len(wire)-1]))
		}
		if item.question_group != nil {
			// Marshal the group value; a non-nil pointer is not supported by
			// the pinned JSON encoder and would suppress all display fields.
			group, err := json.marshal(item.question_group^, allocator = context.temp_allocator)
			if err == nil {
				strings.write_string(b, `,"question_group":`)
				strings.write_string(b, string(group))
			}
		}
	}
	if item.assignment.status != "" {
		wire, _ := json.marshal(item.assignment, allocator=context.temp_allocator)
		strings.write_string(b, `,"assignment":`)
		strings.write_string(b, string(wire))
	}
	strings.write_byte(b, '}')
}

write_attention_name_list :: proc(b: ^strings.Builder, names: []string) {
	strings.write_byte(b, '[')
	for name, i in names {
		if i > 0 do strings.write_byte(b, ',')
		strings.write_byte(b, '"')
		write_handler_json_string(b, name)
		strings.write_byte(b, '"')
	}
	strings.write_byte(b, ']')
}
