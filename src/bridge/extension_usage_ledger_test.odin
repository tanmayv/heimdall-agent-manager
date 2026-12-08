package main

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import contracts "odin_test:contracts"

// Consumption from the bridge's transcript cursor through extension ingest
// (extension_usage_ledger.odin): counted once, kept across /clear, rollover
// and a bridge restart, moved to the final only at a hub stop/restart, plus
// subagents, Codex resume and the hook fallback.

ULT_CLAUDE :: #load("testdata/usage/claude_blocks.jsonl", string)
ULT_CODEX_HISTORY :: #load("testdata/usage/codex_resume_history.jsonl", string)
ULT_CODEX_AFTER :: #load("testdata/usage/codex_resume_after.jsonl", string)

@(private = "file")
ult_event :: proc(provider, event, session, path: string, extras: ..string) -> string {
	extra := strings.concatenate(extras, context.temp_allocator)
	return strings.concatenate({`{"schema":"ham.ext.v1","provider":"`, provider, `","ext_version":"0.1.0","event":"`, event,
		`","ts":"2026-12-08T06:00:00Z","session_id":"`, session, `","transcript_path":"`, path, `"`, extra, `}`}, context.temp_allocator)
}

@(private = "file")
ult_ingest :: proc(t: ^testing.T, id, raw: string, now: i64) {
	res := bridge_ext_ingest(Bridge_Local_Agent_Token_Record{agent_instance_id = id, instance_token = "tok_test", role = .Agent}, raw, now)
	defer bridge_ext_ingest_result_destroy(&res)
	testing.expect_value(t, res.accepted, 1)
}

@(private = "file")
ult_write :: proc(path, data: string) {
	_ = os.write_entire_file(path, transmute([]u8)data)
}

@(private = "file")
ult_append :: proc(path, data: string) {
	f, err := os.open(path, {.Write, .Append, .Create})
	if err != nil do return
	defer os.close(f)
	_, _ = os.write(f, transmute([]u8)data)
}

Ult_View :: struct {
	totals:         contracts.Usage_Channels,
	requests:       i64,
	epoch:          string,
	context_tokens: i64,
	context_source: string,
	observed_model: string,
	transcript_ok:  bool,
	cursors:        int,
}

@(private = "file")
ult_view :: proc(id: string) -> (v: Ult_View) {
	sync.mutex_lock(&bridge_ext_mutex)
	defer sync.mutex_unlock(&bridge_ext_mutex)
	for s in bridge_ext_states {
		if s.agent_instance_id != id do continue
		u := s.token_usage
		v = {u.ledger.totals, u.ledger.requests, strings.clone(u.ledger.epoch, context.temp_allocator), u.context_tokens,
			strings.clone(u.context_source, context.temp_allocator), strings.clone(u.observed_model, context.temp_allocator),
			u.transcript_ok, len(u.ledger.cursors)}
		return
	}
	return
}

// ult_forget drops the instance's in-memory state, as a bridge restart does.
@(private = "file")
ult_forget :: proc(id: string) {
	sync.mutex_lock(&bridge_ext_mutex)
	defer sync.mutex_unlock(&bridge_ext_mutex)
	for &s, i in bridge_ext_states {
		if s.agent_instance_id != id do continue
		context.allocator = bridge_ext_heap()
		bridge_ext_token_usage_destroy(&s.token_usage)
		bridge_ext_token_usage_destroy(&s.token_final)
		ordered_remove(&bridge_ext_states, i)
		return
	}
}

@(private = "file")
ult_fields :: proc(t: ^testing.T, id: string, run_count: int) -> json.Object {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, `{"x":0`)
	bridge_ext_token_usage_field(&b, id, run_count)
	strings.write_string(&b, "}")
	v, err := json.parse_string(strings.to_string(b), json.DEFAULT_SPECIFICATION, true, context.temp_allocator)
	testing.expect_value(t, err, json.Error.None)
	return v.(json.Object)
}

@(private = "file")
ult_int :: proc(obj: json.Object, key: string) -> i64 {
	n, _ := obj[key].(json.Integer)
	return i64(n)
}

// Claude fixture: msg_A (3 blocks, counted once), sidechain msg_S, msg_B.
ULT_CLAUDE_TOTALS :: contracts.Usage_Channels{input_uncached = 33, cache_read = 2200, cache_write = 700, cache_write_1h = 50, output = 56, reasoning = 12}

