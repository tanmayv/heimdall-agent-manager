package main

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import contracts "odin_test:contracts"

// Copilot session-events reader, the Copilot_Session_Events turn outcome
// (REQ-AGYQ-7). Copilot CLI (1.0.91, `copilot --acp --stdio`) reports a failed
// model call as an agent_message_chunk "Error: <message>" and then answers
// session/prompt with stopReason end_turn: no JSON-RPC error reaches
// acp_classify_fault. Before that result it appends the structured error to
// <COPILOT_HOME or ~/.copilot>/session-state/<sessionId>/events.jsonl:
//
//   {"type":"session.error","data":{"errorType":"rate_limit","message":"...","statusCode":429},...}
//
// (observed 2026-12-08 on dawnstar against a loopback model endpoint; the
// session-state directory is named by the ACP sessionId). Per the CLI's own
// schema (schemas/session-events.schema.json, ErrorData) errorType is the
// category ("quota", "rate_limit", ...) and errorCode the CAPI code
// ("quota_exceeded", "user_weekly_rate_limited", ...).
//
// The reader follows the Antigravity reader's rules: the home comes from this
// instance's own launch environment; the session id must match ^[\w-]+$; every
// component below the canonical home is lstat'ed and the file's realpath must
// equal its path; the file checked after the turn must be the one (dev/ino)
// seen before it, unless the turn created it; only bytes appended after the
// baseline count, so an earlier turn's error is never re-read; any failure
// leaves the stop reason alone to decide.

// The turn's tail that is parsed: a quota/rate error is the turn's last
// events, and a long turn's tool output must not be read whole.
COPILOT_EVENTS_MAX_READ :: 1 << 20
@(private = "file")
COPILOT_EVENTS_FILE :: "events.jsonl"

// Baseline taken before a prompt. root == "": no events file can be read; the
// stop reason alone decides. Strings are heap-owned.
ACP_Copilot_Log_Baseline :: struct {
	root, session: string,
	// The file existed at the baseline: the check needs the very same file.
	has_identity: bool,
	device, inode: u64,
	start_offset:  i64, // file size before the prompt (0 when absent)
}

// The turn's final error (found=false: none). Strings are temp-allocated.
ACP_Copilot_Turn_Error :: struct {
	found:       bool,
	error_type:  string, // ErrorData.errorType
	error_code:  string, // ErrorData.errorCode ("" when the provider gave none)
	message:     string,
	status_code: int,
}

acp_copilot_log_baseline_delete :: proc(b: ^ACP_Copilot_Log_Baseline) {
	context.allocator = runtime.heap_allocator()
	delete(b.root); delete(b.session)
	b^ = {}
}

// ---- runtime glue -------------------------------------------------------------

acp_copilot_turn_begin :: proc(r: ^ACP_Runtime) {
	t := &r.turn_outcome
	if !t.home_resolved {
		t.home_resolved = true
		acp_runtime_replace(&t.home, acp_turn_outcome_runtime_home(r))
	}
	status: ACP_Turn_Log_Status
	t.copilot, status = acp_copilot_log_begin(t.home, r.session)
	acp_turn_log_warn(r, status, .other)
}

acp_copilot_turn_check :: proc(r: ^ACP_Runtime) -> (contracts.Acp_Fault_Input, bool) {
	turn_error, status := acp_copilot_log_check(r.turn_outcome.copilot)
	acp_turn_log_warn(r, status, .other)
	return acp_copilot_turn_fault_input(turn_error)
}

// acp_copilot_home resolves the Copilot home from a launch environment:
// the profile's config_dir, else COPILOT_HOME, else $HOME/.copilot
// (temp-allocated).
acp_copilot_home :: proc(pp: ^Provider_Profile, env: []string) -> string {
	d, _ := contracts.provider_descriptor("copilot")
	return bridge_provider_config_dir(d, pp, env)
}

// ---- the events file -------------------------------------------------------------

acp_copilot_log_begin :: proc(home, session: string) -> (b: ACP_Copilot_Log_Baseline, status: ACP_Turn_Log_Status) {
	if home == "" || !acp_turn_log_session_id_valid(session) do return b, .Absent
	root, rooted := bridge_os_realpath(home, context.temp_allocator)
	if !rooted do return b, .Absent
	// Copilot creates session-state/<id> at session/new; without it there is
	// nothing this turn could be checked against.
	_, dir_status := acp_turn_log_managed_path(root, {"session-state", session}, false)
	if dir_status != .Ok do return b, dir_status
	path, file_status := acp_turn_log_managed_path(root, {"session-state", session, COPILOT_EVENTS_FILE}, true)
	switch file_status {
	case .Rejected, .Unreadable:
		return b, file_status
	case .Absent:
	case .Ok:
		size, sized := acp_copilot_file_size(path)
		if !sized do return b, .Unreadable
		dev, ino, identified := bridge_os_file_dev_ino(path)
		if !identified do return b, .Rejected
		b.has_identity = true; b.device = dev; b.inode = ino; b.start_offset = size
	}
	context.allocator = runtime.heap_allocator()
	b.root = strings.clone(root); b.session = strings.clone(session)
	return b, .Ok
}

