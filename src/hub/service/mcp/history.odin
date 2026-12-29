#+feature dynamic-literals
package mcp

import "core:encoding/json"
import vault "odin_test:lib/vault"

// messages.read (scope mcp:messages:read) and topics.read (scope mcp:topics:open)
// open in full what recall.search finds in chats and knowledge topics. Read-only:
// nothing is marked read and no agent is woken.
MESSAGES_READ_LIMIT_DEFAULT :: 20
MESSAGES_READ_LIMIT_MAX :: 50

history_tool :: proc(tool: string) -> bool {return tool == "messages.read" || tool == "topics.read"}

History_Arguments :: struct {
	conversation_id, message_id, cursor, topic_id: string,
	limit: int,
}

// What a message carries besides its body (N9): a grouped question (chat send
// --questions-file), a quick-reply question (chat send --options) and action
// cards. Ids, modes and states are plain. Question text, option labels and card
// titles are sealed like the body, so each one travels to the decrypting party
// as one more inbox_message record of the same page (a part, after the
// messages) whose body is that text. The part records reuse the existing
// record shape, so every bridge already in the field opens them. After the
// opened result is checked, history_messages_readable puts each opened text back
// on its message and drops the parts. -1 = no part.
History_Option :: struct {id: string, label: int}
History_Question :: struct {id, selection_mode: string, text: int, options: []History_Option}
History_Card :: struct {card_id, kind, status: string, title: int}
History_Message :: struct {
	// question: a grouped or quick-reply question; status open|answered|stale.
	question: bool,
	question_status, answer_message_id, answered_at: string,
	questions: []History_Question,
	cards: []History_Card,
}
History_Extras :: struct {messages: int, details: []History_Message}

// Cards an action card summary points to are decided only in the Ninjy app.
HISTORY_CARD_NOTE :: "decide this card in the Ninjy app; MCP cannot accept or reject it"
HISTORY_CARDS_MAX :: 8

// Returns the sealed records for the decrypting party to open. extras is empty
// for topics.read.
History_Proc :: proc(ctx: rawptr, view: Access_View, tool: string, args: History_Arguments) -> (Control_Data, History_Extras, string)

@(private = "file")
history_part :: proc(records: json.Array, at: int, messages: int) -> (json.Value, bool) {
	if at < messages || at >= len(records) do return nil, false
	row, typed := records[at].(json.Object)
	if !typed do return nil, false
	body, text := row["body"].(json.String)
	if !text do return nil, false
	return body, true
}

// Rebuilds an opened messages.read result: questions and cards on their
// messages, no part records. The caller wipes the input and the output.
history_messages_readable :: proc(opened: string, extras: History_Extras) -> (string, bool) {
	value, err := json.parse_string(opened, parse_integers = true, allocator = context.temp_allocator)
	defer vault.control_wipe_value(value)
	root, object := value.(json.Object)
	if err != nil || !object do return "", false
	records, typed := root["records"].(json.Array)
	if len(extras.details) != extras.messages do return "", false
	if extras.messages == 0 && !typed {return opened_copy(opened), true}
	if !typed || len(records) < extras.messages do return "", false
	out := make(json.Array, 0, extras.messages, context.temp_allocator)
	for i in 0 ..< extras.messages {
		opened_row, row_typed := records[i].(json.Object)
		if !row_typed do return "", false
		// A new object: the deferred wipe zeroes only the opened tree, never
		// the fixed words and ids added here (some are read-only literals).
		row := make(json.Object, len(opened_row) + 6, context.temp_allocator)
		for key, field in opened_row do row[key] = field
		d := extras.details[i]
		if d.question {
			row["question_status"] = json.String(d.question_status)
			if d.answer_message_id != "" {
				row["answer_message_id"] = json.String(d.answer_message_id)
				row["answered_at"] = json.String(d.answered_at)
			}
		}
		if len(d.questions) > 0 {
			questions := make(json.Array, 0, len(d.questions), context.temp_allocator)
			for q in d.questions {
				text, ok := history_part(records, q.text, extras.messages)
				if !ok do return "", false
				options := make(json.Array, 0, len(q.options), context.temp_allocator)
				for o in q.options {
					label, label_ok := history_part(records, o.label, extras.messages)
					if !label_ok do return "", false
					append(&options, json.Object{"id" = json.String(o.id), "label" = label})
				}
				append(&questions, json.Object{"id" = json.String(q.id), "text" = text, "selection_mode" = json.String(q.selection_mode), "options" = options})
			}
			row["questions"] = questions
		}
		if len(d.cards) > 0 {
			cards := make(json.Array, 0, len(d.cards), context.temp_allocator)
			for c in d.cards {
				card := json.Object{"card_id" = json.String(c.card_id), "kind" = json.String(c.kind), "status" = json.String(c.status), "needs_ninjy_app" = json.Boolean(true), "note" = json.String(HISTORY_CARD_NOTE)}
				if c.title >= 0 {
					title, ok := history_part(records, c.title, extras.messages)
					if !ok do return "", false
					card["title"] = title
				}
				append(&cards, card)
			}
			row["action_cards"] = cards
		}
		append(&out, row)
	}
	result := json.Object{"records_kind" = json.String("inbox_message"), "records" = out}
	if cursor, present := root["next_cursor"]; present do result["next_cursor"] = cursor
	encoded, merr := json.marshal(result, allocator = context.temp_allocator)
	if merr != nil do return "", false
	return string(encoded), true
}

@(private = "file")
opened_copy :: proc(opened: string) -> string {
	out := make([]byte, len(opened), context.temp_allocator)
	copy(out, opened)
	return string(out)
}