@(private = "file")
ult_scratch :: proc(tag: string) -> (saved, scratch, dir: string) {
	saved, scratch = usage_test_scratch_begin(tag)
	dir = fmt.tprintf("%s/transcripts", scratch)
	_ = os.make_directory_all(dir)
	return
}

@(test)
test_ext_usage_claude_transcript_counted_once_and_in_snapshot :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex); defer sync.mutex_unlock(&bridge_test_config_mutex)
	saved, scratch, dir := ult_scratch("claude-once")
	defer usage_test_scratch_end(saved, scratch)
	id := "inst_test_usage_claude_once"
	defer ult_forget(id)
	path := fmt.tprintf("%s/s1.jsonl", dir)
	ult_write(path, ULT_CLAUDE)
	now := bridge_runtime_now_ms()

	// The hook's own (tail) usage block is ignored once the bridge reads the transcript.
	hook_usage := `,"tool":{"name":"Read","use_id":"tu_1"},"usage":{"context_tokens":999,"output_tokens_total":1,"source":"claude_transcript"}`
	ult_ingest(t, id, ult_event("claude", "tool.end", "s1", path, hook_usage), now)
	v := ult_view(id)
	testing.expect_value(t, v.totals, ULT_CLAUDE_TOTALS)
	testing.expect_value(t, v.requests, i64(3))
	testing.expect(t, v.transcript_ok)
	testing.expect_value(t, v.context_tokens, i64(1220)) // msg_B: 20 + 1200 + 0
	testing.expect_value(t, v.context_source, contracts.USAGE_SOURCE_CLAUDE)
	testing.expect_value(t, v.observed_model, "claude-opus-4-7")

	// No new bytes, and a repeated content-block line: nothing more counted.
	ult_ingest(t, id, ult_event("claude", "tool.end", "s1", path, hook_usage), now + 1)
	lines := strings.split_lines(ULT_CLAUDE, context.temp_allocator)
	ult_append(path, strings.concatenate({lines[3], "\n", lines[6], "\n"}, context.temp_allocator))
	ult_ingest(t, id, ult_event("claude", "activity", "s1", path, `,"payload":{"state":"idle"}`), now + 2)
	v = ult_view(id)
	testing.expect_value(t, v.totals, ULT_CLAUDE_TOTALS)
	testing.expect_value(t, v.requests, i64(3))

	live := ult_fields(t, id, 1)["token_usage"].(json.Object)
	c := live["consumption"].(json.Object)
	testing.expect_value(t, ult_int(c, "input"), i64(33))
	testing.expect_value(t, ult_int(c, "cache_read"), i64(2200))
	testing.expect_value(t, ult_int(c, "cache_write"), i64(700))
	testing.expect_value(t, ult_int(c, "output"), i64(56))
	testing.expect_value(t, ult_int(c, "reasoning"), i64(12))
	testing.expect_value(t, ult_int(c, "requests"), i64(3))
	testing.expect(t, ult_int(c, "cost_usd_micros") > 0, "claude-opus-4-7 is in the bundled pricing table")
	testing.expect_value(t, c["cost_source"].(json.String), "estimate")
	testing.expect_value(t, c["priced_all"].(json.Boolean), true)
	testing.expect_value(t, string(c["epoch"].(json.String)), v.epoch)
	testing.expect_value(t, ult_int(live, "output_tokens_total"), i64(56)) // old hubs read the ledger's output
	testing.expect_value(t, ult_int(live, "context_tokens"), i64(1220))
}

