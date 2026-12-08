package extension

// Provider-reported context usage (ham.ext.v1 event.usage), read from the TAIL
// of the session transcript named by the hook's transcript_path.
//
// Budget: the hook must stay far inside the bridge RPC timeout and transcripts
// grow to tens of MiB, so only the last TRANSCRIPT_TAIL_MAX bytes are ever read
// (one positioned read; the file is never scanned). Every failure — no path,
// unreadable file, no usable record in the window, malformed JSON — returns
// ok=false and the caller omits usage. Nothing here writes to stdout or stderr.
//
//   Claude: assistant entries carry message.usage {input_tokens,
//     cache_read_input_tokens, cache_creation_input_tokens, output_tokens}.
//     context_tokens = input + cache_read + cache_creation of the LAST main-chain
//     assistant usage. output_tokens_total is reported only when the whole file
//     fits in the window (then the sum is exact, deduplicated per message.id:requestId);
//     a partial window cannot yield a session total. model = message.model of
//     that same entry (the concrete id, e.g. claude-opus-4-7, even when the
//     agent was launched with an alias such as `opus`).
//   Codex: rollout event_msg {payload:{type:"token_count", info:{
//     total_token_usage, last_token_usage, model_context_window}}}. From the last
//     token_count with non-null info: context_tokens = last total_tokens minus
//     reasoning_output_tokens (Codex's own "tokens in context window"),
//     output_tokens_total = total_token_usage.output_tokens, context_window =
//     model_context_window, model = turn_context.model of the newest
//     turn_context line in the window before that token_count, when present.
//
// Line parsing is shared with the bridge's incremental cursor
// (src/contracts/usage_claude.odin, usage_codex.odin); only the tail window
// and the reduction to one usage block live here.
//
// Transcript_Usage.model is allocated in context.temp_allocator (the hook
// process is short-lived and writes it straight into the event).

import json "core:encoding/json"
import "core:os"
import "core:strings"
import contracts "odin_test:contracts"

TRANSCRIPT_TAIL_MAX :: 64 * 1024

Transcript_Usage :: contracts.Ext_Usage

// transcript_tail reads at most limit bytes from the end of path. When the read
// starts mid-file the (probably partial) first line is dropped. from_start is
// true when the window covers the whole file. Caller deletes data.
transcript_tail :: proc(path: string, limit := TRANSCRIPT_TAIL_MAX) -> (data: []u8, from_start: bool, ok: bool) {
	if strings.trim_space(path) == "" || limit <= 0 do return nil, false, false
	f, oerr := os.open(path)
	if oerr != nil do return nil, false, false
	defer os.close(f)
	size, serr := os.file_size(f)
	if serr != nil || size <= 0 do return nil, false, false
	offset := max(size - i64(limit), 0)
	buf := make([]u8, int(size - offset))
	total := 0
	for total < len(buf) {
		n, rerr := os.read_at(f, buf[total:], offset + i64(total))
		if n <= 0 || (rerr != nil && rerr != .EOF) do break
		total += n
	}
	if total == 0 {
		delete(buf)
		return nil, false, false
	}
	data = buf[:total]
	if offset > 0 {
		nl := strings.index_byte(string(data), '\n')
		if nl < 0 {
			delete(buf)
			return nil, false, false
		}
		data = data[nl + 1:]
	}
	// data aliases buf from a non-zero offset; copy so the caller can delete it.
	out := make([]u8, len(data))
	copy(out, data)
	delete(buf)
	return out, offset == 0, true
}

USAGE_SOURCE_CLAUDE :: contracts.USAGE_SOURCE_CLAUDE

// claude_usage_reader is the Claude entry of the usage-source table
// (usage_source.odin): it takes the hook's transcript_path itself.
claude_usage_reader :: proc(root: json.Object) -> (Transcript_Usage, bool) {
	return claude_transcript_usage(json_get_string(root, "transcript_path"))
}

// claude_transcript_usage reads the Claude transcript tail. See file header.
claude_transcript_usage :: proc(path: string) -> (u: Transcript_Usage, ok: bool) {
	data, from_start, rok := transcript_tail(path)
	if !rok do return {}, false
	defer delete(data)
	return claude_usage_from_tail(string(data), from_start)
}

