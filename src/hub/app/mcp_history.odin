#+feature dynamic-literals
package app

import "core:encoding/json"
import "core:slice"
import "core:strings"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import content "odin_test:hub/service/content"
import mcp "odin_test:hub/service/mcp"
import taskv2 "odin_test:hub/service/taskv2"
import jsonx "odin_test:lib/jsonx"
import vault "odin_test:lib/vault"

// Raw rows read per page and pages per call. Tool activity rows can far outnumber
// the messages a person would read, so a call scans on until its limit is full.
@(private = "file")
HISTORY_SCAN_ROWS :: 100
@(private = "file")
HISTORY_SCAN_PAGES :: 5
@(private = "file")
HISTORY_PAGE_BYTES :: 64 * 1024

mcp_history_read :: proc(ctx: rawptr, view: mcp.Access_View, tool: string, args: mcp.History_Arguments) -> (mcp.Control_Data, mcp.History_Extras, string) {
	g := (^App_Graph)(ctx)
	context.allocator = context.temp_allocator
	data: mcp.Control_Data
	extras: mcp.History_Extras
	code: string
	if tool == "topics.read" {data, code = mcp_topic_read(g, view, args.topic_id)} else {data, extras, code = mcp_messages_read(g, view, args)}
	if code != "" do return {}, {}, code
	if !vault.control_catalog_data_ok(tool, data) do return {}, {}, "request_failed"
	return data, extras, ""
}

@(private = "file")
mcp_topic_read :: proc(g: ^App_Graph, view: mcp.Access_View, topic_id: string) -> (mcp.Control_Data, string) {
	row, err := content.get_topic(&g.content, mcp.control_auth(view.owner), topic_id)
	if err.code == .Not_Found || err.code == .Forbidden do return {}, "not_found"
	if err.code != .None do return {}, "request_failed"
	sections := make(json.Array, 0, len(row.sections))
	for section in row.sections do append(&sections, json.String(section))
	records := make([]json.Object, 1)
	records[0] = json.Object{
		"owner_user_id" = json.String(view.owner), "topic_id" = json.String(row.topic_id), "project_id" = json.String(row.project_id),
		"revision" = json.Integer(row.revision), "header" = json.String(row.header), "sections" = sections,
	}
	return {records_kind = "topic", records = records}, ""
}

// The messages between the user and an agent, as the user sees them in the chat:
// what agents say to each other and machine activity rows are left out.
@(private = "file")
history_message_ok :: proc(m: domain.Chat_Message) -> bool {
	if m.direction == "agent_to_agent" || (m.message_status != "" && m.message_status != "complete") do return false
	switch m.message_type {
	case "pane_capture", "pane_capture_result", "status_update", "shell_run", "tool_activity": return false
	}
	return true
}

@(private = "file")
mcp_messages_read :: proc(g: ^App_Graph, view: mcp.Access_View, args: mcp.History_Arguments) -> (mcp.Control_Data, mcp.History_Extras, string) {
	owner := domain.User_ID(view.owner)
	chat, found, err := iface.content_get_conversation(&g.repos.content, args.conversation_id)
	if !found && (err.code == .None || err.code == .Not_Found) || found && chat.owner_user_id != owner do return {}, {}, "not_found"
	if err.code != .None do return {}, {}, "request_failed"
	limit := args.limit if args.limit > 0 else mcp.MESSAGES_READ_LIMIT_DEFAULT
	picked := make([dynamic]domain.Chat_Message, 0, limit)
	cursor := args.cursor
	later: []domain.Chat_Message
	if args.message_id != "" {
		at, at_found, at_err := iface.content_get_message(&g.repos.content, args.message_id)
		if at_err.code != .None && at_err.code != .Not_Found do return {}, {}, "request_failed"
		if !at_found || at.owner_user_id != owner || at.conversation_id != chat.conversation_id || at.direction == "agent_to_agent" do return {}, {}, "not_found"
		// Up to half the page follows the message: an answer usually comes after it.
		rows, rows_err := iface.content_list_agent_inbox_messages(&g.repos.content, chat.conversation_id, owner, chat.agent_instance_id, false, false, true, false, HISTORY_SCAN_ROWS, at.created_at, true)
		if rows_err.code != .None do return {}, {}, "request_failed"
		after := make([dynamic]domain.Chat_Message)
		for m in rows do if len(after) < limit / 2 && history_message_ok(m) do append(&after, m)
		later = after[:]
		append(&picked, at)
		cursor = history_cursor(at)
	}
	// Newest first; more tells whether older rows remain.
	want := limit - len(later)
	more := true
	// U5 (REQ-NMU-7): the page also ends once the stored (sealed, so larger than
	// plaintext) bodies would pass HISTORY_PAGE_BYTES; next_cursor reads on.
	// At least one message is always returned.
	bytes := 0
	for m in picked do bytes += len(m.body)
	for m in later do bytes += len(m.body)
	scan: for _ in 0 ..< HISTORY_SCAN_PAGES {
		if len(picked) >= want do break
		rows, rows_err := iface.content_list_user_visible_messages(&g.repos.content, chat.conversation_id, owner, HISTORY_SCAN_ROWS, cursor)
		if rows_err.code != .None do return {}, {}, "request_failed"
		for m, i in rows {
			if history_message_ok(m) {
				if len(picked) + len(later) > 0 && bytes + len(m.body) > HISTORY_PAGE_BYTES {
					more = true
					break scan
				}
				bytes += len(m.body)
				append(&picked, m)
			}
			cursor = history_cursor(m)
			if len(picked) >= want {
				more = i + 1 < len(rows) || len(rows) == HISTORY_SCAN_ROWS
				break scan
			}
		}
		if len(rows) < HISTORY_SCAN_ROWS {more = false;break}
	}
	slice.reverse(picked[:])
	append(&picked, ..later)
	records := make([dynamic]json.Object, 0, len(picked))
	extras := mcp.History_Extras{messages = len(picked), details = make([]mcp.History_Message, len(picked))}
	for m in picked {
		if m.owner_user_id != owner || m.conversation_id != chat.conversation_id do return {}, {}, "request_failed"
		append(&records, history_record(view, m, m.body, m.message_type))
	}
	// Parts follow the messages, in message order (see mcp.History_Extras).
	for m, i in picked {
		d, code := history_details(g, view, m, &records)
		if code != "" do return {}, {}, code
		extras.details[i] = d
	}
	data := mcp.Control_Data{records_kind = "inbox_message", records = records[:]}
	if more do data.next_cursor = cursor
	return data, extras, ""
}