@(test)
test_ext_usage_survives_clear_rollover_and_restart :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex); defer sync.mutex_unlock(&bridge_test_config_mutex)
	saved, scratch, dir := ult_scratch("survive")
	defer usage_test_scratch_end(saved, scratch)
	id := "inst_test_usage_survive"
	defer ult_forget(id)
	p1 := fmt.tprintf("%s/s1.jsonl", dir)
	p2 := fmt.tprintf("%s/s2.jsonl", dir)
	ult_write(p1, ULT_CLAUDE)
	now := bridge_runtime_now_ms()
	ult_ingest(t, id, ult_event("claude", "tool.end", "s1", p1, `,"tool":{"name":"Read"}`), now)
	epoch := ult_view(id).epoch

	// /clear: a new session and transcript. Consumption continues.
	lines := strings.split_lines(ULT_CLAUDE, context.temp_allocator)
	msg_c := test_rename(lines[6], "msg_B", "msg_C")
	ult_write(p2, strings.concatenate({msg_c, "\n"}, context.temp_allocator))
	ult_ingest(t, id, ult_event("claude", "session", "s2", p2, `,"payload":{"phase":"start","source":"clear"}`), now + 1)
	v := ult_view(id)
	want := ULT_CLAUDE_TOTALS
	want.input_uncached += 20; want.cache_read += 1200; want.output += 9
	testing.expect_value(t, v.totals, want)
	testing.expect_value(t, v.epoch, epoch) // same run
	testing.expect_value(t, v.context_tokens, i64(1220))

	// Rollover restart: context restarts, consumption stays.
	bridge_ext_token_usage_reset_instance(id)
	v = ult_view(id)
	testing.expect_value(t, v.totals, want)
	testing.expect_value(t, v.context_tokens, i64(0))

	// Bridge restart: the ledger and cursor offsets come back from disk, so
	// nothing is recounted and new lines still count.
	ult_forget(id)
	ult_ingest(t, id, ult_event("claude", "tool.end", "s2", p2, `,"tool":{"name":"Read"}`), now + 2)
	v = ult_view(id)
	testing.expect_value(t, v.totals, want)
	testing.expect_value(t, v.epoch, epoch)
	msg_d := test_rename(lines[6], "msg_B", "msg_D")
	ult_append(p2, strings.concatenate({msg_d, "\n"}, context.temp_allocator))
	ult_ingest(t, id, ult_event("claude", "tool.end", "s2", p2, `,"tool":{"name":"Read"}`), now + 3)
	v = ult_view(id)
	want.input_uncached += 20; want.cache_read += 1200; want.output += 9
	testing.expect_value(t, v.totals, want)
	testing.expect_value(t, v.requests, i64(5))

	// A hub stop without reset keeps the live ledger; a restart (reset_live)
	// moves the run's consumption into the final and starts a new run.
	testing.expect(t, bridge_ext_token_capture_final(id, 7))
	testing.expect_value(t, ult_view(id).totals, want)
	testing.expect(t, bridge_ext_token_capture_final(id, 7, reset_live = true, now = now + 4))
	root := ult_fields(t, id, 8)
	final := root["token_usage_final"].(json.Object)
	testing.expect_value(t, ult_int(final["consumption"].(json.Object), "output"), want.output)
	v = ult_view(id)
	testing.expect_value(t, v.totals, contracts.Usage_Channels{})
	testing.expect(t, v.epoch != epoch, "a new run gets a new epoch")
	// Lines already read belong to the finished run.
	ult_ingest(t, id, ult_event("claude", "tool.end", "s2", p2, `,"tool":{"name":"Read"}`), now + 5)
	testing.expect_value(t, ult_view(id).totals, contracts.Usage_Channels{})
}

@(test)
test_ext_usage_subagent_counts_consumption_not_context :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex); defer sync.mutex_unlock(&bridge_test_config_mutex)
	saved, scratch, dir := ult_scratch("subagent")
	defer usage_test_scratch_end(saved, scratch)
	id := "inst_test_usage_subagent"
	defer ult_forget(id)
	main_path := fmt.tprintf("%s/main.jsonl", dir)
	sub_path := fmt.tprintf("%s/agent-a1.jsonl", dir)
	lines := strings.split_lines(ULT_CLAUDE, context.temp_allocator)
	ult_write(main_path, strings.concatenate({lines[6], "\n"}, context.temp_allocator))
	// Subagent transcript entries; even a non-sidechain-looking line never sets context.
	ult_write(sub_path, strings.concatenate({test_rename(lines[1], "msg_A", "msg_X"), "\n"}, context.temp_allocator))
	now := bridge_runtime_now_ms()
	ult_ingest(t, id, ult_event("claude", "tool.end", "s1", main_path, `,"tool":{"name":"Read"}`), now)
	ult_ingest(t, id, ult_event("claude", "subagent.stop", "s1", main_path,
		`,"agent":{"id":"a1","type":"general-purpose"},"payload":{"agent_transcript_path":"`, sub_path, `"}`), now + 1)
	v := ult_view(id)
	testing.expect_value(t, v.totals.input_uncached, i64(30)) // 20 (msg_B) + 10 (msg_X)
	testing.expect_value(t, v.totals.cache_write, i64(200))
	testing.expect_value(t, v.requests, i64(2))
	testing.expect_value(t, v.context_tokens, i64(1220)) // context stays the main chain's
	testing.expect_value(t, v.cursors, 1) // a finished subagent cursor is dropped once read
}