// claude_usage_from_tail parses a tail window (whole lines) with the shared
// line parser (contracts.usage_claude_parse_line). from_start says the window
// begins at the start of the file.
claude_usage_from_tail :: proc(tail: string, from_start: bool) -> (u: Transcript_Usage, ok: bool) {
	lines := strings.split_lines(tail)
	defer delete(lines)
	last := len(lines) - 1
	for last >= 0 && strings.trim_space(lines[last]) == "" do last -= 1

	st: contracts.Usage_Parse_State
	defer contracts.usage_parse_state_destroy(&st)
	samples := make([dynamic]contracts.Usage_Sample)
	defer {
		contracts.usage_samples_clear(&samples)
		delete(samples)
	}
	// Output total: deduplicated per request key (max wins), exact only when
	// the window is the whole file and every usage line parsed (the final
	// line may still be being written).
	per_key := make(map[string]i64)
	defer {
		for k in per_key do delete(k)
		delete(per_key)
	}
	anonymous: i64
	total_ok := from_start
	for line, idx in lines {
		if !contracts.usage_claude_parse_line(&st, line, &samples) {
			if idx < last do total_ok = false
			continue
		}
		for s in samples {
			if s.has_context {
				u.context_tokens = s.context_tokens
				u.model = strings.clone(s.model, context.temp_allocator) if s.model != "" else ""
				ok = true
			}
			if s.sidechain do continue
			if s.key == "" {
				anonymous += s.channels.output
			} else if prev, seen := per_key[s.key]; seen {
				per_key[s.key] = max(prev, s.channels.output)
			} else {
				per_key[strings.clone(s.key)] = s.channels.output
			}
		}
		contracts.usage_samples_clear(&samples)
	}
	if !ok do return {}, false
	u.source = USAGE_SOURCE_CLAUDE
	if total_ok {
		total := anonymous
		for _, v in per_key do total += v
		u.output_tokens_total, u.has_output_tokens_total = total, true
	}
	return u, true
}

USAGE_SOURCE_CODEX :: contracts.USAGE_SOURCE_CODEX

// codex_usage_reader is the Codex entry of the usage-source table.
codex_usage_reader :: proc(root: json.Object) -> (Transcript_Usage, bool) {
	return codex_transcript_usage(json_get_string(root, "transcript_path"))
}

// codex_transcript_usage reads the Codex rollout tail. See file header.
codex_transcript_usage :: proc(path: string) -> (u: Transcript_Usage, ok: bool) {
	data, _, rok := transcript_tail(path)
	if !rok do return {}, false
	defer delete(data)
	return codex_usage_from_tail(string(data))
}

// codex_usage_from_tail reports the newest token_count with info in the
// window, parsed by the shared line parser (contracts.usage_codex_parse_line).
codex_usage_from_tail :: proc(tail: string) -> (u: Transcript_Usage, ok: bool) {
	lines := strings.split_lines(tail)
	defer delete(lines)
	st: contracts.Usage_Parse_State
	defer contracts.usage_parse_state_destroy(&st)
	samples := make([dynamic]contracts.Usage_Sample)
	defer {
		contracts.usage_samples_clear(&samples)
		delete(samples)
	}
	for line in lines {
		_ = contracts.usage_codex_parse_line(&st, line, &samples)
		for s in samples {
			if !s.has_context do continue
			u = {}
			u.context_tokens = s.context_tokens
			if s.kind == .Cumulative {
				u.output_tokens_total, u.has_output_tokens_total = s.channels.output, true
			}
			if s.context_window > 0 do u.context_window, u.has_context_window = s.context_window, true
			if s.model != "" do u.model = strings.clone(s.model, context.temp_allocator)
			ok = true
		}
		contracts.usage_samples_clear(&samples)
	}
	if !ok do return {}, false
	u.source = USAGE_SOURCE_CODEX
	return u, true
}

// ext_event_usage writes ,"usage":{...} when ok. Call after ext_event_tool (if
// any) and before ext_event_end.
ext_event_usage :: proc(eb: ^Ext_Event_Builder, u: Transcript_Usage, ok: bool) {
	if !ok do return
	b := &eb.b
	buf: [32]u8
	strings.write_string(b, `,"usage":{"context_tokens":`)
	strings.write_string(b, int_text(buf[:], int(u.context_tokens)))
	if u.has_output_tokens_total {
		strings.write_string(b, `,"output_tokens_total":`)
		strings.write_string(b, int_text(buf[:], int(u.output_tokens_total)))
	}
	if u.has_context_window {
		strings.write_string(b, `,"context_window":`)
		strings.write_string(b, int_text(buf[:], int(u.context_window)))
	}
	if u.model != "" {
		strings.write_string(b, `,"model":`)
		json_write_string(b, u.model)
	}
	strings.write_string(b, `,"source":`)
	json_write_string(b, u.source)
	strings.write_byte(b, '}')
}
