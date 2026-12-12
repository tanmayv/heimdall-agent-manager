package main

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"

// `ham-ctl chat catchup`: one budgeted read a relaunched run makes first.
//
// A switch, restart, failover or context rollover starts a new process with no
// memory of the conversation. The Hub keeps the conversation, but only as vault
// ciphertext, so the summary is built here, after local decryption, never on the
// Hub. Catch-up returns, within a size budget:
//   - the newest previous_context note an earlier run wrote (its own run's notes
//     are already hidden by the Hub),
//   - the most recent messages of the agent's own conversation, newest first,
//   - the instance's current task from agent.context.get.
// It is observation only: nothing is marked read and no reply origin is
// consumed, so unread input still arrives through `chat read` afterwards.

CATCHUP_DEFAULT_BUDGET_TOKENS :: 16_000
// A token is about four characters of English text; bodies are measured in bytes.
CATCHUP_CHARS_PER_TOKEN :: 4
CATCHUP_MIN_BUDGET_TOKENS :: 1_000
CATCHUP_MAX_BUDGET_TOKENS :: 100_000
// The Hub caps one inbox page at 200 rows.
CATCHUP_FETCH_LIMIT :: 200
// One message never takes more than this share of the budget (1/n), so a single
// huge paste cannot crowd out everything else.
CATCHUP_MESSAGE_SHARE :: 4
CATCHUP_NOTE_TYPE :: "previous_context"
CATCHUP_TRUNCATED_MARK :: "\n[… truncated by catch-up]"

Catchup_Message :: struct {
	message_id:   string `json:"message_id"`,
	direction:    string `json:"direction"`,
	message_type: string `json:"message_type"`,
	created_at:   string `json:"created_at"`,
	sender:       string `json:"sender,omitempty"`,
	unread:       bool   `json:"unread,omitempty"`,
	truncated:    bool   `json:"truncated,omitempty"`,
	body:         string `json:"body"`,
}

Catchup_Result :: struct {
	budget_tokens:        int               `json:"budget_tokens"`,
	used_chars:           int               `json:"used_chars"`,
	previous_context:     Maybe(Catchup_Message) `json:"previous_context"`,
	messages:             []Catchup_Message `json:"messages"`,
	omitted_messages:     int               `json:"omitted_messages"`,
	unread_count:         int               `json:"unread_count"`,
	current_task:         json.Value        `json:"current_task"`,
	next_step:            string            `json:"next_step"`,
}

ctl_catchup_budget_tokens :: proc(args: []string) -> int {
	raw := strings.trim_space(option_value(args, "--budget-tokens", ""))
	if raw == "" do return CATCHUP_DEFAULT_BUDGET_TOKENS
	n, ok := strconv.parse_int(raw, 10)
	if !ok do return CATCHUP_DEFAULT_BUDGET_TOKENS
	return clamp(n, CATCHUP_MIN_BUDGET_TOKENS, CATCHUP_MAX_BUDGET_TOKENS)
}

// The history read: both directions, no debug rows, nothing marked read.
ctl_catchup_read_params :: proc() -> string {
	limit := fmt.tprintf("%d", CATCHUP_FETCH_LIMIT)
	return strings.concatenate({`{"limit":`, limit, `,"unread_only":false,"receiver_only":false,"mark_read":false,"include_outgoing":true,"include_debug":false}`})
}

// ctl_catchup_unwrap returns the payload object of a bridge JSONL response,
// which wraps the Hub's API envelope ({"ok","data":{"ok","data":{...}}}).
ctl_catchup_unwrap :: proc(root: json.Value) -> (json.Object, bool) {
	obj, is_obj := root.(json.Object)
	if !is_obj do return nil, false
	if ok, has := obj["ok"].(json.Boolean); has && !bool(ok) do return nil, false
	data, has_data := obj["data"].(json.Object)
	if !has_data do return obj, true
	if inner, has_inner := data["data"].(json.Object); has_inner do return inner, true
	return data, true
}

@(private = "file")
catchup_str :: proc(obj: json.Object, key: string) -> string {
	s, _ := obj[key].(json.String)
	return string(s)
}

@(private = "file")
catchup_sender :: proc(row: json.Object) -> string {
	if sender, has := row["sender"].(json.Object); has {
		for key in ([]string{"display_name", "name", "agent_instance_id", "kind"}) {
			if v := catchup_str(sender, key); v != "" do return v
		}
	}
	direction := catchup_str(row, "direction")
	if direction == "user_to_agent" do return "user"
	if direction == "agent_to_user" do return "you"
	return ""
}

// Cut at a UTF-8 boundary at or below max bytes.
@(private = "file")
catchup_cut :: proc(s: string, max: int) -> string {
	if len(s) <= max do return s
	end := max
	for end > 0 && (s[end] & 0xC0) == 0x80 do end -= 1
	return s[:end]
}

@(private = "file")
catchup_message :: proc(row: json.Object, room: int, allocator := context.allocator) -> (Catchup_Message, int) {
	body := catchup_str(row, "body")
	m := Catchup_Message{
		message_id   = catchup_str(row, "message_id"),
		direction    = catchup_str(row, "direction"),
		message_type = catchup_str(row, "message_type"),
		created_at   = catchup_str(row, "created_at"),
		sender       = catchup_sender(row),
		unread       = catchup_str(row, "read_at") == "" && catchup_str(row, "direction") == "user_to_agent",
		body         = body,
	}
	if len(body) > room {
		keep := max(room - len(CATCHUP_TRUNCATED_MARK), 0)
		m.body = strings.concatenate({catchup_cut(body, keep), CATCHUP_TRUNCATED_MARK}, allocator)
		m.truncated = true
	}
	return m, len(m.body)
}