@(test)
test_ext_usage_codex_resume_does_not_recount :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex); defer sync.mutex_unlock(&bridge_test_config_mutex)
	saved, scratch, dir := ult_scratch("codex-resume")
	defer usage_test_scratch_end(saved, scratch)
	now := bridge_runtime_now_ms()

	// Resumed: history is primed; the appended resume counts only its new request.
	id := "inst_test_usage_codex_resume"
	defer ult_forget(id)
	path := fmt.tprintf("%s/rollout.jsonl", dir)
	ult_write(path, ULT_CODEX_HISTORY)
	ult_ingest(t, id, ult_event("codex", "session", "thread-resume-1", path, `,"payload":{"phase":"start","source":"resume"}`), now)
	v := ult_view(id)
	testing.expect_value(t, v.totals, contracts.Usage_Channels{})
	testing.expect_value(t, v.context_tokens, i64(30550)) // occupancy still comes from the newest count
	ult_append(path, ULT_CODEX_AFTER)
	ult_ingest(t, id, ult_event("codex", "activity", "thread-resume-1", path, `,"payload":{"state":"idle"}`), now + 1)
	v = ult_view(id)
	testing.expect_value(t, v.totals, contracts.Usage_Channels{input_uncached = 8000, cache_read = 20000, output = 641, reasoning = 41})
	testing.expect_value(t, v.requests, i64(1))
	testing.expect_value(t, v.context_tokens, i64(28600))
	testing.expect_value(t, v.observed_model, "gpt-5.1-codex")

	// A fresh (non-resumed) reading of the same rollout counts the whole thread.
	id2 := "inst_test_usage_codex_fresh"
	defer ult_forget(id2)
	path2 := fmt.tprintf("%s/rollout2.jsonl", dir)
	ult_write(path2, strings.concatenate({ULT_CODEX_HISTORY, ULT_CODEX_AFTER}, context.temp_allocator))
	ult_ingest(t, id2, ult_event("codex", "session", "thread-resume-1", path2, `,"payload":{"phase":"start","source":"startup"}`), now)
	v = ult_view(id2)
	testing.expect_value(t, v.totals, contracts.Usage_Channels{input_uncached = 78000, cache_read = 420000, output = 8671, reasoning = 941})
	testing.expect_value(t, v.requests, i64(3)) // the re-emitted unchanged total is not a request
}

@(test)
test_ext_usage_unreadable_transcript_falls_back_to_hook :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex); defer sync.mutex_unlock(&bridge_test_config_mutex)
	saved, scratch, dir := ult_scratch("fallback")
	defer usage_test_scratch_end(saved, scratch)
	id := "inst_test_usage_fallback"
	defer ult_forget(id)
	path := fmt.tprintf("%s/missing.jsonl", dir)
	ult_ingest(t, id, ult_event("claude", "tool.end", "s1", path, `,"tool":{"name":"Read"},"usage":{"context_tokens":4242,"output_tokens_total":17,"source":"claude_transcript"}`), bridge_runtime_now_ms())
	v := ult_view(id)
	testing.expect(t, !v.transcript_ok)
	testing.expect_value(t, v.context_tokens, i64(4242))
	live := ult_fields(t, id, 1)["token_usage"].(json.Object)
	_, has_consumption := live["consumption"]
	testing.expect(t, !has_consumption, "no consumption without a readable transcript")
	testing.expect_value(t, ult_int(live, "output_tokens_total"), i64(17))
}

@(test)
test_ext_usage_samples_observe_for_acp :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex); defer sync.mutex_unlock(&bridge_test_config_mutex)
	saved, scratch, _ := ult_scratch("acp")
	defer usage_test_scratch_end(saved, scratch)
	id := "inst_test_usage_acp_samples"
	defer ult_forget(id)
	now := bridge_runtime_now_ms()
	bridge_ext_usage_mark_resume(id, "thread-1")
	samples := []contracts.Usage_Sample{
		{kind = .Cumulative, stream = "thread-1", channels = {input_uncached = 100, output = 10}, model = "gpt-5.1-codex"},
		{kind = .Cumulative, stream = "thread-1", channels = {input_uncached = 150, output = 14}, model = "gpt-5.1-codex"},
	}
	bridge_ext_usage_samples_observe(id, "codex", samples, now)
	v := ult_view(id)
	testing.expect_value(t, v.totals, contracts.Usage_Channels{input_uncached = 50, output = 4}) // the resumed stream's first sample is the baseline
	// Persisted: a restart reloads it.
	ult_forget(id)
	bridge_ext_usage_samples_observe(id, "codex", samples[1:], now + 1)
	testing.expect_value(t, ult_view(id).totals, contracts.Usage_Channels{input_uncached = 50, output = 4})
}

