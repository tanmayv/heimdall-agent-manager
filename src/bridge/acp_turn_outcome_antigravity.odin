package main

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:time"
import contracts "odin_test:contracts"

// Antigravity session-log reader (REQ-AGYQ-2), the Antigravity_Session_Log
// turn outcome. agy writes each ACP session's trajectory to
// <home>/antigravity-cli/conversations/<sessionId>.db (agy 1.5.25 under
// ~/.gemini), or antigravity-acp/conversations under a GEMINI_HOME profile
// (t3code). Table `steps` (idx, step_type, status, step_payload blob, ...);
// step_type 14 = user input, 15 = planner response, 17 = error message, whose
// protobuf payload embeds the upstream error as plain text. When Google
// refuses a prompt (quota, rate limit, account verification) the ACP result is
// still end_turn; the turn's last step is the error.
//
// The reader mirrors t3code AntigravityTurnOutcome.ts / AntigravityProfilePaths.ts:
//   - home: this instance's own launch environment (GEMINI_HOME, else
//     $HOME/.gemini), never the bridge's, so two profiles never read each
//     other's logs;
//   - the session id must match ^[\w-]+$; every path component below the
//     canonical home is lstat'ed (no symlink, expected type) and the db's
//     realpath must equal its path; the db checked after the turn must be the
//     file (dev/ino) seen before it, unless the turn created it;
//   - SQLite opened read-only with a 100 ms busy timeout; only steps after the
//     baseline max(idx) count, so an earlier turn's error is never re-read;
//   - any failure drops to typed-only: the stop reason alone decides
//     (refusal = quota exhausted), and the turn is never failed for it.

AGY_STEP_PLANNER_RESPONSE :: 15
AGY_STEP_ERROR_MESSAGE :: 17
// The harness error text leads the payload; a Go stack trace may follow it.
AGY_MAX_ERROR_PAYLOAD :: 16_384
AGY_SESSION_ID_MAX :: 128

@(private = "file")
AGY_SQLITE_OPEN_READONLY :: 0x00000001
@(private = "file")
AGY_SQLITE_NULL :: 5

// Searched in order: agy 1.5.25's own layout first, then t3code's.
@(private = "file")
AGY_CONVERSATION_TOPS := [?]string{"antigravity-cli", "antigravity-acp"}

ACP_Agy_Log_Status :: enum u8 {
	Ok,
	Absent,     // no log for this session (not an error)
	Rejected,   // a link, a wrong type or a replaced file: never read
	Unreadable, // SQLite failed
}

// Baseline taken before a prompt. root == "": no session log; the stop reason
// alone decides. Strings are heap-owned (acp_agy_log_baseline_delete).
ACP_Agy_Log_Baseline :: struct {
	root, top, db_name: string,
	// The db existed at the baseline: the check needs the very same file.
	has_identity: bool,
	device, inode: u64,
	start_idx:    i64, // max(idx) before the prompt; -1 for no file or table yet
}

// The last step the turn added (found=false: none). payload is temp-allocated.
ACP_Agy_Step :: struct {
	found:         bool,
	step_type:     i64,
	payload:       string,
	reached_model: bool, // a planner response exists within this turn
}

acp_agy_log_baseline_delete :: proc(b: ^ACP_Agy_Log_Baseline) {
	context.allocator = runtime.heap_allocator()
	delete(b.root); delete(b.db_name)
	b^ = {}
}

// ---- runtime glue -------------------------------------------------------------

acp_agy_turn_begin :: proc(r: ^ACP_Runtime) {
	t := &r.turn_outcome
	if !t.home_resolved {
		t.home_resolved = true
		acp_runtime_replace(&t.home, acp_agy_runtime_home(r))
	}
	status: ACP_Agy_Log_Status
	t.agy, status = acp_agy_log_begin(t.home, r.session)
	acp_agy_warn(r, status)
}

