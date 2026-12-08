package main

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"
import contracts "odin_test:contracts"

// REQ-AGYQ-7: Copilot's post-turn session-events check. Hermetic: each test
// builds its own temp COPILOT_HOME with a synthetic events.jsonl and never
// touches ~/.copilot.

// Lines as copilot 1.0.91 wrote them (dawnstar 2026-12-08, loopback model
// endpoint answering 429 / 402), ids shortened.
@(private = "file")
COPILOT_REAL_RATE_LINE :: `{"type":"session.error","data":{"errorType":"rate_limit","message":"Failed to get response from the AI model; retried 5 times (total retry wait time: 5.59 seconds) Last error: 429 fake rate_limited message","statusCode":429},"id":"4d3c3841","timestamp":"2026-12-08T06:21:21.879Z","parentId":"02ec24e6"}`
@(private = "file")
COPILOT_REAL_QUERY_LINE :: `{"type":"session.error","data":{"errorType":"query","message":"402 fake quota_exceeded message","statusCode":402},"id":"24aee84d","timestamp":"2026-12-08T06:19:11.596Z","parentId":"500d080e"}`
// A CAPI quota error: ErrorData with the errorCode and the runtime's message.
@(private = "file")
COPILOT_QUOTA_LINE :: `{"type":"session.error","data":{"errorType":"quota","errorCode":"quota_exceeded","message":"You've run out of your included AI credits for the month. Manage budget: https://github.com/settings/copilot/features","statusCode":402},"id":"q1","timestamp":"2026-12-08T06:30:00.000Z","parentId":"p1"}`
@(private = "file")
COPILOT_WEEKLY_LINE :: `{"type":"session.error","data":{"errorType":"rate_limit","errorCode":"user_weekly_rate_limited","message":"You've reached your weekly rate limit.","statusCode":429},"id":"w1","timestamp":"2026-12-08T06:30:00.000Z","parentId":"p1"}`
@(private = "file")
COPILOT_TURN_LINES :: `{"type":"user.message","data":{"content":"hi"},"id":"u1","timestamp":"2026-12-08T06:21:10.000Z","parentId":null}
{"type":"assistant.turn_start","data":{"turnId":"0"},"id":"t1","timestamp":"2026-12-08T06:21:10.100Z","parentId":"u1"}
{"type":"assistant.turn_end","data":{"turnId":"0"},"id":"t2","timestamp":"2026-12-08T06:21:21.800Z","parentId":"t1"}
`
@(private = "file")
COPILOT_ANSWER_LINE :: `{"type":"assistant.message","data":{"messageId":"m1","content":"Hello!"},"id":"a1","timestamp":"2026-12-08T06:22:00.000Z","parentId":"t2"}`

@(private = "file")
COPILOT_TEST_SESSION :: "dbaf5a3f-f76e-4de5-8be7-cf95ba0ce147"

@(private = "file")
copilot_lines :: proc(lines: ..string) -> string {
	b := strings.builder_make(context.temp_allocator)
	for l in lines {
		strings.write_string(&b, l)
		if !strings.has_suffix(l, "\n") do strings.write_byte(&b, '\n')
	}
	return strings.to_string(b)
}

