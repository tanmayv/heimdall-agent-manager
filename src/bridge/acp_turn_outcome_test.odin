package main

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"
import contracts "odin_test:contracts"

// REQ-AGYQ-1/2/4/6: Antigravity's post-turn session-log check. Hermetic: each
// test builds its own temp home with a synthetic `steps` db (the real agy
// schema's columns that are read) and never touches ~/.gemini.

@(private = "file") AGY_USER_INPUT :: 14
@(private = "file") AGY_PLANNER :: 15
@(private = "file") AGY_ERROR :: 17

// The real error-step text (agy 1.5.25, riverwood 2026-12-08), trimmed.
@(private = "file")
AGY_REAL_QUOTA :: "Individual quota reached. Please upgrade your subscription to increase your limits. Resets in 123h22m46s.\x12\x87\x01RESOURCE_EXHAUSTED (code 429): Individual quota reached. Please upgrade your subscription to increase your limits. Resets in 123h22m46s.\x1a\xaf\tHTTP 429 Too Many Requests\nSherlog: \n\n{\n  \"error\": {\n    \"code\": 429,\n    \"details\": [\n      {\n        \"@type\": \"type.googleapis.com/google.rpc.ErrorInfo\",\n        \"domain\": \"cloudcode-pa.googleapis.com\",\n        \"metadata\": {\n          \"model\": \"gemini-4-neon-high\",\n          \"quotaResetDelay\": \"122h59m9.317305536s\",\n          \"quotaResetTimeStamp\": \"2026-12-13T08:24:00Z\",\n          \"uiMessage\": \"true\"\n        },\n        \"reason\": \"QUOTA_EXHAUSTED\"\n      },\n      {\n        \"@type\": \"type.googleapis.com/google.rpc.RetryInfo\",\n        \"retryDelay\": \"442749.317305536s\"\n      }\n    ],\n    \"message\": \"Individual quota reached. Please upgrade your subscription to increase your limits. Resets in 122h59m9s.\",\n    \"status\": \"RESOURCE_EXHAUSTED\"\n  }\n}"
// The same error without the JSON body: only the message states the reset.
@(private = "file")
AGY_STATUS_QUOTA :: "\x12nRESOURCE_EXHAUSTED (code 429): Individual quota reached. Please upgrade your subscription to increase your limits. Resets in 123h22m46s.\x1a\x80\x01HTTP 429 Too Many Requests\n\n{\"error\":{\"code\":429,\"details\":[{\"@type\":\"type.googleapis.com/google.rpc.ErrorInfo\",\"reason\":\"QUOTA_EXHAUSTED\"}],\"status\":\"RESOURCE_EXHAUSTED\"}}"
// t3code AntigravityTurnOutcome.test.ts samples (agy 1.4.5 Go-map rendering).
@(private = "file")
AGY_T3_QUOTA :: "\n$Agent execution terminated due to error.\x12agent executor error: Error 429, Message: Quota exhausted for test model., Status: RESOURCE_EXHAUSTED, Details: [map[@type:type.googleapis.com/google.rpc.RetryInfo retryDelay:42s] map[@type:type.googleapis.com/google.rpc.ErrorInfo domain:googleapis.com metadata:map[quotaResetDelay:3600s quotaResetTimeStamp:soon] reason:QUOTA_EXHAUSTED]]\n(1) attached stack trace"
@(private = "file")
AGY_T3_RATE :: "\n$Agent execution terminated due to error.\x12agent executor error: Error 429, Message: Resource has been exhausted (e.g. check quota)., Status: RESOURCE_EXHAUSTED, Details: [map[@type:type.googleapis.com/google.rpc.ErrorInfo domain:cloudcode-pa.googleapis.com reason:RATE_LIMIT_EXCEEDED] map[@type:type.googleapis.com/google.rpc.RetryInfo retryDelay:42s]]\n(1) attached stack trace"
@(private = "file")
AGY_T3_INVALID :: "\n$Agent execution terminated due to error.\x12agent executor error: Error 400, Message: Request contains an invalid argument., Status: INVALID_ARGUMENT, Details: []"
@(private = "file")
AGY_T3_BAD_GATEWAY :: "agent executor error: Error 502, Message: Bad Gateway: Failed to connect to backend API, Status: 502 Bad Gateway, Details: []"
@(private = "file")
AGY_T3_VERIFY :: "Verification Required\x12PERMISSION_DENIED (code 403): Verify your account to continue.\x1aHTTP 403 Forbidden\n\n{\n  \"error\": {\n    \"code\": 403,\n    \"details\": [\n      {\"@type\": \"type.googleapis.com/google.rpc.Help\", \"links\": []},\n      {\n        \"@type\": \"type.googleapis.com/google.rpc.ErrorInfo\",\n        \"domain\": \"cloudcode-pa.googleapis.com\",\n        \"metadata\": {\"validation_url\": \"https://accounts.google.com/v3/signin/continue?plt=fixture\"},\n        \"reason\": \"VALIDATION_REQUIRED\"\n      }\n    ],\n    \"message\": \"Verify your account to continue.\",\n    \"status\": \"PERMISSION_DENIED\"\n  }\n}\n"
// A 403 without the verification ErrorInfo is an ordinary error (no fault).
@(private = "file")
AGY_PLAIN_403 :: "PERMISSION_DENIED (code 403): The caller does not have permission.\x1aHTTP 403 Forbidden\n\n{\"error\":{\"code\":403,\"details\":[],\"message\":\"The caller does not have permission.\",\"status\":\"PERMISSION_DENIED\"}}"