@(test)
test_ext_usage_codex_new_run_counts_only_growth :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex); defer sync.mutex_unlock(&bridge_test_config_mutex)
	saved, scratch, dir := ult_scratch("codex-new-run")
	defer usage_test_scratch_end(saved, scratch)
	id := "inst_test_usage_codex_new_run"
	defer ult_forget(id)
	path := fmt.tprintf("%s/rollout.jsonl", dir)
	ult_write(path, ULT_CODEX_HISTORY)
	now := bridge_runtime_now_ms()
	ult_ingest(t, id, ult_event("codex", "session", "thread-resume-1", path, `,"payload":{"phase":"start","source":"startup"}`), now)
	testing.expect_value(t, ult_view(id).totals.cache_read, i64(400000))

	// A hub restart starts a new run; the thread's next running total counts
	// only its growth, never the whole thread again.
	testing.expect(t, bridge_ext_token_capture_final(id, 1, reset_live = true, now = now + 1))
	testing.expect_value(t, ult_view(id).totals, contracts.Usage_Channels{})
	ult_append(path, ULT_CODEX_AFTER)
	ult_ingest(t, id, ult_event("codex", "activity", "thread-resume-1", path, `,"payload":{"state":"idle"}`), now + 2)
	v := ult_view(id)
	testing.expect_value(t, v.totals, contracts.Usage_Channels{input_uncached = 8000, cache_read = 20000, output = 641, reasoning = 41})
	testing.expect_value(t, v.requests, i64(1))
}

@(test)
test_ext_usage_event_during_running_pass_is_not_lost :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex); defer sync.mutex_unlock(&bridge_test_config_mutex)
	saved, scratch, dir := ult_scratch("inflight")
	defer usage_test_scratch_end(saved, scratch)
	id := "inst_test_usage_inflight"
	defer ult_forget(id)
	main_path := fmt.tprintf("%s/main.jsonl", dir)
	sub_path := fmt.tprintf("%s/agent-a2.jsonl", dir)
	lines := strings.split_lines(ULT_CLAUDE, context.temp_allocator)
	ult_write(main_path, strings.concatenate({lines[6], "\n"}, context.temp_allocator))
	ult_write(sub_path, strings.concatenate({test_rename(lines[1], "msg_A", "msg_Y"), "\n"}, context.temp_allocator))
	now := bridge_runtime_now_ms()
	ult_ingest(t, id, ult_event("claude", "tool.end", "s1", main_path, `,"tool":{"name":"Read"}`), now)

	set_inflight :: proc(id: string, on: bool) -> (rerun: bool) {
		sync.mutex_lock(&bridge_ext_mutex)
		defer sync.mutex_unlock(&bridge_ext_mutex)
		for &s in bridge_ext_states do if s.agent_instance_id == id {
			rerun = s.usage_rerun
			s.usage_inflight = on
		}
		return
	}
	// Another connection's pass is running: this subagent.stop must still be
	// registered and ask for one more read.
	set_inflight(id, true)
	ult_ingest(t, id, ult_event("claude", "subagent.stop", "s1", main_path,
		`,"agent":{"id":"a2","type":"general-purpose"},"payload":{"agent_transcript_path":"`, sub_path, `"}`), now + 1)
	testing.expect_value(t, ult_view(id).cursors, 2)
	testing.expect(t, set_inflight(id, false), "the running pass is asked to read again")

	ult_ingest(t, id, ult_event("claude", "tool.end", "s1", main_path, `,"tool":{"name":"Read"}`), now + 2)
	v := ult_view(id)
	testing.expect_value(t, v.requests, i64(2))
	testing.expect_value(t, v.totals.input_uncached, i64(30)) // msg_B 20 + msg_Y 10
	testing.expect_value(t, v.cursors, 1)
}