@(test)
acp_copilot_turn_error_reads_the_final_quota_or_rate_error :: proc(t: ^testing.T) {
	Case :: struct { events: string, ok: bool, error_type: string, status: int }
	cases := []Case{
		{copilot_lines(COPILOT_TURN_LINES, COPILOT_REAL_RATE_LINE), true, "rate_limit", 429},
		{copilot_lines(COPILOT_TURN_LINES, COPILOT_QUOTA_LINE), true, "quota_exceeded", 402},
		{copilot_lines(COPILOT_TURN_LINES, COPILOT_WEEKLY_LINE), true, "user_weekly_rate_limited", 429},
		// Another error category (a BYOK 402 is a "query" error) is left alone.
		{copilot_lines(COPILOT_TURN_LINES, COPILOT_REAL_QUERY_LINE), false, "", 0},
		// Copilot retried (auto-mode switch) and then answered: no failure.
		{copilot_lines(COPILOT_TURN_LINES, COPILOT_REAL_RATE_LINE, COPILOT_ANSWER_LINE), false, "", 0},
		// An answer, then a quota error: the error is the turn's last word.
		{copilot_lines(COPILOT_TURN_LINES, COPILOT_ANSWER_LINE, COPILOT_QUOTA_LINE), true, "quota_exceeded", 402},
		// A partial last line (still being written) and garbage are skipped.
		{strings.concatenate({copilot_lines(COPILOT_TURN_LINES, COPILOT_QUOTA_LINE), `{"type":"session.err`}, context.temp_allocator), true, "quota_exceeded", 402},
		{"not json\n\x00\x01\n", false, "", 0},
		{copilot_lines(COPILOT_TURN_LINES, COPILOT_ANSWER_LINE), false, "", 0},
		{"", false, "", 0},
	}
	for c, i in cases {
		in_, ok := acp_copilot_turn_fault_input(acp_copilot_turn_error(c.events))
		testing.expectf(t, ok == c.ok && in_.error_type == c.error_type && in_.http_status == c.status, "case %d: got %v %v", i, ok, in_)
	}
	// The message travels for classification only.
	in_, _ := acp_copilot_turn_fault_input(acp_copilot_turn_error(COPILOT_QUOTA_LINE))
	testing.expect(t, strings.has_prefix(in_.message, "You've run out of your included AI credits") && in_.data_json == `{"status":402}`, in_.data_json)
}

// The fault inputs classify through the Copilot acp_rules.
@(test)
acp_copilot_fault_inputs_classify_through_rules :: proc(t: ^testing.T) {
	r := ACP_Runtime{provider = "copilot", driver = &acp_protocol_acp_driver, d = {phase = "prompt"}}
	Case :: struct { line: string, kind: contracts.Provider_Fault_Kind, scope: contracts.Provider_Fault_Scope, reason: string, retry: i64 }
	cases := []Case{
		{COPILOT_QUOTA_LINE, .Quota_Exhausted, .Profile, "copilot_quota_exhausted", contracts.PROVIDER_FAULT_QUOTA_COOLDOWN_MS},
		{COPILOT_WEEKLY_LINE, .Rate_Limited, .Profile, "copilot_rate_limited", contracts.PROVIDER_FAULT_QUOTA_COOLDOWN_MS},
		{COPILOT_REAL_RATE_LINE, .Rate_Limited, .Entry, "copilot_rate_limited", contracts.PROVIDER_FAULT_RATE_COOLDOWN_MS},
	}
	for c in cases {
		in_, ok := acp_copilot_turn_fault_input(acp_copilot_turn_error(c.line))
		if !testing.expectf(t, ok, "%s: no input", c.reason) do continue
		fault, classified := acp_classify_fault(&r, .Turn_Failed, 0, in_.error_type, in_.message, in_.data_json)
		testing.expectf(t, classified && fault.kind == c.kind && fault.scope == c.scope && fault.reason_code == c.reason &&
			fault.phase == .Runtime && fault.retry_after_ms == c.retry, "%s: got %v", c.reason, fault)
	}
}

// ---- events-file fixtures ------------------------------------------------------

@(private = "file")
copilot_test_home :: proc(name: string) -> string {
	home := fmt.aprintf("%s/.cache/heimdall-tests/copilotq-%s-%d", os.get_env("HOME", context.temp_allocator), name, time.tick_now()._nsec, allocator = runtime.heap_allocator())
	bridge_make_directory_all(home)
	return home
}

@(private = "file")
copilot_test_home_delete :: proc(home: string) {
	os.remove_all(home)
	delete(home, runtime.heap_allocator())
}

// <home>/session-state/<session>/ (created) and its events.jsonl path.
@(private = "file")
copilot_test_events :: proc(home, session: string) -> string {
	dir := strings.concatenate({home, "/session-state/", session}, context.temp_allocator)
	bridge_make_directory_all(dir)
	return strings.concatenate({dir, "/events.jsonl"}, context.temp_allocator)
}

// Appends the way Copilot does (one JSON event per line).
@(private = "file")
copilot_test_append :: proc(t: ^testing.T, path, text: string) {
	f, err := os.open(path, {.Write, .Create, .Append}, {.Read_User, .Write_User})
	if !testing.expect(t, err == nil) do return
	defer os.close(f)
	_, werr := os.write_string(f, text)
	testing.expect(t, werr == nil)
}

