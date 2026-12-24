package card

import "core:encoding/base64"
import "core:encoding/json"
import "core:slice"
import "core:time"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import platform "odin_test:hub/platform"
import iface "odin_test:hub/repository/iface"
import ownership "odin_test:hub/service/ownership"
import agent_service "odin_test:hub/service/agent"
import "core:strings"

// Attention API (attention deck v1): reads the source-backed cards the projector
// maintains and shapes them for the deck. Read-only; every action goes through
// the existing card / task / chat endpoints using the item's action_refs.

// Retain the old constant for legacy callers/tests. The cap is now per page.
ATTENTION_ITEMS_PER_KIND :: 50
ATTENTION_MAX_PAGE_SIZE :: 100
// The light list's default page: 20 cards stay under 50 KB with every ask at its
// limits (tests/attention_load_test.odin). Clients page on as the user moves.
ATTENTION_LIGHT_PAGE_SIZE :: 20

// Urgency escalation thresholds (age = now - attention_since).
ATTENTION_TASK_ERROR_AFTER    :: 24 * time.Hour
ATTENTION_MESSAGE_WARN_AFTER  :: 1 * time.Hour

ATTENTION_URGENCY_ERROR :: "error"
ATTENTION_URGENCY_WARN  :: "warn"
ATTENTION_URGENCY_INFO  :: "info"

// ATTENTION_FILTER_SNOOZED is the removed Snoozed tab. Older clients may still
// ask for it; it is always empty.
ATTENTION_FILTER_SNOOZED :: "snoozed"

ATTENTION_REASON_AWAITING_REVIEW :: "awaiting_review"
ATTENTION_REASON_QUESTION        :: "question"
ATTENTION_REASON_MEMORY_PROPOSAL :: "memory_proposal"
ATTENTION_REASON_PERMISSION       :: "permission"
ATTENTION_REASON_TERMINAL_PROMPT  :: "terminal_prompt"
// A sandbox box asks to reach a host, service or the browser (§5.12).
ATTENTION_REASON_BOUNDARY_ACCESS  :: "boundary_access"
ATTENTION_REASON_AUTOMATION_FAILED :: "automation_failed"

// ATTENTION_KIND_AGENT_BLOCKER items are live agent blockers. They are NOT
// cards: they are built at read time from the agent service's in-memory map
// (agent_blockers.odin), never written to the cards/attention tables, and
// ignore `since` (a blocker is by definition current).
ATTENTION_KIND_AGENT_BLOCKER :: agent_service.AGENT_BLOCKER_ATTENTION_KIND

// A memory proposal turns warn when it expires within this window.
ATTENTION_MEMORY_WARN_BEFORE_EXPIRY :: 6 * time.Hour

Attention_Item_Context :: struct {
	chain_id: string, // routing and grouping only; never a display label
	chain_title:  string, // may be vault ciphertext; the client decrypts
	agent_name:   string,
	project_name: string, // reserved; '' in v1
	// Memory proposals: who/what the memory applies to, by name (names may be
	// vault ciphertext). An empty list means "all" for that dimension; an id
	// that no longer resolves gets a neutral fallback name.
	has_scope:      bool,
	legacy_scope:   bool,
	scope_projects: []string,
	scope_templates: []string,
	scope_agents:   []string,
}

Attention_Item :: struct {
	assignment: Attention_Assignment_View,
	card:       domain.Card,
	order:      iface.Attention_Page_Key, // position in the list
	reason:     string,
	urgency:    string,
	primary_op: string, // '' when the card has no one-tap action (messages)
	request_key: string, // the request shown (card_discard.odin); '' for live blockers
	ctx:        Attention_Item_Context,
	type:       string,
	ask:        contracts.User_Ask,
	plan_refs:  []Attention_Plan_Ref,
	plan_count: int,
	plan_stale: bool,
	sealed_title: string, // opaque task or memory title, never plaintext
	tool_input_preview: string,
	tool_input_preview_incomplete: bool,
	// A sandbox's boundary_access request (§5.12): what it asks to reach. The
	// light view carries these instead of details.input, so the card can name
	// the target and seal an answer for it. The target stays vault text.
	boundary_resource: string,
	boundary_target_sealed: string,
	link_task_chains: map[string]string, // owned task-link routes, never display text
	memory_group: string, // stable across pages; member IDs remain in action_refs
	question_group: ^contracts.Multi_Question_Group, // sealed labels and text from the chat source
	question_options: []contracts.Chat_Question_Option,
	operation_labels: []string,
	launch_error: string, // plain text under a fix card's sentence: why its agent did not start
	hub_options: bool, // ask.options are the hub's fix buttons (taskv2.FIX_OPTION_*)
}