@(private = "file")
history_record :: proc(view: mcp.Access_View, m: domain.Chat_Message, body, message_type: string) -> json.Object {
	return json.Object{
		"owner_user_id" = json.String(view.owner), "message_id" = json.String(m.message_id), "conversation_id" = json.String(m.conversation_id),
		"direction" = json.String(m.direction), "sender_agent_instance_id" = json.String(m.sender_agent_instance_id),
		"body" = json.String(body), "message_type" = json.String(message_type), "created_at" = json.String(m.created_at),
		// A quick-reply question's choices (chat send --options), plain as stored.
		"options" = mcp_inbox_options(m.metadata_json),
	}
}

// One sealed text of message m as a part record; returns its index.
@(private = "file")
history_add_part :: proc(view: mcp.Access_View, m: domain.Chat_Message, records: ^[dynamic]json.Object, text: string) -> int {
	part := history_record(view, m, text, HISTORY_PART_TYPE)
	part["options"] = make(json.Array, 0, 0, context.temp_allocator)
	append(records, part)
	return len(records) - 1
}

@(private = "file")
HISTORY_PART_TYPE :: "part"

// The question and card details of one agent message (N9). Questions follow the
// UI read model: answered from the durable answer row, open only while the
// message is the latest visible one (and its linked task still waits), else stale.
@(private = "file")
history_details :: proc(g: ^App_Graph, view: mcp.Access_View, m: domain.Chat_Message, records: ^[dynamic]json.Object) -> (mcp.History_Message, string) {
	out: mcp.History_Message
	if m.direction != "agent_to_user" do return out, ""
	if m.message_type == "multi_question" {
		group, invalid := content.question_group_from_metadata(m.metadata_json)
		if invalid == "" {
			out.questions = make([]mcp.History_Question, len(group.questions))
			for q, i in group.questions {
				out.questions[i] = {id = q.id, selection_mode = q.selection_mode, text = history_add_part(view, m, records, q.text), options = make([]mcp.History_Option, len(q.options))}
				for o, j in q.options do out.questions[i].options[j] = {id = o.id, label = history_add_part(view, m, records, o.label)}
			}
			out.question = true
		}
	} else if taskv2.chat_question_source(m) {
		out.question = true
	}
	if out.question {
		answer, answered, aerr := iface.content_get_message(&g.repos.content, content.question_answer_id(m.message_id))
		if aerr.code != .None && aerr.code != .Not_Found do return {}, "request_failed"
		switch {
		case answered && answer.owner_user_id == m.owner_user_id && answer.conversation_id == m.conversation_id:
			out.question_status, out.answer_message_id, out.answered_at = "answered", answer.message_id, answer.created_at
		case content.message_is_latest_visible(&g.content, m):
			out.question_status = "open"
		case:
			out.question_status = "stale"
		}
	}
	ids := history_action_ids(m.metadata_json)
	cards := make([dynamic]mcp.History_Card, 0, len(ids))
	for id in ids {
		c, found, _ := iface.card_get(&g.repos.cards, domain.Card_ID(id))
		// Another owner's card, or one that is gone, is left out as if absent.
		if !found || c.owner_user_id != m.owner_user_id do continue
		title := -1
		if c.title != "" do title = history_add_part(view, m, records, c.title)
		append(&cards, mcp.History_Card{card_id = string(c.card_id), kind = c.kind, status = c.status, title = title})
	}
	out.cards = cards[:]
	return out, ""
}

// The action card ids a message names (chat send --action), at most
// HISTORY_CARDS_MAX, ids only.
@(private = "file")
history_action_ids :: proc(metadata: string) -> []string {
	raw, present := jsonx.extract_raw_array(metadata, "action_ids", top_level_only = true, allocator = context.temp_allocator)
	if !present do return nil
	value, err := json.parse_string(raw, allocator = context.temp_allocator)
	list, typed := value.(json.Array)
	if err != nil || !typed do return nil
	out := make([dynamic]string, 0, min(len(list), mcp.HISTORY_CARDS_MAX))
	for item in list {
		if len(out) == mcp.HISTORY_CARDS_MAX do break
		id, is_text := item.(json.String)
		if is_text && len(id) <= 256 && vault.valid_id_value(string(id)) && string(id) != "" do append(&out, string(id))
	}
	return out[:]
}

@(private = "file")
history_cursor :: proc(m: domain.Chat_Message) -> string {
	return strings.concatenate({m.created_at, "|", m.message_id})
}