@(private = "file")
copilot_test_turn :: proc(home, session: string, between: proc(t: ^testing.T, path: string), t: ^testing.T, path: string) -> (in_: contracts.Acp_Fault_Input, ok: bool, begin_status, check_status: ACP_Turn_Log_Status) {
	b: ACP_Copilot_Log_Baseline
	b, begin_status = acp_copilot_log_begin(home, session)
	defer acp_copilot_log_baseline_delete(&b)
	if between != nil do between(t, path)
	e: ACP_Copilot_Turn_Error
	e, check_status = acp_copilot_log_check(b)
	in_, ok = acp_copilot_turn_fault_input(e)
	return
}

@(test)
acp_copilot_log_reads_only_this_turns_events :: proc(t: ^testing.T) {
	home := copilot_test_home("turn")
	defer copilot_test_home_delete(home)
	path := copilot_test_events(home, COPILOT_TEST_SESSION)
	// An earlier turn failed on quota and the file already holds that error.
	copilot_test_append(t, path, copilot_lines(COPILOT_TURN_LINES, COPILOT_QUOTA_LINE))
	b, status := acp_copilot_log_begin(home, COPILOT_TEST_SESSION)
	testing.expect(t, status == .Ok && b.has_identity && b.start_offset > 0)
	// This turn answers: the earlier error is never re-read.
	copilot_test_append(t, path, copilot_lines(COPILOT_TURN_LINES, COPILOT_ANSWER_LINE))
	e, check := acp_copilot_log_check(b)
	testing.expect(t, check == .Ok && !e.found)
	acp_copilot_log_baseline_delete(&b)

	// The next turn hits the rate limit.
	b, status = acp_copilot_log_begin(home, COPILOT_TEST_SESSION)
	testing.expect(t, status == .Ok)
	copilot_test_append(t, path, copilot_lines(COPILOT_TURN_LINES, COPILOT_REAL_RATE_LINE))
	e, check = acp_copilot_log_check(b)
	in_, ok := acp_copilot_turn_fault_input(e)
	testing.expect(t, check == .Ok && ok && in_.error_type == "rate_limit" && in_.http_status == 429)
	acp_copilot_log_baseline_delete(&b)

	// A turn that adds nothing.
	b, status = acp_copilot_log_begin(home, COPILOT_TEST_SESSION)
	e, check = acp_copilot_log_check(b)
	testing.expect(t, status == .Ok && check == .Ok && !e.found)
	acp_copilot_log_baseline_delete(&b)
}

@(test)
acp_copilot_log_created_during_the_turn_or_missing :: proc(t: ^testing.T) {
	home := copilot_test_home("missing")
	defer copilot_test_home_delete(home)
	// The session directory exists, events.jsonl not yet: the turn creates it.
	path := copilot_test_events(home, COPILOT_TEST_SESSION)
	create :: proc(t: ^testing.T, path: string) { copilot_test_append(t, path, copilot_lines(COPILOT_TURN_LINES, COPILOT_QUOTA_LINE)) }
	in_, ok, begin_status, check_status := copilot_test_turn(home, COPILOT_TEST_SESSION, create, t, path)
	testing.expect(t, begin_status == .Ok && check_status == .Ok && ok && in_.error_type == "quota_exceeded")
	// No session directory, no home, or an id that is not ^[\w-]+$: the stop
	// reason alone decides.
	other := "aaaaaaaa-0000-4000-8000-000000000001"
	_, ok, begin_status, check_status = copilot_test_turn(home, other, nil, t, "")
	testing.expect(t, begin_status == .Absent && check_status == .Absent && !ok)
	for id in ([]string{"", "../escape", "a/b", "x y", strings.repeat("a", 200, context.temp_allocator)}) {
		b, status := acp_copilot_log_begin(home, id)
		testing.expectf(t, status == .Absent && b.root == "", "%q accepted", id)
	}
	_, status := acp_copilot_log_begin("", COPILOT_TEST_SESSION)
	testing.expect_value(t, status, ACP_Turn_Log_Status.Absent)
	_, status = acp_copilot_log_begin(strings.concatenate({home, "/nope"}, context.temp_allocator), COPILOT_TEST_SESSION)
	testing.expect_value(t, status, ACP_Turn_Log_Status.Absent)
	// A file rewritten shorter than the baseline is unreadable: typed-only.
	shrink :: proc(t: ^testing.T, path: string) {
		f, err := os.open(path, {.Write, .Trunc})
		if testing.expect(t, err == nil) do os.close(f)
	}
	_, ok, begin_status, check_status = copilot_test_turn(home, COPILOT_TEST_SESSION, shrink, t, path)
	testing.expect(t, begin_status == .Ok && check_status == .Unreadable && !ok)
}