acp_agy_turn_check :: proc(r: ^ACP_Runtime, stop_reason: string) -> (contracts.Acp_Fault_Input, bool) {
	step, status := acp_agy_log_check(r.turn_outcome.agy)
	acp_agy_warn(r, status)
	return acp_agy_turn_fault_input(stop_reason, step, time.now())
}

// The Antigravity home the instance's agy child uses: its profile's child
// environment (profile env rows over the bridge env) plus the ACP recipe's
// fixed pairs, resolved like every other config dir. "" when the profile
// cannot be read (typed-only).
acp_agy_runtime_home :: proc(r: ^ACP_Runtime) -> string {
	pp, perr := profile_lookup(r.provider, r.profile)
	if perr != .None do return ""
	env, ok := profile_child_env(&pp)
	if !ok do return ""
	return acp_agy_home(&pp, acp_descriptor_child_env(env, r.descriptor, ""))
}

// acp_agy_home resolves the Antigravity home from a launch environment:
// GEMINI_HOME, else $HOME/.gemini (temp-allocated).
acp_agy_home :: proc(pp: ^Provider_Profile, env: []string) -> string {
	d, _ := contracts.provider_descriptor("antigravity")
	return bridge_provider_config_dir(d, pp, env)
}

// One warning per runtime for a log that exists but cannot be used.
@(private = "file")
acp_agy_warn :: proc(r: ^ACP_Runtime, status: ACP_Agy_Log_Status) {
	if status != .Rejected && status != .Unreadable do return
	if r.turn_outcome.warned do return
	r.turn_outcome.warned = true
	blog_warn(.internal, blog_provider(r.provider), blog_sym(.stage, .sqlite), blog_sym(.reason, .denied if status == .Rejected else .unknown))
}

// ---- paths --------------------------------------------------------------------