@(private = "file")
AGY_FIXED_NOW :: "2026-12-08T05:24:51Z"

@(private = "file")
agy_test_now :: proc() -> time.Time {
	now, _ := contracts.provider_fault_rfc3339(AGY_FIXED_NOW)
	return now
}

@(private = "file")
agy_error_step :: proc(payload: string) -> ACP_Agy_Step {
	return {found = true, step_type = AGY_ERROR, payload = payload}
}

@(private = "file")
RESETS_123H :: 123 * contracts.PROVIDER_FAULT_HOUR_MS + 22 * contracts.PROVIDER_FAULT_MINUTE_MS + 46 * contracts.PROVIDER_FAULT_SECOND_MS

@(test)
acp_agy_turn_fault_input_classifies_like_t3code :: proc(t: ^testing.T) {
	now := agy_test_now()
	// The real error: the reset timestamp (2026-12-13T08:24:00Z) wins.
	in_, ok := acp_agy_turn_fault_input("end_turn", agy_error_step(AGY_REAL_QUOTA), now)
	testing.expect(t, ok && in_.error_type == "QUOTA_EXHAUSTED" && in_.http_status == 429)
	until_reset := (5 * 24 + 2) * contracts.PROVIDER_FAULT_HOUR_MS + 59 * contracts.PROVIDER_FAULT_MINUTE_MS + 9 * contracts.PROVIDER_FAULT_SECOND_MS
	testing.expect(t, strings.contains(in_.data_json, fmt.tprintf(`"retry_after_ms":%d`, until_reset)), in_.data_json)
	testing.expect_value(t, in_.message, "Individual quota reached. Please upgrade your subscription to increase your limits. Resets in 123h22m46s.")
	// Only the message states the reset: "Resets in 123h22m46s".
	in_, ok = acp_agy_turn_fault_input("end_turn", agy_error_step(AGY_STATUS_QUOTA), now)
	testing.expect(t, ok && in_.error_type == "QUOTA_EXHAUSTED")
	testing.expect(t, strings.contains(in_.data_json, fmt.tprintf(`"retry_after_ms":%d`, RESETS_123H)), in_.data_json)
	// An unparsable timestamp does not hide the reset delay, and RetryInfo
	// does not outrank it.
	in_, ok = acp_agy_turn_fault_input("end_turn", agy_error_step(AGY_T3_QUOTA), now)
	testing.expect(t, ok && in_.error_type == "QUOTA_EXHAUSTED" && strings.contains(in_.data_json, `"retry_after_ms":3600000`), in_.data_json)
	// A plain 429 without a quota reason is a rate limit with its RetryInfo.
	in_, ok = acp_agy_turn_fault_input("end_turn", agy_error_step(AGY_T3_RATE), now)
	testing.expect(t, ok && in_.error_type == "RESOURCE_EXHAUSTED" && in_.http_status == 429 && strings.contains(in_.data_json, `"retry_after_ms":42000`), in_.data_json)
	testing.expect_value(t, in_.message, "Resource has been exhausted (e.g. check quota).")
	in_, ok = acp_agy_turn_fault_input("end_turn", agy_error_step(AGY_T3_VERIFY), now)
	testing.expect(t, ok && in_.error_type == "VALIDATION_REQUIRED" && in_.http_status == 403)
	// The agent maps the SDK's QUOTA_EXHAUSTED stop to refusal: with no
	// session log the stop reason alone is a quota fault.
	in_, ok = acp_agy_turn_fault_input("refusal", {}, now)
	testing.expect(t, ok && in_.error_type == "QUOTA_EXHAUSTED" && in_.data_json == `{"status":429}`)
	// Everything else finishes normally.
	for payload in ([]string{AGY_T3_INVALID, AGY_T3_BAD_GATEWAY, AGY_PLAIN_403, "garbage \x00\x01 bytes", ""}) {
		_, failed := acp_agy_turn_fault_input("end_turn", agy_error_step(payload), now)
		testing.expectf(t, !failed, "no fault expected for %q", payload)
	}
	_, ok = acp_agy_turn_fault_input("end_turn", {found = true, step_type = AGY_PLANNER, payload = "QUOTA_EXHAUSTED quoted by the model"}, now)
	testing.expect(t, !ok, "a planner response is never an error")
	_, ok = acp_agy_turn_fault_input("end_turn", {}, now)
	testing.expect(t, !ok)
	_, ok = acp_agy_turn_fault_input("cancelled", {}, now)
	testing.expect(t, !ok)
}