Attention_Result :: struct {
	since:  string,
	counts: iface.Attention_Counts,
	items:  []Attention_Item,
	next_cursor: string,
	restart_required: bool,
	epoch: string, // '' when live versions are not wired
	version: u64,  // the result is at least as new as this announced version
}

// attention_range_duration parses the deck's time range. ok=false for anything
// other than 6h / 24h / 7d / all; all=true means no lower bound.
attention_range_duration :: proc(since: string) -> (d: time.Duration, all: bool, ok: bool) {
	switch since {
	case "6h":  return 6 * time.Hour, false, true
	case "24h": return 24 * time.Hour, false, true
	case "7d":  return 7 * 24 * time.Hour, false, true
	case "all": return 0, true, true
	}
	return 0, false, false
}

// list_attention returns the deck's counts and, when with_items, its items.
// since defaults to 24h; kind filters items only -- counts always cover every
// kind. Items come in urgency order.
list_attention :: proc(s: ^Card_Service, auth: contracts.Auth_Context, since: string, kind: string, with_items: bool, filters: Attention_Filters = {}) -> (Attention_Result, domain.Domain_Error) {
	owner, ok, err := ownership.owner_from_auth(auth)
	if !ok do return {}, err
	if s == nil || s.attention_repo == nil do return {}, domain.domain_error(.Internal_Error, "attention is not configured")
	range_label := since if since != "" else "24h"
	window, all_time, range_ok := attention_range_duration(range_label)
	if !range_ok do return {}, domain.domain_error(.Validation_Failed, "since must be one of 6h, 24h, 7d, all")
	if kind != "" && kind != domain.CARD_KIND_MESSAGE && kind != domain.CARD_KIND_TASK && kind != domain.CARD_KIND_MEMORY && kind != domain.CARD_KIND_APPROVAL && kind != domain.CARD_KIND_AUTOMATION && kind != ATTENTION_KIND_AGENT_BLOCKER && kind != ATTENTION_FILTER_SNOOZED && kind != "assigned" {
		return {}, domain.domain_error(.Validation_Failed, "kind must be message, task, memory, approval, automation, agent_blocker, snoozed or assigned")
	}

	if filters.limit < 0 || filters.limit > ATTENTION_MAX_PAGE_SIZE || len(filters.chain_id) > 256 || len(filters.instance_id) > 256 {
		return {}, domain.domain_error(.Validation_Failed, "invalid attention filter or page size")
	}
	limit := filters.limit
	if limit == 0 do limit = ATTENTION_LIGHT_PAGE_SIZE if filters.light else ATTENTION_ITEMS_PER_KIND
	now := platform.clock_now(s.clock)
	cursor := Attention_Cursor{
		v = 1, owner = string(owner), now = now, since = range_label, kind = kind, chain_id = filters.chain_id, instance_id = filters.instance_id,
		after = {rank = -1}, revision = -1,
	}
	if filters.cursor != "" {
		prior, valid := attention_decode_cursor(filters.cursor)
		if !with_items || !valid || prior.owner != cursor.owner || prior.since != cursor.since || prior.kind != kind || prior.chain_id != filters.chain_id || prior.instance_id != filters.instance_id || prior.now > now {
			return {}, domain.domain_error(.Validation_Failed, "cursor does not match this attention view")
		}
		cursor = prior
		// The client patched every announced change into its loaded pages, so the
		// traversal continues from there instead of restarting for those.
		cursor.revision = max(cursor.revision, filters.revision)
	}
	now_t, now_ok := platform.parse_rfc3339_utc(cursor.now)
	if !now_ok do return {}, domain.domain_error(.Internal_Error, "clock returned an unparseable time")
	query := attention_page_query(now_t, window, all_time)
	query.chain_id, query.instance_id, query.kind = filters.chain_id, filters.instance_id, kind
	query.after, query.revision = cursor.after, cursor.revision
	if with_items {
		query.limit = 0 if filters.legacy_unpaged else limit + 1
		query.legacy_per_kind = ATTENTION_ITEMS_PER_KIND if filters.legacy_unpaged else 0
	}
	if topic_err := retire_stale_topic_cards(s, auth); topic_err.code != .None do return {}, topic_err
	// A change this page misses takes a later version.
	epoch, version := attention_version(s, owner)
	rows, counts, revision, needs_restart, error := iface.attention_read_page(s.attention_repo, owner, query)
	if error.code != .None do return {}, error

	page := make([dynamic]Attention_Item, 0, len(rows), context.temp_allocator)
	for row in rows do append(&page, attention_row_item(row, now_t))
	blockers, blocker_err := attention_scope_blockers(s, owner, filters.chain_id, filters.instance_id, &counts)
	if blocker_err.code != .None do return {}, blocker_err
	for item in blockers {
		assigned := item.order.rank == 4
		if with_items && ((assigned && kind == "assigned") || (!assigned && (kind == "" || kind == ATTENTION_KIND_AGENT_BLOCKER))) {
			// Counts report currently live blockers even on continuation pages.
			// Newly observed blockers belong to the next fresh traversal.
			if filters.cursor != "" && item.card.attention_since > cursor.now {
				if filters.revision == 0 do needs_restart = true
				continue
			}
			if attention_key_less(cursor.after, item.order) do append(&page, item)
		}
	}
	result := Attention_Result{since = range_label, counts = counts, restart_required = needs_restart, epoch = epoch, version = version}
	if !with_items do return result, {}
	slice.sort_by(page[:], proc(a, b: Attention_Item) -> bool { return attention_key_less(a.order, b.order) })
	if filters.legacy_unpaged do limit = len(page)
	if len(page) > limit {
		cursor.after = page[limit - 1].order
		cursor.revision = revision
		result.next_cursor = attention_encode_cursor(cursor)
	}
	items := slice.clone(page[:min(len(page), limit)])
	if err := attention_finish_items(s, owner, items, filters.light); err.code != .None do return {}, err
	result.items = items
	return result, {}
}

