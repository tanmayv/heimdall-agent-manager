package contracts

import "core:testing"

// Transcript usage line parsers (usage_claude.odin, usage_codex.odin) and the
// format registry (usage_transcript.odin).

@(private = "file")
parse_lines :: proc(f: Usage_Transcript_Format, lines: []string) -> (out: [dynamic]Usage_Sample, st: Usage_Parse_State) {
	out = make([dynamic]Usage_Sample)
	for l in lines do _ = f.parse(&st, l, &out)
	return
}

@(private = "file")
free_samples :: proc(out: ^[dynamic]Usage_Sample, st: ^Usage_Parse_State) {
	usage_samples_clear(out)
	delete(out^)
	usage_parse_state_destroy(st)
}

@(test)
test_usage_transcript_format_registry :: proc(t: ^testing.T) {
	c, ok := usage_transcript_format_for("Claude")
	testing.expect(t, ok && c.source == USAGE_SOURCE_CLAUDE)
	x, xok := usage_transcript_format_for("codex")
	testing.expect(t, xok && x.source == USAGE_SOURCE_CODEX)
	_, aok := usage_transcript_format_for("antigravity")
	testing.expect(t, !aok, "a provider without transcript usage has no format")
	testing.expect(t, usage_line_has_marker(c, `{"usage":{}}`))
	testing.expect(t, !usage_line_has_marker(c, `{"type":"user","content":"\"usage\" escaped"}`), "escaped text never matches the quoted marker")
}

@(test)
test_usage_claude_parse_line_request_samples :: proc(t: ^testing.T) {
	f, _ := usage_transcript_format_for("claude")
	out, st := parse_lines(f, {
		`{"type":"user","message":{"content":"usage"}}`,
		`{"type":"assistant","requestId":"req_A","message":{"id":"msg_A","model":"claude-opus-4-7","usage":{"input_tokens":10,"cache_read_input_tokens":1000,"cache_creation_input_tokens":200,"cache_creation":{"ephemeral_1h_input_tokens":50},"output_tokens":40,"output_tokens_details":{"thinking_tokens":12}}}}`,
		`{"type":"assistant","isSidechain":true,"requestId":"req_S","message":{"id":"msg_S","model":"claude-opus-4-7","usage":{"input_tokens":3,"cache_creation_input_tokens":500,"output_tokens":7}}}`,
		`{"type":"assistant","message":{"id":"msg_syn","model":"<synthetic>","usage":{"input_tokens":0,"output_tokens":0}}}`,
		`{"type":"assistant","message":{"model":"claude-opus-4-7","usage":{"input_tokens":1,"output_tokens":2}}}`,
	})
	defer free_samples(&out, &st)
	testing.expect_value(t, len(out), 3)
	a := out[0]
	testing.expect_value(t, a.kind, Usage_Sample_Kind.Request)
	testing.expect_value(t, a.key, "msg_A:req_A")
	testing.expect_value(t, a.model, "claude-opus-4-7")
	testing.expect_value(t, a.channels, Usage_Channels{input_uncached = 10, cache_read = 1000, cache_write = 200, cache_write_1h = 50, output = 40, reasoning = 12})
	testing.expect(t, a.has_context && !a.sidechain)
	testing.expect_value(t, a.context_tokens, i64(1210))
	s := out[1]
	testing.expect(t, s.sidechain && !s.has_context, "a sidechain counts toward consumption, never context")
	testing.expect_value(t, s.key, "msg_S:req_S")
	testing.expect_value(t, out[2].key, "") // no message id: an empty key (always counted)

	// A usage line still being written is reported as unparseable.
	bad: [dynamic]Usage_Sample
	defer delete(bad)
	st2: Usage_Parse_State
	testing.expect(t, !usage_claude_parse_line(&st2, `{"type":"assistant","message":{"usage":{"input_`, &bad))
	testing.expect(t, usage_claude_parse_line(&st2, `not json, no marker`, &bad))
}

@(test)
test_usage_codex_parse_line_cumulative_samples :: proc(t: ^testing.T) {
	f, _ := usage_transcript_format_for("codex")
	out, st := parse_lines(f, {
		`{"type":"session_meta","payload":{"id":"child-thread"}}`,
		// A forked child repeats its parent's meta: only the first names the thread.
		`{"type":"session_meta","payload":{"id":"parent-thread"}}`,
		`{"type":"event_msg","payload":{"type":"token_count","info":null}}`,
		`{"type":"turn_context","payload":{"model":"gpt-5.1-codex"}}`,
		`{"type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":29000,"cached_input_tokens":20000,"output_tokens":2000,"reasoning_output_tokens":500,"total_tokens":31000},"last_token_usage":{"input_tokens":9000,"cached_input_tokens":4000,"output_tokens":700,"reasoning_output_tokens":100,"total_tokens":9700},"model_context_window":258400}}}`,
		`{"type":"event_msg","payload":{"type":"token_count","info":{"last_token_usage":{"input_tokens":5,"output_tokens":1,"total_tokens":6}}}}`,
	})
	defer free_samples(&out, &st)
	testing.expect_value(t, len(out), 2)
	c := out[0]
	testing.expect_value(t, c.kind, Usage_Sample_Kind.Cumulative)
	testing.expect_value(t, c.stream, "child-thread")
	testing.expect_value(t, c.model, "gpt-5.1-codex")
	testing.expect_value(t, c.channels, Usage_Channels{input_uncached = 9000, cache_read = 20000, output = 2000, reasoning = 500})
	testing.expect(t, c.has_last)
	testing.expect_value(t, c.last, Usage_Channels{input_uncached = 5000, cache_read = 4000, output = 700, reasoning = 100})
	testing.expect_value(t, c.context_tokens, i64(9600))
	testing.expect_value(t, c.context_window, i64(258400))
	testing.expect_value(t, out[1].kind, Usage_Sample_Kind.Occupancy) // no running total: occupancy only
	testing.expect_value(t, st.model, "gpt-5.1-codex")
}