// The fault inputs classify through the provider's acp_rules (REQ-AGYQ-3).
@(test)
acp_agy_fault_inputs_classify_through_rules :: proc(t: ^testing.T) {
	now := agy_test_now()
	r := ACP_Runtime{provider = "antigravity", driver = &acp_protocol_acp_driver, d = {phase = "prompt"}}
	Case :: struct { payload, stop: string, kind: contracts.Provider_Fault_Kind, scope: contracts.Provider_Fault_Scope, reason: string, retry: i64 }
	cases := []Case{
		{AGY_STATUS_QUOTA, "end_turn", .Quota_Exhausted, .Entry, "antigravity_quota_exhausted", RESETS_123H},
		{AGY_T3_RATE, "end_turn", .Rate_Limited, .Entry, "antigravity_rate_limited", 42_000},
		{AGY_T3_VERIFY, "end_turn", .Auth_Required, .Profile, "antigravity_verification_required", 0},
		{"", "refusal", .Quota_Exhausted, .Entry, "antigravity_quota_exhausted", contracts.PROVIDER_FAULT_QUOTA_COOLDOWN_MS},
	}
	for c in cases {
		step := agy_error_step(c.payload) if c.payload != "" else ACP_Agy_Step{}
		in_, ok := acp_agy_turn_fault_input(c.stop, step, now)
		if !testing.expectf(t, ok, "%s: no input", c.reason) do continue
		fault, classified := acp_classify_fault(&r, .Turn_Failed, 0, in_.error_type, in_.message, in_.data_json)
		testing.expectf(t, classified && fault.kind == c.kind && fault.scope == c.scope && fault.reason_code == c.reason &&
			fault.phase == .Runtime && fault.retry_after_ms == c.retry, "%s: got %v", c.reason, fault)
	}
}

// ---- session-log fixtures ------------------------------------------------------

@(private = "file")
Agy_Test_Home :: struct {
	home: string, // heap
}