// attention_version: see Card_Changed_Hook. ('', 0) when not wired.
attention_version :: proc(s: ^Card_Service, owner: domain.User_ID) -> (string, u64) {
	if s.card_changed.version == nil do return "", 0
	return s.card_changed.version(s.card_changed.ctx, string(owner))
}

// attention_page_query fills the time bounds of a page read at now.
attention_page_query :: proc(now: time.Time, window: time.Duration, all_time: bool) -> iface.Attention_Page_Query {
	at :: proc(now: time.Time, d: time.Duration) -> string { return platform.format_rfc3339_utc(time.time_add(now, d)) }
	return {
		now = at(now, 0), cutoff = "" if all_time else at(now, -window),
		task_error_before = at(now, -ATTENTION_TASK_ERROR_AFTER),
		message_warn_before = at(now, -ATTENTION_MESSAGE_WARN_AFTER),
		memory_warn_before = at(now, ATTENTION_MEMORY_WARN_BEFORE_EXPIRY),
		after = {rank = -1}, revision = -1,
	}
}

attention_row_item :: proc(row: iface.Attention_Page_Row, now: time.Time) -> Attention_Item {
	item := attention_item_for(row.card, now)
	item.order = row.key
	item.request_key = attention_request_key(row.card)
	return item
}

// attention_scope_blockers returns the scope's live blockers, adding them to counts.
attention_scope_blockers :: proc(s: ^Card_Service, owner: domain.User_ID, chain_id, instance_id: string, counts: ^iface.Attention_Counts) -> ([]Attention_Item, domain.Domain_Error) {
	out := make([dynamic]Attention_Item, context.temp_allocator)
	for blk in agent_service.list_owner_blockers(s.agents, string(owner)) {
		if instance_id != "" && blk.agent_instance_id != instance_id do continue
		item := attention_blocker_item(blk)
		a, has_assignment, err := attention_lookup_assignment(s, owner, item.card)
		if err.code != .None do return nil, err
		assigned := has_assignment && a.status == "assigned"
		if chain_id != "" && blk.chain_id != chain_id && !(assigned && string(a.chain_id) == chain_id) do continue
		if assigned { counts.assigned += 1 } else { counts.agent_blocker += 1 }
		if has_assignment do item.assignment = attention_assignment_view(s, a)
		item.order = {4 if assigned else 0, item.card.attention_since, string(item.card.card_id)}
		append(&out, item)
	}
	return out[:], {}
}