// ctl_catchup_compose builds the catch-up result from the (already decrypted)
// agent.context.get and agent.chat.read responses. Pure: unit tested directly.
ctl_catchup_compose :: proc(context_response, read_response: string, budget_tokens: int, allocator := context.allocator) -> (Catchup_Result, bool) {
	context.allocator = allocator
	result := Catchup_Result{budget_tokens = budget_tokens, current_task = json.Null{}}
	budget := budget_tokens * CATCHUP_CHARS_PER_TOKEN
	share := max(budget / CATCHUP_MESSAGE_SHARE, 256)

	if ctx_tree, err := json.parse_string(context_response, parse_integers = true); err == .None {
		if payload, ok := ctl_catchup_unwrap(ctx_tree); ok {
			if task, has := payload["current_task"]; has do result.current_task = task
		}
	}
	read_tree, read_err := json.parse_string(read_response, parse_integers = true)
	if read_err != .None do return result, false
	payload, ok := ctl_catchup_unwrap(read_tree)
	if !ok do return result, false
	rows_value, _ := payload["messages"].(json.Array)
	rows := make([dynamic]json.Object, 0, len(rows_value))
	for v in rows_value do if row, is_row := v.(json.Object); is_row do append(&rows, row)
	// Newest first, whatever order the Hub used.
	slice.sort_by(rows[:], proc(a, b: json.Object) -> bool { return catchup_str(a, "created_at") > catchup_str(b, "created_at") })

	used := 0
	note_index := -1
	for row, i in rows {
		if catchup_str(row, "message_type") == CATCHUP_NOTE_TYPE { note_index = i; break }
	}
	if note_index >= 0 {
		// The note is the previous run's own summary: it may use half the budget.
		note, size := catchup_message(rows[note_index], budget / 2)
		result.previous_context = note
		used += size
	}
	kept := make([dynamic]Catchup_Message, 0, len(rows))
	for row, i in rows {
		if i == note_index do continue
		if catchup_str(row, "read_at") == "" && catchup_str(row, "direction") == "user_to_agent" do result.unread_count += 1
		room := min(budget - used, share)
		if room < 64 { result.omitted_messages += 1; continue }
		m, size := catchup_message(row, room)
		append(&kept, m)
		used += size
	}
	result.messages = kept[:]
	result.used_chars = used
	if has_more, has := payload["page"].(json.Object); has {
		if more, _ := has_more["has_more"].(json.Boolean); bool(more) do result.omitted_messages += 1
	}
	result.next_step = ctl_catchup_next_step(result)
	return result, true
}

ctl_catchup_next_step :: proc(r: Catchup_Result) -> string {
	parts := make([dynamic]string, context.temp_allocator)
	append(&parts, "Messages are newest first.")
	if _, has_note := r.previous_context.?; has_note {
		append(&parts, "previous_context is the note your previous run wrote for you; continue from it.")
	} else {
		append(&parts, "No note from your previous run yet; one may still arrive as a new message.")
	}
	if r.unread_count > 0 do append(&parts, fmt.tprintf("%d message(s) are unread: run chat read to take them.", r.unread_count))
	if _, is_null := r.current_task.(json.Null); !is_null do append(&parts, "You hold the task in current_task: run lease next to resume it.")
	return strings.join(parts[:], " ")
}

ctl_agentmode_chat_catchup :: proc(endpoint, token: string, args: []string) {
	budget := ctl_catchup_budget_tokens(args)
	keyring, key_ok := ctl_read_vault_keyring(args, context.temp_allocator)
	context_raw, context_ok := ctl_agent_local_call(endpoint, token, "agent.context.get", "{}")
	if !context_ok do context_raw = "{}"
	read_raw, read_ok := ctl_agent_local_call(endpoint, token, "agent.chat.read", ctl_catchup_read_params())
	if !read_ok {
		fmt.println(`{"ok":false,"message":"local Bridge endpoint is not reachable"}`)
		os.exit(1)
	}
	if strings.contains(read_raw, `"ok":false`) {
		fmt.println(read_raw)
		os.exit(1)
	}
	context_plain := ctl_decrypt_json_string(context_raw, keyring, key_ok, context.temp_allocator)
	read_plain := ctl_decrypt_json_string(ctl_channel_quote_previews(read_raw, keyring), keyring, key_ok, context.temp_allocator)
	result, composed := ctl_catchup_compose(context_plain, read_plain, budget, context.temp_allocator)
	if !composed {
		fmt.println(`{"ok":false,"message":"catch-up could not read the conversation"}`)
		os.exit(1)
	}
	data, err := json.marshal(result, {pretty = false}, context.temp_allocator)
	if err != nil {
		fmt.println(`{"ok":false,"message":"catch-up could not encode its result"}`)
		os.exit(1)
	}
	fmt.println(strings.concatenate({`{"ok":true,"data":`, string(data), "}"}, context.temp_allocator))
}