@(private = "file")
agy_test_home :: proc(name: string) -> Agy_Test_Home {
	home := fmt.aprintf("%s/.cache/heimdall-tests/agyq-%s-%d", os.get_env("HOME", context.temp_allocator), name, time.tick_now()._nsec, allocator = runtime.heap_allocator())
	bridge_make_directory_all(home)
	return {home = home}
}

@(private = "file")
agy_test_home_delete :: proc(h: ^Agy_Test_Home) {
	os.remove_all(h.home)
	delete(h.home, runtime.heap_allocator())
}

@(private = "file")
agy_test_conversations :: proc(h: Agy_Test_Home, top := "antigravity-cli") -> string {
	dir := strings.concatenate({h.home, "/", top, "/conversations"}, context.temp_allocator)
	bridge_make_directory_all(dir)
	return dir
}

@(private = "file")
Agy_Test_Step :: struct { step_type: int, payload: string }

// Appends steps the way agy does (idx = max(idx)+1), creating the table.
@(private = "file")
agy_test_append :: proc(t: ^testing.T, path: string, steps: []Agy_Test_Step) {
	db: Task_Chain_Search_SQLite
	if !testing.expect_value(t, sqlite3_open(strings.clone_to_cstring(path, context.temp_allocator), &db), 0) do return
	defer sqlite3_close(db)
	testing.expect_value(t, sqlite3_exec(db, "CREATE TABLE IF NOT EXISTS steps (`idx` integer, `step_type` integer NOT NULL DEFAULT 0, `status` integer NOT NULL DEFAULT 0, `step_payload` blob, PRIMARY KEY (`idx`))", nil, nil, nil), 0)
	for s in steps {
		stmt: Task_Chain_Search_Stmt
		testing.expect_value(t, sqlite3_prepare_v2(db, "INSERT INTO steps (idx, step_type, status, step_payload) VALUES ((SELECT coalesce(max(idx), -1) + 1 FROM steps), ?1, 3, ?2)", -1, &stmt, nil), 0)
		sqlite3_bind_int(stmt, 1, i32(s.step_type))
		payload := strings.concatenate({"\x08\x11 \x03*", s.payload}, context.temp_allocator)
		sqlite3_bind_blob(stmt, 2, raw_data(payload), i32(len(payload)), TASK_CHAIN_SEARCH_SQLITE_TRANSIENT)
		testing.expect_value(t, sqlite3_step(stmt), TASK_CHAIN_SEARCH_SQLITE_DONE)
		sqlite3_finalize(stmt)
	}
}

@(private = "file")
agy_test_db :: proc(dir, session: string) -> string {
	return strings.concatenate({dir, "/", session, ".db"}, context.temp_allocator)
}

@(private = "file")
agy_test_check :: proc(home, session, stop: string, between: proc(t: ^testing.T, path: string), t: ^testing.T, path: string) -> (contracts.Acp_Fault_Input, bool, ACP_Turn_Log_Status, ACP_Turn_Log_Status) {
	b, begin_status := acp_agy_log_begin(home, session)
	defer acp_agy_log_baseline_delete(&b)
	if between != nil do between(t, path)
	step, check_status := acp_agy_log_check(b)
	in_, ok := acp_agy_turn_fault_input(stop, step, agy_test_now())
	return in_, ok, begin_status, check_status
}

@(private = "file")
AGY_TEST_SESSION :: "744f1eef-fade-4412-81a2-b3ec96c0f6f5"