// acp_copilot_log_check reads the events the turn appended, from the same
// unlinked file (or one the turn created).
acp_copilot_log_check :: proc(b: ACP_Copilot_Log_Baseline) -> (e: ACP_Copilot_Turn_Error, status: ACP_Turn_Log_Status) {
	if b.root == "" do return {}, .Absent
	path, st := acp_turn_log_managed_path(b.root, {"session-state", b.session, COPILOT_EVENTS_FILE}, true)
	if st != .Ok do return {}, st
	if b.has_identity {
		dev, ino, identified := bridge_os_file_dev_ino(path)
		if !identified || dev != b.device || ino != b.inode do return {}, .Rejected
	}
	data, read := acp_copilot_read_from(path, b.start_offset)
	if !read do return {}, .Unreadable
	return acp_copilot_turn_error(data), .Ok
}

@(private = "file")
acp_copilot_file_size :: proc(path: string) -> (i64, bool) {
	f, err := os.open(path)
	if err != nil do return 0, false
	defer os.close(f)
	size, serr := os.file_size(f)
	return size, serr == nil
}

// The bytes after offset, at most the last COPILOT_EVENTS_MAX_READ of them
// (cut at a line start). A file that shrank below the baseline was rewritten:
// unreadable. Temp-allocated.
@(private = "file")
acp_copilot_read_from :: proc(path: string, offset: i64) -> (data: string, ok: bool) {
	f, err := os.open(path)
	if err != nil do return "", false
	defer os.close(f)
	size, serr := os.file_size(f)
	if serr != nil || size < offset do return "", false
	start := max(offset, size - COPILOT_EVENTS_MAX_READ)
	buf := make([]byte, int(size - start), context.temp_allocator)
	got := 0
	for got < len(buf) {
		n, rerr := os.read_at(f, buf[got:], start + i64(got))
		if n <= 0 || rerr != nil do break
		got += n
	}
	text := string(buf[:got])
	if start > offset {
		nl := strings.index_byte(text, '\n')
		text = text[nl + 1:] if nl >= 0 else ""
	}
	return text, true
}

// acp_copilot_turn_error finds the turn's final error: the last session.error
// that no later assistant.message answered (a rate limit that Copilot retried
// on another model, then answered, is not a failure). Lines that are not JSON
// (a partial last line) are skipped.
acp_copilot_turn_error :: proc(events: string) -> (e: ACP_Copilot_Turn_Error) {
	rest := events
	for line in strings.split_lines_iterator(&rest) {
		trimmed := strings.trim_space(line)
		if trimmed == "" || trimmed[0] != '{' do continue
		root, err := json.parse_string(trimmed, .JSON, true, context.temp_allocator)
		if err != nil do continue
		obj, _ := root.(json.Object)
		kind, _ := obj["type"].(json.String)
		switch kind {
		case "assistant.message":
			e = {}
		case "session.error":
			data, _ := obj["data"].(json.Object)
			e = {found = true}
			e.error_type, _ = data["errorType"].(json.String)
			e.error_code, _ = data["errorCode"].(json.String)
			e.message, _ = data["message"].(json.String)
			if code, is_int := data["statusCode"].(json.Integer); is_int do e.status_code = int(code)
		}
	}
	return
}

// ---- classification ---------------------------------------------------------------

// acp_copilot_turn_fault_input turns the turn's final error into the fault
// input acp_classify_fault matches against the Copilot acp_rules: error_type
// is the CAPI errorCode when there is one (quota_exceeded,
// user_weekly_rate_limited, ...), else the errorType category. Only the
// "quota" and "rate_limit" categories fail the turn; any other error (a bad
// request, a policy refusal, a lost connection) finishes the turn as before,
// with Copilot's own "Error: ..." message in the transcript. Temp-allocated.
acp_copilot_turn_fault_input :: proc(e: ACP_Copilot_Turn_Error) -> (input: contracts.Acp_Fault_Input, ok: bool) {
	if !e.found do return {}, false
	if e.error_type != "quota" && e.error_type != "rate_limit" do return {}, false
	input.error_type = e.error_code if e.error_code != "" else e.error_type
	input.http_status = e.status_code
	input.message = e.message
	if e.status_code > 0 do input.data_json = fmt.tprintf(`{{"status":%d}}`, e.status_code)
	return input, true
}