// attention_finish_items attaches what a card shows to the rows of one response.
attention_finish_items :: proc(s: ^Card_Service, owner: domain.User_ID, items: []Attention_Item, light: bool) -> domain.Domain_Error {
	attention_attach_context(s, owner, items)
	for &item in items {
		attention_attach_display(s, owner, &item, !light)
		if light do attention_attach_task_link_routes(s, owner, &item)
		if item.card.kind == ATTENTION_KIND_AGENT_BLOCKER do continue
		a, available, aerr := attention_lookup_assignment(s, owner, item.card)
		if aerr.code != .None do return aerr
		if available {
			item.assignment = attention_assignment_view(s, a)
			for option in item.ask.options {
				if option.id == item.assignment.recommended_option_id do item.ask.recommended = option.id
			}
		}
	}
	return {}
}

Attention_Filters :: struct {
	chain_id, instance_id, cursor: string,
	limit: int,
	revision: i64, // with cursor: Attention_Changes.revision the client is patched to
	light: bool,
	legacy_unpaged: bool, // HTTP compatibility for clients that do not page
}

Attention_Cursor :: struct {
	v: int,
	owner, now, since, kind, chain_id, instance_id: string,
	after: iface.Attention_Page_Key,
	revision: i64,
}

attention_encode_cursor :: proc(cursor: Attention_Cursor) -> string {
	raw, _ := json.marshal(cursor, allocator = context.temp_allocator)
	enc, _ := base64.encode(raw, allocator = context.temp_allocator)
	safe := strings.clone(enc, context.temp_allocator)
	for &b in transmute([]byte)safe {
		if b == '+' do b = '-'
		if b == '/' do b = '_'
	}
	return strings.trim_right(safe, "=")
}