@(test)
acp_agy_log_reads_only_this_turns_steps :: proc(t: ^testing.T) {
	h := agy_test_home("turn")
	defer agy_test_home_delete(&h)
	path := agy_test_db(agy_test_conversations(h), AGY_TEST_SESSION)

	// The session's first turn: agy has created the empty log at session/new.
	agy_test_append(t, path, {})
	b, status := acp_agy_log_begin(h.home, AGY_TEST_SESSION)
	testing.expect(t, status == .Ok && b.has_identity && b.start_idx == -1)
	agy_test_append(t, path, {{AGY_USER_INPUT, "hello"}, {AGY_ERROR, AGY_STATUS_QUOTA}})
	step, check := acp_agy_log_check(b)
	testing.expect(t, check == .Ok && step.found && step.step_type == AGY_ERROR && !step.reached_model)
	in_, ok := acp_agy_turn_fault_input("end_turn", step, agy_test_now())
	testing.expect(t, ok && in_.error_type == "QUOTA_EXHAUSTED")
	acp_agy_log_baseline_delete(&b)

	// The next turn answers normally: the earlier turn's error is not re-read.
	b, status = acp_agy_log_begin(h.home, AGY_TEST_SESSION)
	testing.expect(t, status == .Ok && b.start_idx == 1)
	agy_test_append(t, path, {{AGY_USER_INPUT, "again"}, {AGY_PLANNER, "Done."}})
	step, check = acp_agy_log_check(b)
	testing.expect(t, check == .Ok && step.found && step.step_type == AGY_PLANNER && step.reached_model)
	_, ok = acp_agy_turn_fault_input("end_turn", step, agy_test_now())
	testing.expect(t, !ok, "an earlier turn's error is ignored")
	acp_agy_log_baseline_delete(&b)

	// A turn that adds no step at all (nothing after the baseline).
	b, status = acp_agy_log_begin(h.home, AGY_TEST_SESSION)
	testing.expect(t, status == .Ok && b.start_idx == 3)
	step, check = acp_agy_log_check(b)
	testing.expect(t, check == .Ok && !step.found)
	acp_agy_log_baseline_delete(&b)
}

@(test)
acp_agy_log_created_during_the_turn_and_t3code_layout :: proc(t: ^testing.T) {
	h := agy_test_home("layout")
	defer agy_test_home_delete(&h)
	// Only the GEMINI_HOME (t3code) layout exists, and the db does not yet.
	path := agy_test_db(agy_test_conversations(h, "antigravity-acp"), AGY_TEST_SESSION)
	b, status := acp_agy_log_begin(h.home, AGY_TEST_SESSION)
	defer acp_agy_log_baseline_delete(&b)
	testing.expect(t, status == .Ok && !b.has_identity && b.start_idx == -1 && b.top == "antigravity-acp")
	agy_test_append(t, path, {{AGY_USER_INPUT, "hi"}, {AGY_ERROR, AGY_T3_RATE}})
	step, check := acp_agy_log_check(b)
	testing.expect(t, check == .Ok && step.found)
	in_, ok := acp_agy_turn_fault_input("end_turn", step, agy_test_now())
	testing.expect(t, ok && in_.error_type == "RESOURCE_EXHAUSTED")
}

@(test)
acp_agy_log_missing_or_invalid_falls_back_to_stop_reason :: proc(t: ^testing.T) {
	h := agy_test_home("missing")
	defer agy_test_home_delete(&h)
	// No conversations directory at all.
	b, status := acp_agy_log_begin(h.home, AGY_TEST_SESSION)
	testing.expect(t, status == .Absent && b.root == "")
	step, check := acp_agy_log_check(b)
	testing.expect(t, check == .Absent && !step.found)
	in_, ok := acp_agy_turn_fault_input("refusal", step, agy_test_now())
	testing.expect(t, ok && in_.error_type == "QUOTA_EXHAUSTED", "typed-only still reads refusal")
	_, ok = acp_agy_turn_fault_input("end_turn", step, agy_test_now())
	testing.expect(t, !ok)
	// Session ids outside ^[\w-]+$ are never turned into a path.
	agy_test_conversations(h)
	for id in ([]string{"", "../escape", "a/b", "a.db", "x y", strings.repeat("a", 200, context.temp_allocator)}) {
		b, status = acp_agy_log_begin(h.home, id)
		testing.expectf(t, status == .Absent && b.root == "", "%q accepted", id)
	}
	// A home that does not exist, and no home.
	_, status = acp_agy_log_begin(strings.concatenate({h.home, "/nope"}, context.temp_allocator), AGY_TEST_SESSION)
	testing.expect_value(t, status, ACP_Turn_Log_Status.Absent)
	_, status = acp_agy_log_begin("", AGY_TEST_SESSION)
	testing.expect_value(t, status, ACP_Turn_Log_Status.Absent)
	// A corrupt db is unreadable: typed-only, and the turn is not failed.
	path := agy_test_db(agy_test_conversations(h), AGY_TEST_SESSION)
	testing.expect(t, os.write_entire_file(path, "this is not a sqlite database at all, just bytes........") == nil)
	b, status = acp_agy_log_begin(h.home, AGY_TEST_SESSION)
	testing.expect(t, status == .Unreadable && b.root == "")
}