acp_agy_session_id_valid :: proc(id: string) -> bool {
	if id == "" || len(id) > AGY_SESSION_ID_MAX do return false
	for i in 0 ..< len(id) {
		ch := id[i]
		if !((ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') || (ch >= '0' && ch <= '9') || ch == '_' || ch == '-') do return false
	}
	return true
}

// acp_agy_managed_path proves root/segments is at its literal path: every
// component exists with the expected type (the last a regular file when
// `file`, else directories) and none is a symlink, and realpath(path) == path.
// Absent: a component does not exist. path is temp-allocated.
acp_agy_managed_path :: proc(root: string, segments: []string, file: bool) -> (path: string, status: ACP_Agy_Log_Status) {
	path = root
	for seg, i in segments {
		path = profile_join(path, seg)
		fi, err := os.lstat(path, context.temp_allocator)
		if err == .Not_Exist do return path, .Absent
		if err != nil || fi.type == .Symlink do return path, .Rejected
		want: os.File_Type = .Regular if file && i == len(segments) - 1 else .Directory
		if fi.type != want do return path, .Rejected
	}
	real, ok := bridge_os_realpath(path, context.temp_allocator)
	if !ok || real != path do return path, .Rejected
	return path, .Ok
}

// acp_agy_log_begin finds this session's log under home and reads its
// baseline. A log in agy's own layout wins; with no db yet, the first existing
// conversations directory is kept (the prompt may create the file).
acp_agy_log_begin :: proc(home, session: string) -> (b: ACP_Agy_Log_Baseline, status: ACP_Agy_Log_Status) {
	b.start_idx = -1
	if home == "" || !acp_agy_session_id_valid(session) do return b, .Absent
	root, rooted := bridge_os_realpath(home, context.temp_allocator)
	if !rooted do return b, .Absent
	db_name := strings.concatenate({session, ".db"}, context.temp_allocator)
	empty_top := ""
	for top in AGY_CONVERSATION_TOPS {
		_, dir_status := acp_agy_managed_path(root, {top, "conversations"}, false)
		if dir_status == .Absent do continue
		if dir_status != .Ok do return b, dir_status
		path, file_status := acp_agy_managed_path(root, {top, "conversations", db_name}, true)
		switch file_status {
		case .Absent:
			if empty_top == "" do empty_top = top
			continue
		case .Rejected, .Unreadable:
			return b, file_status
		case .Ok:
			idx, read := acp_agy_log_max_idx(path)
			if !read do return b, .Unreadable
			dev, ino, identified := bridge_os_file_dev_ino(path)
			if !identified do return b, .Rejected
			acp_agy_baseline_set(&b, root, top, db_name)
			b.has_identity = true; b.device = dev; b.inode = ino; b.start_idx = idx
			return b, .Ok
		}
	}
	if empty_top == "" do return b, .Absent
	acp_agy_baseline_set(&b, root, empty_top, db_name)
	return b, .Ok
}

@(private = "file")
acp_agy_baseline_set :: proc(b: ^ACP_Agy_Log_Baseline, root, top, db_name: string) {
	context.allocator = runtime.heap_allocator()
	b.root = strings.clone(root); b.top = top; b.db_name = strings.clone(db_name)
}

// acp_agy_log_check reads the last step after the baseline, from the same
// unlinked file (or one the turn created).
acp_agy_log_check :: proc(b: ACP_Agy_Log_Baseline) -> (step: ACP_Agy_Step, status: ACP_Agy_Log_Status) {
	if b.root == "" do return {}, .Absent
	path, st := acp_agy_managed_path(b.root, {b.top, "conversations", b.db_name}, true)
	if st != .Ok do return {}, st
	if b.has_identity {
		dev, ino, identified := bridge_os_file_dev_ino(path)
		if !identified || dev != b.device || ino != b.inode do return {}, .Rejected
	}
	read: bool
	step, read = acp_agy_log_last_step(path, b.start_idx)
	if !read do return {}, .Unreadable
	return step, .Ok
}

// ---- SQLite (read-only) ---------------------------------------------------------

// Opens path read-only; has_steps reports whether the steps table exists yet.
@(private = "file")
acp_agy_sqlite_open :: proc(path: string) -> (db: Task_Chain_Search_SQLite, has_steps, ok: bool) {
	cpath := strings.clone_to_cstring(path, context.temp_allocator)
	if sqlite3_open_v2(cpath, &db, AGY_SQLITE_OPEN_READONLY, nil) != TASK_CHAIN_SEARCH_SQLITE_OK {
		if db != nil do sqlite3_close(db)
		return nil, false, false
	}
	sqlite3_busy_timeout(db, 100)
	stmt: Task_Chain_Search_Stmt
	if sqlite3_prepare_v2(db, "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'steps'", -1, &stmt, nil) != TASK_CHAIN_SEARCH_SQLITE_OK {
		sqlite3_close(db)
		return nil, false, false
	}
	rc := sqlite3_step(stmt)
	sqlite3_finalize(stmt)
	if rc != TASK_CHAIN_SEARCH_SQLITE_ROW && rc != TASK_CHAIN_SEARCH_SQLITE_DONE {
		sqlite3_close(db)
		return nil, false, false
	}
	return db, rc == TASK_CHAIN_SEARCH_SQLITE_ROW, true
}

acp_agy_log_max_idx :: proc(path: string) -> (idx: i64, ok: bool) {
	db, has_steps, opened := acp_agy_sqlite_open(path)
	if !opened do return -1, false
	defer sqlite3_close(db)
	if !has_steps do return -1, true
	stmt: Task_Chain_Search_Stmt
	if sqlite3_prepare_v2(db, "SELECT max(idx) FROM steps", -1, &stmt, nil) != TASK_CHAIN_SEARCH_SQLITE_OK do return -1, false
	defer sqlite3_finalize(stmt)
	if sqlite3_step(stmt) != TASK_CHAIN_SEARCH_SQLITE_ROW do return -1, false
	if sqlite3_column_type(stmt, 0) == AGY_SQLITE_NULL do return -1, true
	return sqlite3_column_int64(stmt, 0), true
}

// The turn's final step (idx > after) and whether the model answered within it.
acp_agy_log_last_step :: proc(path: string, after: i64) -> (step: ACP_Agy_Step, ok: bool) {
	db, has_steps, opened := acp_agy_sqlite_open(path)
	if !opened do return {}, false
	defer sqlite3_close(db)
	if !has_steps do return {}, true
	stmt: Task_Chain_Search_Stmt
	if sqlite3_prepare_v2(db, "SELECT step_type, substr(step_payload, 1, ?2) FROM steps WHERE idx > ?1 ORDER BY idx DESC LIMIT 1", -1, &stmt, nil) != TASK_CHAIN_SEARCH_SQLITE_OK do return {}, false
	sqlite3_bind_int64(stmt, 1, after)
	sqlite3_bind_int(stmt, 2, AGY_MAX_ERROR_PAYLOAD)
	rc := sqlite3_step(stmt)
	if rc == TASK_CHAIN_SEARCH_SQLITE_ROW {
		step.found = true
		step.step_type = sqlite3_column_int64(stmt, 0)
		blob := sqlite3_column_blob(stmt, 1)
		n := int(sqlite3_column_bytes(stmt, 1))
		if blob != nil && n > 0 do step.payload = strings.clone(string((cast([^]byte)blob)[:n]), context.temp_allocator)
	}
	sqlite3_finalize(stmt)
	if rc != TASK_CHAIN_SEARCH_SQLITE_ROW && rc != TASK_CHAIN_SEARCH_SQLITE_DONE do return {}, false
	if !step.found do return step, true
	if sqlite3_prepare_v2(db, "SELECT 1 FROM steps WHERE idx > ?1 AND step_type = ?2 LIMIT 1", -1, &stmt, nil) != TASK_CHAIN_SEARCH_SQLITE_OK do return {}, false
	sqlite3_bind_int64(stmt, 1, after)
	sqlite3_bind_int(stmt, 2, AGY_STEP_PLANNER_RESPONSE)
	rc = sqlite3_step(stmt)
	sqlite3_finalize(stmt)
	if rc != TASK_CHAIN_SEARCH_SQLITE_ROW && rc != TASK_CHAIN_SEARCH_SQLITE_DONE do return {}, false
	step.reached_model = rc == TASK_CHAIN_SEARCH_SQLITE_ROW
	return step, true
}

// ---- classification ---------------------------------------------------------------

// acp_agy_turn_fault_input turns the turn's evidence into the fault input
// acp_classify_fault matches against the Antigravity acp_rules (t3code
// turnFailure):
//   - stopReason refusal (agy's mapping of QUOTA_EXHAUSTED), or an error step
//     whose details name reason QUOTA_EXHAUSTED: QUOTA_EXHAUSTED, 429;
//   - a 403 PERMISSION_DENIED body with ErrorInfo VALIDATION_REQUIRED:
//     VALIDATION_REQUIRED, 403;
//   - an API error with HTTP 429 or status RESOURCE_EXHAUSTED: RESOURCE_EXHAUSTED, 429;
//   - anything else (no error step, another or unparsed error): no fault, the
//     turn finishes normally as before.
// The provider's reset time travels as data.retry_after_ms. Temp-allocated.
acp_agy_turn_fault_input :: proc(stop_reason: string, step: ACP_Agy_Step, now: time.Time) -> (input: contracts.Acp_Fault_Input, ok: bool) {
	has_error := step.found && step.step_type == AGY_STEP_ERROR_MESSAGE
	if !has_error && stop_reason != "refusal" do return {}, false
	text := step.payload if has_error else ""
	api := acp_agy_api_error(text)
	if stop_reason == "refusal" || acp_agy_quota_reason(text) {
		return acp_agy_fault_input("QUOTA_EXHAUSTED", 429, api.message, acp_agy_reset_ms(text, now)), true
	}
	if acp_agy_verification_required(text) do return acp_agy_fault_input("VALIDATION_REQUIRED", 403, api.message, 0), true
	if api.found && (api.http_status == 429 || api.status == "RESOURCE_EXHAUSTED") {
		return acp_agy_fault_input("RESOURCE_EXHAUSTED", 429, api.message, acp_agy_reset_ms(text, now)), true
	}
	return {}, false
}

@(private = "file")
acp_agy_fault_input :: proc(error_type: string, http_status: int, message: string, retry_ms: i64) -> contracts.Acp_Fault_Input {
	data := fmt.tprintf(`{{"status":%d}}`, http_status)
	if retry_ms > 0 do data = fmt.tprintf(`{{"status":%d,"retry_after_ms":%d}}`, http_status, retry_ms)
	return {error_type = error_type, http_status = http_status, message = message, data_json = data}
}

ACP_Agy_Api_Error :: struct {
	found:       bool,
	http_status: int,
	status:      string, // gRPC status name, or an HTTP status line ("502 Bad Gateway")
	message:     string,
}

// acp_agy_api_error finds the harness's rendering of a Google API error:
// "Error NNN, Message: <msg>, Status: <STATUS>" (agy 1.4) or
// "<STATUS> (code NNN): <msg>" (agy 1.5 with a Google account).
acp_agy_api_error :: proc(text: string) -> (e: ACP_Agy_Api_Error) {
	if e = acp_agy_api_error_go(text); e.found do return
	return acp_agy_api_error_status(text)
}

@(private = "file")
API_ERROR_MESSAGE :: ", Message: "
@(private = "file")
API_ERROR_STATUS :: ", Status: "

// "Error NNN, Message: " starting at text[i]: the index just past it, or -1.
@(private = "file")
acp_agy_api_error_head :: proc(text: string, i: int) -> int {
	if !strings.has_prefix(text[i:], "Error ") || i + 9 > len(text) do return -1
	if !acp_agy_digits(text[i + 6:i + 9]) do return -1
	if !strings.has_prefix(text[i + 9:], API_ERROR_MESSAGE) do return -1
	return i + 9 + len(API_ERROR_MESSAGE)
}

@(private = "file")
acp_agy_api_error_go :: proc(text: string) -> (e: ACP_Agy_Api_Error) {
	from := 0
	for {
		at := strings.index(text[from:], "Error ")
		if at < 0 do return
		i := from + at
		from = i + 1
		start := acp_agy_api_error_head(text, i)
		if start < 0 do continue
		// The message stops at ", Status: " and never spans the next error.
		status_at := strings.index(text[start:], API_ERROR_STATUS)
		if status_at <= 0 do continue
		next := strings.index(text[start:], "Error ")
		if next >= 0 && next < status_at && acp_agy_api_error_head(text, start + next) >= 0 do continue
		s := start + status_at + len(API_ERROR_STATUS)
		j := s
		for j < len(text) && ((text[j] >= 'A' && text[j] <= 'Z') || text[j] == '_') do j += 1
		if j == s {
			if s + 3 > len(text) || !acp_agy_digits(text[s:s + 3]) do continue
			j = s + 3
			for j < len(text) && text[j] != ',' && text[j] != '\n' do j += 1
		}
		e.http_status, _ = strconv.parse_int(text[i + 6:i + 9])
		e.status = text[s:j]
		e.message = strings.trim_space(text[start:start + status_at])
		e.found = true
		return
	}
}

@(private = "file")
acp_agy_api_error_status :: proc(text: string) -> (e: ACP_Agy_Api_Error) {
	CODE :: " (code "
	from := 0
	for {
		at := strings.index(text[from:], CODE)
		if at < 0 do return
		i := from + at
		from = i + 1
		k := i
		for k > 0 && ((text[k - 1] >= 'A' && text[k - 1] <= 'Z') || text[k - 1] == '_') do k -= 1
		if k == i do continue
		c := i + len(CODE)
		if c + 6 > len(text) || !acp_agy_digits(text[c:c + 3]) || text[c + 3:c + 6] != "): " do continue
		m := c + 6
		j := m
		for j < len(text) && !acp_agy_control(text, j) do j += 1
		if j == m do continue
		e.http_status, _ = strconv.parse_int(text[c:c + 3])
		e.status = text[k:i]
		e.message = strings.trim_space(text[m:j])
		e.found = true
		return
	}
}

// A control character (C0, DEL or a UTF-8 encoded C1) at text[j].
@(private = "file")
acp_agy_control :: proc(text: string, j: int) -> bool {
	ch := text[j]
	if ch < 0x20 || ch == 0x7f do return true
	return ch == 0xc2 && j + 1 < len(text) && text[j + 1] >= 0x80 && text[j + 1] <= 0x9f
}

@(private = "file")
acp_agy_digits :: proc(s: string) -> bool {
	if s == "" do return false
	for i in 0 ..< len(s) do if s[i] < '0' || s[i] > '9' do return false
	return true
}

@(private = "file")
acp_agy_word :: proc(ch: u8) -> bool {
	return (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') || (ch >= '0' && ch <= '9') || ch == '_'
}

// acp_agy_key_value returns the index just past `key"?\s*:\s*"?` for the
// occurrence of key at text[i] (a word boundary before key), or -1.
@(private = "file")
acp_agy_key_value :: proc(text: string, i: int, key: string) -> int {
	if i > 0 && acp_agy_word(text[i - 1]) do return -1
	j := i + len(key)
	if j < len(text) && text[j] == '"' do j += 1
	for j < len(text) && acp_agy_space(text[j]) do j += 1
	if j >= len(text) || text[j] != ':' do return -1
	j += 1
	for j < len(text) && acp_agy_space(text[j]) do j += 1
	if j < len(text) && text[j] == '"' do j += 1
	return j
}

@(private = "file")
acp_agy_space :: proc(ch: u8) -> bool {
	return ch == ' ' || ch == '\t' || ch == '\n' || ch == '\r' || ch == '\v' || ch == '\f'
}

// The error details name reason QUOTA_EXHAUSTED, as a Go map
// (`reason:QUOTA_EXHAUSTED`) or a JSON body (`"reason": "QUOTA_EXHAUSTED"`).
acp_agy_quota_reason :: proc(text: string) -> bool {
	from := 0
	for {
		at := strings.index(text[from:], "reason")
		if at < 0 do return false
		i := from + at
		from = i + 1
		v := acp_agy_key_value(text, i, "reason")
		if v < 0 || !strings.has_prefix(text[v:], "QUOTA_EXHAUSTED") do continue
		end := v + len("QUOTA_EXHAUSTED")
		if end >= len(text) || !acp_agy_word(text[end]) do return true
	}
}

// A 403 PERMISSION_DENIED JSON body whose details carry the cloudcode-pa
// ErrorInfo VALIDATION_REQUIRED (the Google account must be verified).
acp_agy_verification_required :: proc(text: string) -> bool {
	from := 0
	for {
		at := strings.index_byte(text[from:], '{')
		if at < 0 do return false
		i := from + at
		from = i + 1
		j := i + 1
		for j < len(text) && acp_agy_space(text[j]) do j += 1
		if !strings.has_prefix(text[j:], `"error"`) do continue
		j += len(`"error"`)
		for j < len(text) && acp_agy_space(text[j]) do j += 1
		if j >= len(text) || text[j] != ':' do continue
		body, closed := acp_agy_balanced_object(text, i)
		if closed && acp_agy_verification_body(body) do return true
	}
}

@(private = "file")
acp_agy_verification_body :: proc(body: string) -> bool {
	root, err := json.parse_string(body, .JSON, true, context.temp_allocator)
	if err != nil do return false
	top, _ := root.(json.Object)
	e, _ := top["error"].(json.Object)
	code, _ := e["code"].(json.Integer)
	status, _ := e["status"].(json.String)
	if code != 403 || status != "PERMISSION_DENIED" do return false
	details, _ := e["details"].(json.Array)
	for item in details {
		d, _ := item.(json.Object)
		kind, _ := d["@type"].(json.String)
		domain, _ := d["domain"].(json.String)
		reason, _ := d["reason"].(json.String)
		if kind == "type.googleapis.com/google.rpc.ErrorInfo" && domain == "cloudcode-pa.googleapis.com" && reason == "VALIDATION_REQUIRED" do return true
	}
	return false
}

// The JSON object starting at text[start] ('{'), string-aware.
@(private = "file")
acp_agy_balanced_object :: proc(text: string, start: int) -> (string, bool) {
	depth := 0
	in_string, escaped := false, false
	for i in start ..< len(text) {
		ch := text[i]
		if in_string {
			if escaped do escaped = false
			else if ch == '\\' do escaped = true
			else if ch == '"' do in_string = false
			continue
		}
		switch ch {
		case '"': in_string = true
		case '{': depth += 1
		case '}':
			depth -= 1
			if depth == 0 do return text[start:i + 1], true
		}
	}
	return "", false
}

// acp_agy_reset_ms is the provider-stated wait (t3code resetAtFrom): the
// quotaResetTimeStamp (RFC 3339, if still ahead), else quotaResetDelay, else
// google.rpc.RetryInfo retryDelay, else "Resets in <go duration>". 0 when none;
// capped at PROVIDER_FAULT_MAX_RETRY_MS.
acp_agy_reset_ms :: proc(text: string, now: time.Time) -> i64 {
	if ms := acp_agy_reset_timestamp_ms(text, now); ms > 0 do return ms
	for key in ([]string{"quotaResetDelay", "retryDelay"}) {
		if ms := acp_agy_delay_ms(text, key); ms > 0 do return ms
	}
	return acp_agy_resets_in_ms(text)
}

@(private = "file")
acp_agy_reset_timestamp_ms :: proc(text: string, now: time.Time) -> i64 {
	KEY :: "quotaResetTimeStamp"
	from := 0
	for {
		at := strings.index(text[from:], KEY)
		if at < 0 do return 0
		i := from + at
		from = i + 1
		v := acp_agy_key_value(text, i, KEY)
		if v < 0 do continue
		j := v
		for j < len(text) && !acp_agy_space(text[j]) && !strings.contains_rune(`]",}`, rune(text[j])) do j += 1
		at_time, ok := contracts.provider_fault_rfc3339(text[v:j])
		if !ok do return 0
		ms := i64(time.duration_milliseconds(time.diff(now, at_time)))
		return min(ms, contracts.PROVIDER_FAULT_MAX_RETRY_MS) if ms > 0 else 0
	}
}

@(private = "file")
acp_agy_delay_ms :: proc(text, key: string) -> i64 {
	from := 0
	for {
		at := strings.index(text[from:], key)
		if at < 0 do return 0
		i := from + at
		from = i + 1
		v := acp_agy_key_value(text, i, key)
		if v < 0 do continue
		ms, n, ok := contracts.provider_fault_go_duration(text[v:])
		if !ok do continue
		end := v + n
		if end < len(text) && !acp_agy_space(text[end]) && !strings.contains_rune(`]",}`, rune(text[end])) do continue
		if ms > 0 do return ms
	}
}

@(private = "file")
acp_agy_resets_in_ms :: proc(text: string) -> i64 {
	KEY :: "Resets in "
	from := 0
	for {
		at := strings.index(text[from:], KEY)
		if at < 0 do return 0
		i := from + at
		from = i + 1
		if i > 0 && acp_agy_word(text[i - 1]) do continue
		v := i + len(KEY)
		ms, n, ok := contracts.provider_fault_go_duration(text[v:])
		if !ok do continue
		end := v + n
		if end < len(text) && (acp_agy_word(text[end]) || (text[end] == '.' && end + 1 < len(text) && text[end + 1] >= '0' && text[end + 1] <= '9')) do continue
		if ms > 0 do return ms
	}
}
