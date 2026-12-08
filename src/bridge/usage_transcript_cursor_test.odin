package main

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

// Incremental transcript cursor (usage_transcript_cursor.odin): whole lines
// only, offset resume, reset on shrink/replace, bounded reads, over-long
// lines and history priming.

CURSOR_CLAUDE_FIXTURE :: #load("testdata/usage/claude_blocks.jsonl", string)

@(private = "file")
cursor_dir :: proc(tag: string) -> string {
	dir := fmt.tprintf("%s/.cache/heimdall-tests/usage-cursor-%s-%d", os.get_env("HOME", context.temp_allocator), tag, os.get_pid())
	_ = os.remove_all(dir)
	_ = os.make_directory_all(dir)
	return dir
}

@(private = "file")
cursor_write :: proc(path, data: string) {
	_ = os.write_entire_file(path, transmute([]u8)data)
}

@(private = "file")
cursor_append :: proc(path, data: string) {
	f, err := os.open(path, {.Write, .Append, .Create})
	if err != nil do return
	defer os.close(f)
	_, _ = os.write(f, transmute([]u8)data)
}

@(private = "file")
cursor_pos :: proc(path, provider: string) -> Usage_Transcript_Pos {
	return Usage_Transcript_Pos{path = strings.clone(path), provider = strings.clone(provider)}
}

@(private = "file")
cursor_keys :: proc(r: Usage_Cursor_Result) -> string {
	b := strings.builder_make(context.temp_allocator)
	for s, i in r.samples {
		if i > 0 do strings.write_byte(&b, ',')
		strings.write_string(&b, s.key)
	}
	return strings.to_string(b)
}

@(private = "file")
fixture_lines :: proc() -> []string {
	return strings.split_lines(strings.trim_right(CURSOR_CLAUDE_FIXTURE, "\n"), context.temp_allocator)
}

@(test)
test_usage_cursor_whole_lines_only_and_offset_resume :: proc(t: ^testing.T) {
	dir := cursor_dir("partial")
	defer os.remove_all(dir)
	path := fmt.tprintf("%s/t.jsonl", dir)
	lines := fixture_lines()
	half := len(lines[2]) / 2
	cursor_write(path, strings.concatenate({lines[0], "\n", lines[1], "\n", lines[2][:half]}, context.temp_allocator))

	pos := cursor_pos(path, "claude")
	defer usage_transcript_pos_destroy(&pos)
	r := usage_transcript_advance(&pos)
	testing.expect(t, r.opened && !r.more)
	testing.expect_value(t, cursor_keys(r), "msg_A:req_A")
	testing.expect_value(t, pos.offset, i64(len(lines[0]) + len(lines[1]) + 2)) // a partial last line stays unread
	usage_cursor_result_destroy(&r)

	cursor_append(path, strings.concatenate({lines[2][half:], "\n"}, context.temp_allocator))
	r = usage_transcript_advance(&pos)
	testing.expect_value(t, cursor_keys(r), "msg_A:req_A")
	testing.expect_value(t, r.samples[0].channels.output, i64(40))
	usage_cursor_result_destroy(&r)

	// Nothing new: nothing read.
	r = usage_transcript_advance(&pos)
	testing.expect_value(t, len(r.samples), 0)
	usage_cursor_result_destroy(&r)

	// A missing file is reported, not an error.
	gone := cursor_pos(fmt.tprintf("%s/none.jsonl", dir), "claude")
	defer usage_transcript_pos_destroy(&gone)
	r = usage_transcript_advance(&gone)
	testing.expect(t, !r.opened)
	usage_cursor_result_destroy(&r)
}