@(test)
acp_agy_log_rejects_links_and_replaced_files :: proc(t: ^testing.T) {
	when ODIN_OS == .Windows do return
	h := agy_test_home("links")
	defer agy_test_home_delete(&h)
	dir := agy_test_conversations(h)
	// Another session's db with an error, linked in under this session's name.
	other := agy_test_db(dir, "other-session")
	agy_test_append(t, other, {{AGY_USER_INPUT, "x"}, {AGY_ERROR, AGY_STATUS_QUOTA}})
	link := agy_test_db(dir, AGY_TEST_SESSION)
	testing.expect(t, os.symlink(other, link) == nil)
	in_, ok, begin_status, check_status := agy_test_check(h.home, AGY_TEST_SESSION, "end_turn", nil, t, link)
	testing.expect(t, begin_status == .Rejected && check_status == .Absent && !ok, "a symlinked db is never read")
	_ = in_
	os.remove(link)

	// A symlinked conversations directory is rejected too.
	elsewhere := agy_test_home("links-elsewhere")
	defer agy_test_home_delete(&elsewhere)
	agy_test_append(t, agy_test_db(agy_test_conversations(elsewhere), AGY_TEST_SESSION), {{AGY_ERROR, AGY_STATUS_QUOTA}})
	alt := strings.concatenate({h.home, "/antigravity-acp"}, context.temp_allocator)
	testing.expect(t, os.symlink(strings.concatenate({elsewhere.home, "/antigravity-cli"}, context.temp_allocator), alt) == nil)
	os.remove_all(strings.concatenate({h.home, "/antigravity-cli"}, context.temp_allocator))
	_, status := acp_agy_log_begin(h.home, AGY_TEST_SESSION)
	testing.expect_value(t, status, ACP_Turn_Log_Status.Rejected)
	os.remove(alt)

	// The db replaced during the turn (another file under the same name).
	path := agy_test_db(agy_test_conversations(h), AGY_TEST_SESSION)
	agy_test_append(t, path, {{AGY_USER_INPUT, "x"}})
	replace :: proc(t: ^testing.T, path: string) {
		os.remove(path)
		agy_test_append(t, path, {{AGY_USER_INPUT, "x"}, {AGY_ERROR, AGY_STATUS_QUOTA}})
	}
	_, ok, begin_status, check_status = agy_test_check(h.home, AGY_TEST_SESSION, "end_turn", replace, t, path)
	testing.expect(t, begin_status == .Ok && check_status == .Rejected && !ok, "a replaced db is never read")
}