attention_decode_cursor :: proc(value: string) -> (Attention_Cursor, bool) {
	if len(value) > 2048 || len(value) % 4 == 1 do return {}, false
	padded := make([]byte, len(value) + (4 - len(value) % 4) % 4, context.temp_allocator)
	for b, i in transmute([]byte)value {
		switch b {
		case '-': padded[i] = '+'
		case '_': padded[i] = '/'
		case:
			if !((b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z') || (b >= '0' && b <= '9')) do return {}, false
			padded[i] = b
		}
	}
	for &b in padded[len(value):] do b = '='
	raw, err := base64.decode(string(padded), allocator = context.temp_allocator)
	if err != nil do return {}, false
	c: Attention_Cursor
	if json.unmarshal(raw, &c, allocator = context.temp_allocator) != nil do return {}, false
	_, time_ok := platform.parse_rfc3339_utc(c.now)
	if !time_ok || c.v != 1 || c.revision < 0 || c.after.rank < 0 || c.after.rank > 4 || c.after.id == "" || attention_encode_cursor(c) != value do return {}, false
	return c, true
}

attention_key_less :: proc(a, b: iface.Attention_Page_Key) -> bool {
	if a.rank != b.rank do return a.rank < b.rank
	if a.at != b.at do return a.at < b.at
	return a.id < b.id
}

// attention_blocker_item shapes one live agent blocker as an attention item:
// card_id blk:<blocker_id>, details {blocker_kind, tool_name, summary, input,
// agent_id, agent_instance_id, created_at, expires_at}, action_refs
// {agent_instance_id, chain_id, blocker_id}. Allow/Deny go through
// POST /api/v1/agent-instances/{id}/blockers/{blocker_id}/resolve, so there are
// no card operations. All strings live in the temp allocator.
attention_blocker_item :: proc(blk: agent_service.Owner_Blocker) -> Attention_Item {
	obj: json.Object
	if val, err := json.parse_string(blk.json, allocator = context.temp_allocator); err == .None {
		obj, _ = val.(json.Object)
	}
	text :: proc(obj: json.Object, key: string) -> string {
		v, _ := obj[key].(json.String)
		return string(v)
	}
	input := "{}"
	in_obj, has_input := obj["input"].(json.Object)
	if has_input {
		if bytes, merr := json.marshal(in_obj, allocator = context.temp_allocator); merr == nil do input = string(bytes)
	}
	tool_name, summary, created_at := text(obj, "tool_name"), text(obj, "summary"), text(obj, "created_at")
	is_permission := blk.kind == agent_service.AGENT_BLOCKER_KIND_PERMISSION
	is_boundary := blk.kind == agent_service.AGENT_BLOCKER_KIND_BOUNDARY_ACCESS

	d := strings.builder_make(context.temp_allocator)
	strings.write_string(&d, `{"blocker_kind":"`); contracts.write_json_string(&d, blk.kind)
	strings.write_string(&d, `","tool_name":"`); contracts.write_json_string(&d, tool_name)
	strings.write_string(&d, `","summary":"`); contracts.write_json_string(&d, summary)
	strings.write_string(&d, `","input":`); strings.write_string(&d, input)
	strings.write_string(&d, `,"agent_id":"`); contracts.write_json_string(&d, text(obj, "agent_id"))
	strings.write_string(&d, `","agent_instance_id":"`); contracts.write_json_string(&d, blk.agent_instance_id)
	strings.write_string(&d, `","created_at":"`); contracts.write_json_string(&d, created_at)
	strings.write_string(&d, `","expires_at":"`); contracts.write_json_string(&d, text(obj, "expires_at"))
	strings.write_string(&d, `"}`)

	r := strings.builder_make(context.temp_allocator)
	strings.write_string(&r, `{"agent_instance_id":"`); contracts.write_json_string(&r, blk.agent_instance_id)
	strings.write_string(&r, `","chain_id":"`); contracts.write_json_string(&r, blk.chain_id)
	strings.write_string(&r, `","blocker_id":"`); contracts.write_json_string(&r, blk.blocker_id)
	strings.write_string(&r, `"}`)

	preview, preview_incomplete := "", true
	if is_permission && has_input {
		preview, preview_incomplete = attention_tool_preview(in_obj, {blk.agent_instance_id, blk.chain_id, blk.blocker_id, text(obj, "agent_id")})
	}
	title := summary
	if title == "" do title = tool_name if is_permission && tool_name != "" else "Sandbox access request" if is_boundary else "Waiting for input in the terminal"
	return Attention_Item{
		card = domain.Card{
			card_id = domain.Card_ID(strings.concatenate({"blk:", blk.blocker_id}, context.temp_allocator)),
			kind = ATTENTION_KIND_AGENT_BLOCKER,
			provider = "agent_blocker",
			status = "pending",
			attention_since = created_at,
			title = title,
			rationale = "Needs your permission" if is_permission || is_boundary else "Waiting for input in the agent terminal",
			operations_json = "[]",
			details_json = strings.to_string(d),
			action_refs_json = strings.to_string(r),
		},
		tool_input_preview = preview,
		tool_input_preview_incomplete = is_permission && preview_incomplete,
		boundary_resource = text(in_obj, "resource") if is_boundary && has_input else "",
		boundary_target_sealed = text(in_obj, "target_sealed") if is_boundary && has_input else "",
		reason = ATTENTION_REASON_PERMISSION if is_permission else ATTENTION_REASON_BOUNDARY_ACCESS if is_boundary else ATTENTION_REASON_TERMINAL_PROMPT if blk.kind == agent_service.AGENT_BLOCKER_KIND_TERMINAL_PROMPT else "startup",
		// The agent is stalled until someone answers: always top of the deck.
		urgency = ATTENTION_URGENCY_ERROR,
	}
}

attention_item_for :: proc(c: domain.Card, now: time.Time) -> Attention_Item {
	age: time.Duration
	if since_t, ok := platform.parse_rfc3339_utc(c.attention_since); ok do age = time.diff(since_t, now)
	item := Attention_Item{card = c}
	switch c.kind {
	case domain.CARD_KIND_TASK:
		item.reason = ATTENTION_REASON_AWAITING_REVIEW
		if c.provider == CARD_PROVIDER_TASK_PLACEMENT do item.reason = "placement"
		item.urgency = ATTENTION_URGENCY_ERROR if age > ATTENTION_TASK_ERROR_AFTER else ATTENTION_URGENCY_WARN
		item.primary_op = attention_first_op(c.operations_json)
	case domain.CARD_KIND_MESSAGE:
		item.reason = ATTENTION_REASON_QUESTION
		item.urgency = ATTENTION_URGENCY_WARN if age > ATTENTION_MESSAGE_WARN_AFTER else ATTENTION_URGENCY_INFO
	case domain.CARD_KIND_APPROVAL:
		item.reason = ATTENTION_REASON_AWAITING_REVIEW
		item.urgency = ATTENTION_URGENCY_INFO
		item.primary_op = attention_first_op(c.operations_json)
	case domain.CARD_KIND_MEMORY:
		item.reason = ATTENTION_REASON_MEMORY_PROPOSAL
		item.urgency = ATTENTION_URGENCY_INFO
		if expires, ok := platform.parse_rfc3339_utc(attention_json_field(c.details_json, "expires_at")); ok {
			if time.diff(now, expires) < ATTENTION_MEMORY_WARN_BEFORE_EXPIRY do item.urgency = ATTENTION_URGENCY_WARN
		}
		item.primary_op = attention_first_op(c.operations_json)
	case domain.CARD_KIND_AUTOMATION:
		// A scheduled automation keeps failing until someone acts.
		item.reason = ATTENTION_REASON_AUTOMATION_FAILED
		item.urgency = ATTENTION_URGENCY_ERROR
		item.primary_op = attention_first_op(c.operations_json)
	}
	return item
}

attention_first_op :: proc(operations_json: string) -> string {
	val, err := json.parse_string(operations_json, allocator = context.temp_allocator)
	if err != .None do return ""
	arr, is_arr := val.(json.Array)
	if !is_arr || len(arr) == 0 do return ""
	obj, is_obj := arr[0].(json.Object)
	if !is_obj do return ""
	op, is_str := obj["op"].(json.String)
	if !is_str do return ""
	return string(op)
}

attention_json_field :: proc(raw: string, key: string) -> string {
	val, err := json.parse_string(raw, allocator = context.temp_allocator)
	if err != .None do return ""
	obj, is_obj := val.(json.Object)
	if !is_obj do return ""
	#partial switch v in obj[key] {
	case json.String: return string(v)
	case json.Object:
		// nested excerpt.author_name
		name, _ := v["author_name"].(json.String)
		return string(name)
	}
	return ""
}

// attention_attach_context resolves chain titles and agent names for every
// item in one batched lookup (no per-item queries).
attention_attach_context :: proc(s: ^Card_Service, owner: domain.User_ID, items: []Attention_Item) {
	conversation_ids := make([dynamic]string, context.temp_allocator)
	chain_ids := make([dynamic]string, context.temp_allocator)
	instance_ids := make([dynamic]string, context.temp_allocator)
	for item in items {
		refs := item.card.action_refs_json
		switch item.card.kind {
		case domain.CARD_KIND_TASK:
			if id := attention_json_field(refs, "chain_id"); id != "" do append(&chain_ids, id)
		case domain.CARD_KIND_MESSAGE:
			if id := attention_json_field(refs, "conversation_id"); id != "" do append(&conversation_ids, id)
			if id := attention_json_field(refs, "agent_instance_id"); id != "" do append(&instance_ids, id)
		case domain.CARD_KIND_MEMORY, domain.CARD_KIND_APPROVAL, ATTENTION_KIND_AGENT_BLOCKER:
			if id := attention_json_field(refs, "chain_id"); id != "" do append(&chain_ids, id)
			if id := attention_json_field(refs, "agent_instance_id"); id != "" do append(&instance_ids, id)
		case domain.CARD_KIND_AUTOMATION:
			if id := attention_json_field(refs, "agent_instance_id"); id != "" do append(&instance_ids, id)
		}
	}
	attention_attach_scope_names(s, owner, items)
	resolved, err := iface.attention_resolve_context(s.attention_repo, owner, conversation_ids[:], chain_ids[:], instance_ids[:])
	if err.code != .None {
		delete(resolved.conversation_chain); delete(resolved.chain_title); delete(resolved.instance_name)
		return
	}
	for &item in items {
		refs := item.card.action_refs_json
		switch item.card.kind {
		case domain.CARD_KIND_TASK:
			item.ctx.chain_id = attention_json_field(refs, "chain_id")
			item.ctx.chain_title = resolved.chain_title[item.ctx.chain_id]
			// The assignee's name is snapshotted into details by the projector.
			item.ctx.agent_name = attention_json_field(item.card.details_json, "assignee_name")
		case domain.CARD_KIND_MESSAGE:
			chain_id := resolved.conversation_chain[attention_json_field(refs, "conversation_id")]
			item.ctx.chain_id = chain_id
			item.ctx.chain_title = resolved.chain_title[chain_id]
			item.ctx.agent_name = resolved.instance_name[attention_json_field(refs, "agent_instance_id")]
			if item.ctx.agent_name == "" do item.ctx.agent_name = attention_json_field(item.card.details_json, "excerpt")
		case domain.CARD_KIND_MEMORY:
			item.ctx.chain_id = attention_json_field(refs, "chain_id")
			item.ctx.chain_title = resolved.chain_title[item.ctx.chain_id]
			item.ctx.agent_name = resolved.instance_name[attention_json_field(refs, "agent_instance_id")]
			// The proposer's name is snapshotted too, for a since-deleted instance.
			if item.ctx.agent_name == "" do item.ctx.agent_name = attention_json_field(item.card.details_json, "proposer_name")
		case domain.CARD_KIND_APPROVAL, ATTENTION_KIND_AGENT_BLOCKER:
			item.ctx.chain_id = attention_json_field(refs, "chain_id")
			item.ctx.chain_title = resolved.chain_title[item.ctx.chain_id]
			item.ctx.agent_name = resolved.instance_name[attention_json_field(refs, "agent_instance_id")]
		case domain.CARD_KIND_AUTOMATION:
			item.ctx.agent_name = resolved.instance_name[attention_json_field(refs, "agent_instance_id")]
			// The target's name is snapshotted too, for a since-deleted instance.
			if item.ctx.agent_name == "" do item.ctx.agent_name = attention_json_field(item.card.details_json, "target_name")
		}
	}
	delete(resolved.conversation_chain)
	delete(resolved.chain_title)
	delete(resolved.instance_name)
}

// attention_json_list reads a JSON string array field of an object (temp).
attention_json_list :: proc(raw: string, key: string) -> []string {
	val, err := json.parse_string(raw, allocator = context.temp_allocator)
	if err != .None do return nil
	obj, is_obj := val.(json.Object)
	if !is_obj do return nil
	arr, is_arr := obj[key].(json.Array)
	if !is_arr do return nil
	out := make([dynamic]string, 0, len(arr), context.temp_allocator)
	for v in arr {
		if str, is_str := v.(json.String); is_str && str != "" do append(&out, string(str))
	}
	return out[:]
}

// attention_attach_scope_names names every memory item's scope (who/what it
// applies to) with batched lookups for project, role and agent.
attention_attach_scope_names :: proc(s: ^Card_Service, owner: domain.User_ID, items: []Attention_Item) {
	projects := make([dynamic]string, context.temp_allocator)
	templates := make([dynamic]string, context.temp_allocator)
	agents := make([dynamic]string, context.temp_allocator)
	any_memory := false
	for item in items {
		if item.card.kind != domain.CARD_KIND_MEMORY do continue
		any_memory = true
		d := item.card.details_json
		append(&projects, ..attention_json_list(d, "project_ids"))
		append(&templates, ..attention_json_list(d, "template_ids"))
		append(&agents, ..attention_json_list(d, "agent_ids"))
	}
	if !any_memory do return
	names, err := iface.attention_resolve_scope_names(s.attention_repo, owner, agents[:], projects[:], nil, templates[:])
	defer {
		delete(names.agents); delete(names.projects); delete(names.bridges); delete(names.templates)
	}
	if err.code != .None do return
	// An id that no longer resolves still counts (dropping it could turn a
	// narrow scope into "all"), under a neutral fallback name.
	name_all :: proc(ids: []string, names: map[string]string, fallback: string, builtin_templates := false) -> []string {
		out := make([dynamic]string, 0, len(ids), context.temp_allocator)
		for id in ids {
			name := names[id]
			if name == "" && builtin_templates {
				if t, ok := domain.builtin_template(id); ok do name = t.name
			}
			append(&out, name if name != "" else fallback)
		}
		return out[:]
	}
	for &item in items {
		if item.card.kind != domain.CARD_KIND_MEMORY do continue
		d := item.card.details_json
		item.ctx.has_scope = true
		projects := attention_json_list(d, "project_ids")
		templates := attention_json_list(d, "template_ids")
		agents := attention_json_list(d, "agent_ids")
		// Same rule as content.memory_scope_is_legacy, for details stored
		// before the projector wrote legacy_scope.
		item.ctx.legacy_scope = strings.contains(d, `"legacy_scope":true`) ||
			len(agents) > 1 || len(attention_json_list(d, "bridge_ids")) > 0 ||
			len(projects) > 1 || len(templates) > 1
		item.ctx.scope_projects = name_all(projects, names.projects, "an unknown project")
		item.ctx.scope_templates = name_all(templates, names.templates, "an unknown template", true)
		item.ctx.scope_agents = name_all(agents, names.agents, "an unknown agent")
	}
}