@(test)
test_usage_cursor_resets_on_shrink_and_replace :: proc(t: ^testing.T) {
	dir := cursor_dir("reset")
	defer os.remove_all(dir)
	path := fmt.tprintf("%s/t.jsonl", dir)
	cursor_write(path, CURSOR_CLAUDE_FIXTURE)
	pos := cursor_pos(path, "claude")
	defer usage_transcript_pos_destroy(&pos)
	r := usage_transcript_advance(&pos)
	testing.expect_value(t, len(r.samples), 5) // 3 blocks of msg_A, sidechain, msg_B; synthetic skipped
	usage_cursor_result_destroy(&r)

	lines := fixture_lines()
	// Truncated (rewritten shorter): read again from the start.
	cursor_write(path, strings.concatenate({lines[6], "\n"}, context.temp_allocator))
	r = usage_transcript_advance(&pos)
	testing.expect_value(t, cursor_keys(r), "msg_B:req_B")
	usage_cursor_result_destroy(&r)

	// Replaced by a longer file (new inode): read again from the start.
	tmp := fmt.tprintf("%s/t.jsonl.new", dir)
	cursor_write(tmp, strings.concatenate({lines[1], "\n", lines[6], "\n", lines[6], "\n"}, context.temp_allocator))
	_ = os.rename(tmp, path)
	r = usage_transcript_advance(&pos)
	testing.expect_value(t, cursor_keys(r), "msg_A:req_A,msg_B:req_B,msg_B:req_B")
	usage_cursor_result_destroy(&r)
}

@(test)
test_usage_cursor_large_transcript_with_huge_tool_line :: proc(t: ^testing.T) {
	dir := cursor_dir("large")
	defer os.remove_all(dir)
	path := fmt.tprintf("%s/t.jsonl", dir)
	lines := fixture_lines()

	// 20 MiB: usage, a 5 MB tool result (no usage marker), filler, usage.
	b := strings.builder_make()
	defer strings.builder_destroy(&b)
	strings.write_string(&b, lines[1]); strings.write_byte(&b, '\n')
	strings.write_string(&b, `{"type":"user","message":{"role":"user","content":[{"type":"tool_result","content":"`)
	for _ in 0 ..< 5 * 1000 * 1000 do strings.write_byte(&b, 'x')
	strings.write_string(&b, "\"}]}}\n")
	filler := strings.concatenate({`{"type":"user","message":{"content":"`, strings.repeat("y", 64 * 1024, context.temp_allocator), "\"}}\n"}, context.temp_allocator)
	for strings.builder_len(b) < 20 * 1024 * 1024 do strings.write_string(&b, filler)
	strings.write_string(&b, lines[6]); strings.write_byte(&b, '\n')
	cursor_write(path, strings.to_string(b))
	size := i64(strings.builder_len(b))

	pos := cursor_pos(path, "claude")
	defer usage_transcript_pos_destroy(&pos)
	keys := make([dynamic]string, context.temp_allocator)
	passes := 0
	for {
		r := usage_transcript_advance(&pos)
		passes += 1
		testing.expect(t, !r.lost_usage_line, "the tool result carries no usage")
		if passes == 1 do testing.expect(t, r.more && pos.offset <= USAGE_CURSOR_READ_MAX, "one advance reads a bounded amount")
		for s in r.samples do append(&keys, strings.clone(s.key, context.temp_allocator))
		more := r.more
		usage_cursor_result_destroy(&r)
		if !more || passes > 10 do break
	}
	testing.expect_value(t, strings.join(keys[:], ",", context.temp_allocator), "msg_A:req_A,msg_B:req_B")
	testing.expect_value(t, pos.offset, size)
	testing.expect(t, !pos.skipping)
}