// REQ-AGYQ-6 (T1): each instance reads its own profile's home. Two profiles
// with different homes never see each other's sessions or errors.
@(test)
acp_agy_two_profiles_read_only_their_own_home :: proc(t: ^testing.T) {
	a := agy_test_home("profile-a")
	defer agy_test_home_delete(&a)
	b := agy_test_home("profile-b")
	defer agy_test_home_delete(&b)
	// The launch environment decides: GEMINI_HOME, else $HOME/.gemini.
	testing.expect_value(t, acp_agy_home(nil, []string{"HOME=/home/u", fmt.tprintf("GEMINI_HOME=%s", a.home)}), a.home)
	testing.expect_value(t, acp_agy_home(nil, []string{"HOME=/home/u"}), "/home/u/.gemini")
	testing.expect_value(t, acp_agy_home(nil, []string{"HOME=/home/u", "GEMINI_CONFIG_DIR=/ignored"}), "/home/u/.gemini")

	session_a :: "aaaaaaaa-0000-4000-8000-000000000001"
	session_b :: "bbbbbbbb-0000-4000-8000-000000000002"
	path_a := agy_test_db(agy_test_conversations(a), session_a)
	path_b := agy_test_db(agy_test_conversations(b), session_b)
	agy_test_append(t, path_a, {})
	agy_test_append(t, path_b, {})
	base_a, sa := acp_agy_log_begin(a.home, session_a)
	defer acp_agy_log_baseline_delete(&base_a)
	base_b, sb := acp_agy_log_begin(b.home, session_b)
	defer acp_agy_log_baseline_delete(&base_b)
	testing.expect(t, sa == .Ok && sb == .Ok)
	agy_test_append(t, path_a, {{AGY_USER_INPUT, "x"}, {AGY_ERROR, AGY_STATUS_QUOTA}})
	agy_test_append(t, path_b, {{AGY_USER_INPUT, "x"}, {AGY_PLANNER, "fine"}})
	step_a, _ := acp_agy_log_check(base_a)
	step_b, _ := acp_agy_log_check(base_b)
	_, fault_a := acp_agy_turn_fault_input("end_turn", step_a, agy_test_now())
	_, fault_b := acp_agy_turn_fault_input("end_turn", step_b, agy_test_now())
	testing.expect(t, fault_a && !fault_b, "A's quota error faults only A")
	// B's session id under A's home: not there, so nothing of B's is read.
	cross, cross_status := acp_agy_log_begin(a.home, session_b)
	defer acp_agy_log_baseline_delete(&cross)
	testing.expect(t, cross_status == .Ok && !cross.has_identity, "no db of B's under A's home")
	step, _ := acp_agy_log_check(cross)
	testing.expect(t, !step.found)
}

// ---- the runtime path (REQ-AGYQ-1) -----------------------------------------------

@(private = "file")
agy_runtime_turn :: proc(t: ^testing.T, instance, home, session, stop: string, steps: []Agy_Test_Step, path: string) -> (f: ^T4_Runtime_Test) {
	f = new(T4_Runtime_Test, runtime.heap_allocator())
	t4_runtime_open(f, instance, "/unused", "antigravity")
	acp_runtime_replace(&f.r.session, session); acp_runtime_replace(&f.r.d.phase, "ready")
	f.r.d.ready = true
	// The home this instance's launch env resolves to (acp_turn_outcome_runtime_home).
	f.r.turn_outcome.home_resolved = true; acp_runtime_replace(&f.r.turn_outcome.home, home)
	acp_driver_acp_prompt(f.r, {id = "input-agy", text = "hello"})
	if !acp_test_wait(t, &f.f, .Writes, 1) do return
	// agy answers the prompt: its log gains the turn's steps, then end_turn.
	agy_test_append(t, path, steps)
	f.r.client.io.feed(f.r.client, fmt.tprintf("{{\"jsonrpc\":\"2.0\",\"id\":\"ham:t4_epoch:1\",\"result\":{{\"stopReason\":\"%s\"}}}}\n", stop), 1)
	acp_test_wait(t, &f.f, .Acks, 1)
	return
}

@(private = "file")
agy_runtime_cleanup :: proc(f: ^T4_Runtime_Test, instance: string) {
	fault_test_cleanup(f, instance)
	free(f, runtime.heap_allocator())
}