@(test)
acp_copilot_log_rejects_links_and_replaced_files :: proc(t: ^testing.T) {
	when ODIN_OS == .Windows do return
	home := copilot_test_home("links")
	defer copilot_test_home_delete(home)
	// Another session's events with a quota error, linked in under this name.
	other := copilot_test_events(home, "other-session")
	copilot_test_append(t, other, copilot_lines(COPILOT_TURN_LINES, COPILOT_QUOTA_LINE))
	dir := strings.concatenate({home, "/session-state/", COPILOT_TEST_SESSION}, context.temp_allocator)
	bridge_make_directory_all(dir)
	link := strings.concatenate({dir, "/events.jsonl"}, context.temp_allocator)
	testing.expect(t, os.symlink(other, link) == nil)
	_, ok, begin_status, check_status := copilot_test_turn(home, COPILOT_TEST_SESSION, nil, t, link)
	_ = check_status
	testing.expect(t, begin_status == .Rejected && !ok, "a symlinked events file is never read")
	os.remove(link)
	// A symlinked session directory is rejected too.
	os.remove_all(dir)
	testing.expect(t, os.symlink(strings.concatenate({home, "/session-state/other-session"}, context.temp_allocator), dir) == nil)
	_, ok, begin_status, _ = copilot_test_turn(home, COPILOT_TEST_SESSION, nil, t, link)
	testing.expect(t, begin_status == .Rejected && !ok)
	os.remove(dir)
	// The file replaced during the turn (another file under the same name).
	path := copilot_test_events(home, COPILOT_TEST_SESSION)
	copilot_test_append(t, path, COPILOT_TURN_LINES)
	replace :: proc(t: ^testing.T, path: string) {
		os.remove(path)
		copilot_test_append(t, path, copilot_lines(COPILOT_TURN_LINES, COPILOT_QUOTA_LINE))
	}
	_, ok, begin_status, check_status = copilot_test_turn(home, COPILOT_TEST_SESSION, replace, t, path)
	testing.expect(t, begin_status == .Ok && check_status == .Rejected && !ok, "a replaced file is never read")
}

// Each instance reads its own profile's home: the launch environment decides.
@(test)
acp_copilot_home_follows_the_launch_environment :: proc(t: ^testing.T) {
	testing.expect_value(t, acp_copilot_home(nil, []string{"HOME=/home/u", "COPILOT_HOME=/profiles/b"}), "/profiles/b")
	testing.expect_value(t, acp_copilot_home(nil, []string{"HOME=/home/u"}), "/home/u/.copilot")
	pp := Provider_Profile{provider = "copilot", config = {config_dir = "/profiles/a"}}
	testing.expect_value(t, acp_copilot_home(&pp, []string{"HOME=/home/u", "COPILOT_HOME=/profiles/b"}), "/profiles/a")
}

// ---- the runtime path ---------------------------------------------------------------

@(private = "file")
copilot_runtime_turn :: proc(t: ^testing.T, instance, home, session, appended, path: string) -> (f: ^T4_Runtime_Test) {
	f = new(T4_Runtime_Test, runtime.heap_allocator())
	t4_runtime_open(f, instance, "/unused", "copilot")
	acp_runtime_replace(&f.r.session, session); acp_runtime_replace(&f.r.d.phase, "ready")
	f.r.d.ready = true
	f.r.turn_outcome.home_resolved = true; acp_runtime_replace(&f.r.turn_outcome.home, home)
	acp_driver_acp_prompt(f.r, {id = "input-copilot", text = "hello"})
	if !acp_test_wait(t, &f.f, .Writes, 1) do return
	// Copilot records the turn, then answers the prompt with end_turn.
	copilot_test_append(t, path, appended)
	f.r.client.io.feed(f.r.client, "{\"jsonrpc\":\"2.0\",\"id\":\"ham:t4_epoch:1\",\"result\":{\"stopReason\":\"end_turn\"}}\n", 1)
	acp_test_wait(t, &f.f, .Acks, 1)
	return
}