@(test)
test_usage_cursor_overlong_usage_line_is_flagged :: proc(t: ^testing.T) {
	dir := cursor_dir("overlong")
	defer os.remove_all(dir)
	path := fmt.tprintf("%s/t.jsonl", dir)
	lines := fixture_lines()
	big := strings.concatenate({`{"type":"assistant","message":{"content":"`, strings.repeat("z", 2 * USAGE_CURSOR_LINE_MAX, context.temp_allocator), `"},"usage":{}}`, "\n", lines[6], "\n"}, context.temp_allocator)
	cursor_write(path, big)
	pos := cursor_pos(path, "claude")
	defer usage_transcript_pos_destroy(&pos)
	// The (minimum) read budget ends inside the 8 MiB line, so the cursor
	// resumes mid-line in skip mode on the next pass.
	lost := false
	passes := 0
	keys := make([dynamic]string, context.temp_allocator)
	for _ in 0 ..< 64 {
		r := usage_transcript_advance(&pos, 1)
		passes += 1
		if passes == 1 do testing.expect(t, r.more && pos.skipping, "the first pass stops inside the long line")
		lost ||= r.lost_usage_line
		for s in r.samples do append(&keys, strings.clone(s.key, context.temp_allocator))
		more := r.more
		usage_cursor_result_destroy(&r)
		if !more do break
	}
	testing.expect(t, lost, "a skipped line that carried usage is reported")
	testing.expect_value(t, strings.join(keys[:], ",", context.temp_allocator), "msg_B:req_B")
}

@(test)
test_usage_cursor_primes_history_at_open :: proc(t: ^testing.T) {
	dir := cursor_dir("prime")
	defer os.remove_all(dir)
	path := fmt.tprintf("%s/t.jsonl", dir)
	cursor_write(path, CURSOR_CLAUDE_FIXTURE)
	pos := cursor_pos(path, "claude")
	defer usage_transcript_pos_destroy(&pos)
	pos.prime_until = USAGE_CURSOR_PRIME_AT_OPEN
	r := usage_transcript_advance(&pos)
	testing.expect_value(t, r.primed, len(r.samples))
	testing.expect_value(t, pos.prime_until, i64(len(CURSOR_CLAUDE_FIXTURE)))
	usage_cursor_result_destroy(&r)

	lines := fixture_lines()
	cursor_append(path, strings.concatenate({test_rename(lines[6], "msg_B", "msg_C"), "\n"}, context.temp_allocator))
	r = usage_transcript_advance(&pos)
	testing.expect_value(t, r.primed, 0)
	testing.expect_value(t, cursor_keys(r), "msg_C:req_B")
	usage_cursor_result_destroy(&r)

	// A subagent cursor forces sidechain: consumption only.
	sub := cursor_pos(path, "claude")
	defer usage_transcript_pos_destroy(&sub)
	sub.sidechain = true
	r = usage_transcript_advance(&sub)
	for s in r.samples do testing.expect(t, s.sidechain && !s.has_context)
	usage_cursor_result_destroy(&r)
}

// test_rename replaces every from with to (temp allocator).
test_rename :: proc(line, from, to: string) -> string {
	out, _ := strings.replace_all(line, from, to, context.temp_allocator)
	return out
}

@(test)
test_usage_cursor_overlong_task_result_is_not_lost_usage :: proc(t: ^testing.T) {
	dir := cursor_dir("task-result")
	defer os.remove_all(dir)
	path := fmt.tprintf("%s/t.jsonl", dir)
	lines := fixture_lines()
	// A Task tool result: a user entry whose toolUseResult carries its own usage.
	big := strings.concatenate({`{"type":"user","message":{"content":"`, strings.repeat("q", USAGE_CURSOR_LINE_MAX + 10, context.temp_allocator),
		`"},"toolUseResult":{"usage":{"input_tokens":1,"output_tokens":2}}}`, "\n", lines[6], "\n"}, context.temp_allocator)
	cursor_write(path, big)
	pos := cursor_pos(path, "claude")
	defer usage_transcript_pos_destroy(&pos)
	r := usage_transcript_advance(&pos)
	defer usage_cursor_result_destroy(&r)
	testing.expect(t, !r.more)
	testing.expect(t, !r.lost_usage_line, "a user entry's usage is not the agent's")
	testing.expect_value(t, cursor_keys(r), "msg_B:req_B")
}