@(test)
acp_agy_end_turn_with_quota_step_fails_runtime_with_fault :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex); defer sync.mutex_unlock(&bridge_test_config_mutex)
	previous := bridge_local_token_records
	bridge_local_token_records = make([dynamic]Bridge_Local_Agent_Token_Record, allocator = runtime.heap_allocator())
	defer { delete(bridge_local_token_records); bridge_local_token_records = previous }
	h := agy_test_home("runtime")
	defer agy_test_home_delete(&h)
	path := agy_test_db(agy_test_conversations(h), AGY_TEST_SESSION)
	agy_test_append(t, path, {{AGY_USER_INPUT, "earlier"}, {AGY_PLANNER, "earlier answer"}})
	{
		instance :: "inst_agyq_quota"
		f := agy_runtime_turn(t, instance, h.home, AGY_TEST_SESSION, "end_turn", {{AGY_USER_INPUT, "hello"}, {AGY_ERROR, AGY_STATUS_QUOTA}}, path)
		defer agy_runtime_cleanup(f, instance)
		testing.expect_value(t, f.r.d.error, "acp_quota_exhausted")
		testing.expect(t, f.r.d.fault.kind == "quota_exhausted" && f.r.d.fault.scope == "entry" && f.r.d.fault.reason == "antigravity_quota_exhausted")
		testing.expect_value(t, f.r.d.fault.retry_after_ms, RESETS_123H)
		testing.expect(t, f.r.turn_outcome.input_id == "", "the baseline is spent")
		snap, _ := bridge_runtime_instance_snapshot(instance)
		testing.expect(t, snap.runtime_status == "stopped" && snap.acp_error_code == "acp_quota_exhausted")
		status := fault_test_status(instance)
		werr, found := contracts.wire_error_parse(status, context.temp_allocator)
		testing.expect(t, found && werr.fault_kind == .Quota_Exhausted && werr.fault_scope == .Entry && werr.retry_after_ms == RESETS_123H)
		testing.expect_value(t, werr.cause, "antigravity_quota_exhausted")
		testing.expect(t, !strings.contains(status, "Individual quota"), "provider text never leaves the bridge")
	}
	{
		// A normal answer finishes the turn as before.
		instance :: "inst_agyq_ok"
		f := agy_runtime_turn(t, instance, h.home, AGY_TEST_SESSION, "end_turn", {{AGY_USER_INPUT, "hello"}, {AGY_PLANNER, "hi"}}, path)
		defer agy_runtime_cleanup(f, instance)
		testing.expect_value(t, f.r.d.error, "")
		testing.expect_value(t, f.r.d.phase, "ready")
	}
	{
		// refusal with no readable log: the stop reason alone is a quota fault.
		instance :: "inst_agyq_refusal"
		f := agy_runtime_turn(t, instance, strings.concatenate({h.home, "/absent"}, context.temp_allocator), AGY_TEST_SESSION, "refusal", {}, path)
		defer agy_runtime_cleanup(f, instance)
		testing.expect_value(t, f.r.d.error, "acp_quota_exhausted")
		testing.expect_value(t, f.r.d.fault.retry_after_ms, contracts.PROVIDER_FAULT_QUOTA_COOLDOWN_MS)
	}
}

// Other providers are never second-guessed: a claude end_turn stays a finish
// even when a stray Antigravity log exists under the same session id.
@(test)
acp_turn_outcome_is_per_provider :: proc(t: ^testing.T) {
	r := ACP_Runtime{provider = "claude", driver = &acp_protocol_acp_driver, d = {phase = "prompt", current_input = "in"}}
	testing.expect_value(t, acp_turn_outcome_kind(&r), contracts.Provider_Turn_Outcome.None)
	acp_turn_outcome_begin(&r, "in")
	testing.expect_value(t, r.turn_outcome.input_id, "")
	_, failed := acp_turn_outcome_classify(&r, "refusal")
	testing.expect(t, !failed)
	// Compaction and replay turns are skipped for Antigravity too.
	agy := ACP_Runtime{provider = "antigravity", driver = &acp_protocol_acp_driver, d = {phase = "prompt"}}
	testing.expect_value(t, acp_turn_outcome_kind(&agy), contracts.Provider_Turn_Outcome.Antigravity_Session_Log)
	agy.turn_outcome.home_resolved = true
	acp_turn_outcome_begin(&agy, "compact_7")
	testing.expect_value(t, agy.turn_outcome.input_id, "")
	agy.d.replay_only = true
	acp_turn_outcome_begin(&agy, "input")
	testing.expect_value(t, agy.turn_outcome.input_id, "")
	// A recovered turn (no baseline in this process) is not checked.
	agy.d.replay_only = false
	agy.d.current_input = "input"
	_, failed = acp_turn_outcome_classify(&agy, "refusal")
	testing.expect(t, !failed)
	acp_turn_outcome_destroy(&agy.turn_outcome)
}