@(private = "file")
copilot_runtime_cleanup :: proc(f: ^T4_Runtime_Test, instance: string) {
	fault_test_cleanup(f, instance)
	free(f, runtime.heap_allocator())
}

@(test)
acp_copilot_end_turn_with_quota_error_fails_runtime_with_fault :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex); defer sync.mutex_unlock(&bridge_test_config_mutex)
	previous := bridge_local_token_records
	bridge_local_token_records = make([dynamic]Bridge_Local_Agent_Token_Record, allocator = runtime.heap_allocator())
	defer { delete(bridge_local_token_records); bridge_local_token_records = previous }
	home := copilot_test_home("runtime")
	defer copilot_test_home_delete(home)
	path := copilot_test_events(home, COPILOT_TEST_SESSION)
	copilot_test_append(t, path, copilot_lines(COPILOT_TURN_LINES, COPILOT_ANSWER_LINE))
	{
		instance :: "inst_copilotq_quota"
		f := copilot_runtime_turn(t, instance, home, COPILOT_TEST_SESSION, copilot_lines(COPILOT_TURN_LINES, COPILOT_QUOTA_LINE), path)
		defer copilot_runtime_cleanup(f, instance)
		testing.expect_value(t, f.r.d.error, "acp_quota_exhausted")
		testing.expect(t, f.r.d.fault.kind == "quota_exhausted" && f.r.d.fault.scope == "profile" && f.r.d.fault.reason == "copilot_quota_exhausted")
		testing.expect_value(t, f.r.d.fault.retry_after_ms, contracts.PROVIDER_FAULT_QUOTA_COOLDOWN_MS)
		testing.expect(t, f.r.turn_outcome.input_id == "", "the baseline is spent")
		snap, _ := bridge_runtime_instance_snapshot(instance)
		testing.expect(t, snap.runtime_status == "stopped" && snap.acp_error_code == "acp_quota_exhausted")
		status := fault_test_status(instance)
		werr, found := contracts.wire_error_parse(status, context.temp_allocator)
		testing.expect(t, found && werr.fault_kind == .Quota_Exhausted && werr.fault_scope == .Profile)
		testing.expect_value(t, werr.cause, "copilot_quota_exhausted")
		testing.expect(t, !strings.contains(status, "AI credits"), "provider text never leaves the bridge")
	}
	{
		instance :: "inst_copilotq_rate"
		f := copilot_runtime_turn(t, instance, home, COPILOT_TEST_SESSION, copilot_lines(COPILOT_TURN_LINES, COPILOT_REAL_RATE_LINE), path)
		defer copilot_runtime_cleanup(f, instance)
		testing.expect_value(t, f.r.d.error, "acp_rate_limited")
		testing.expect(t, f.r.d.fault.scope == "entry" && f.r.d.fault.reason == "copilot_rate_limited")
	}
	{
		// A normal answer finishes the turn as before, even though the file
		// holds the earlier turns' errors.
		instance :: "inst_copilotq_ok"
		f := copilot_runtime_turn(t, instance, home, COPILOT_TEST_SESSION, copilot_lines(COPILOT_TURN_LINES, COPILOT_ANSWER_LINE), path)
		defer copilot_runtime_cleanup(f, instance)
		testing.expect_value(t, f.r.d.error, "")
		testing.expect_value(t, f.r.d.phase, "ready")
	}
	{
		// No readable events: end_turn stays a finish.
		instance :: "inst_copilotq_absent"
		f := copilot_runtime_turn(t, instance, strings.concatenate({home, "/absent"}, context.temp_allocator), COPILOT_TEST_SESSION, copilot_lines(COPILOT_QUOTA_LINE), path)
		defer copilot_runtime_cleanup(f, instance)
		testing.expect_value(t, f.r.d.error, "")
	}
}

@(test)
acp_copilot_turn_outcome_kind :: proc(t: ^testing.T) {
	r := ACP_Runtime{provider = "copilot", driver = &acp_protocol_acp_driver, d = {phase = "prompt"}}
	testing.expect_value(t, acp_turn_outcome_kind(&r), contracts.Provider_Turn_Outcome.Copilot_Session_Events)
	// Compaction turns are never armed.
	r.turn_outcome.home_resolved = true
	acp_turn_outcome_begin(&r, "compact_7")
	testing.expect_value(t, r.turn_outcome.input_id, "")
	acp_turn_outcome_destroy(&r.turn_outcome)
}
