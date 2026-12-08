package main

// Incremental transcript reading (chain "Token usage accuracy review vs
// t3code", REQ-USE-4). The hook runs once per event and keeps no state, so it
// can only look at the last 64 KiB of a transcript. The bridge is long-lived
// and on the same machine, so it keeps a byte offset per transcript and reads
// only what was appended since the last event:
//
//   - reads [offset, size) in USAGE_CURSOR_CHUNK pieces, at most
//     USAGE_CURSOR_READ_MAX bytes per advance (the next event continues);
//   - parses whole lines only: a partial last line stays unread until its
//     newline arrives, so the stored offset is always a line start;
//   - a line longer than USAGE_CURSOR_LINE_MAX is skipped without buffering
//     (a 5 MB tool result); if it was a usage entry (usage marker plus the
//     format's entry marker) it is logged, since its usage is lost;
//   - restarts from 0 when the file shrank or was replaced (new inode);
//   - only lines holding one of the format's markers are JSON-parsed.
//
// A position (Usage_Transcript_Pos) lives in the instance's Usage_Ledger and
// is persisted with it, so a bridge restart resumes exactly where it stopped.
// prime_until marks history a resumed session replays: samples from lines
// that end at or before it are baseline-only (usage_ledger_prime).

import "core:fmt"
import "core:os"
import "core:strings"
import contracts "odin_test:contracts"

USAGE_CURSOR_CHUNK :: 256 * 1024
// Longest line that is buffered and parsed. Claude assistant entries (where
// usage lives) stay far below it; huge lines are tool results.
USAGE_CURSOR_LINE_MAX :: 4 * 1024 * 1024
// Most bytes one advance reads (never less than LINE_MAX + one chunk, so a
// line that starts in one advance always completes in the next).
USAGE_CURSOR_READ_MAX :: 16 * 1024 * 1024
// Transcripts tracked per instance (main + finishing ones + subagents).
USAGE_TRANSCRIPT_CURSORS_MAX :: 16
// prime_until value meaning "set it to the file size at the first open".
USAGE_CURSOR_PRIME_AT_OPEN :: -1

Usage_Transcript_Pos :: struct {
	path:        string `json:"path"`,
	provider:    string `json:"provider"`,
	// Fallback stream for Cumulative samples whose transcript names none
	// (the provider session id).
	stream:      string `json:"stream"`,
	offset:      i64 `json:"offset"`,
	inode:       u64 `json:"inode"`,
	prime_until: i64 `json:"prime_until"`,
	// A subagent transcript: consumption only, never context.
	sidechain:   bool `json:"sidechain"`,
	// No longer the current transcript (a subagent that stopped, or a main
	// transcript replaced after /clear): dropped once read to its end.
	retired:     bool `json:"retired"`,
	// Inside an over-long line (offset is mid-line).
	skipping:    bool `json:"skipping"`,
	skip_marker: bool `json:"skip_marker"`,
	skip_entry:  bool `json:"skip_entry"`,
	// Parser state (contracts.Usage_Parse_State), persisted with the offset.
	meta_stream: string `json:"meta_stream"`,
	has_meta:    bool `json:"has_meta"`,
	model:       string `json:"model"`,
}

usage_transcript_pos_clone :: proc(p: Usage_Transcript_Pos, allocator := context.allocator) -> Usage_Transcript_Pos {
	out := p
	out.path = strings.clone(p.path, allocator)
	out.provider = strings.clone(p.provider, allocator)
	out.stream = strings.clone(p.stream, allocator)
	out.meta_stream = strings.clone(p.meta_stream, allocator)
	out.model = strings.clone(p.model, allocator)
	return out
}

usage_transcript_pos_destroy :: proc(p: ^Usage_Transcript_Pos, allocator := context.allocator) {
	delete(p.path, allocator); delete(p.provider, allocator); delete(p.stream, allocator)
	delete(p.meta_stream, allocator); delete(p.model, allocator)
	p^ = {}
}

// What one advance produced. samples[:primed] are history to prime, the rest
// count. Strings are owned by the allocator passed to the advance.
Usage_Cursor_Result :: struct {
	opened:  bool, // the transcript could be opened and stat'ed
	more:    bool, // unread bytes remain past the read budget
	samples: [dynamic]contracts.Usage_Sample,
	primed:  int,
	// An over-long line with a usage marker was skipped.
	lost_usage_line: bool,
}

usage_cursor_result_destroy :: proc(r: ^Usage_Cursor_Result) {
	// Sample strings come from the allocator the advance ran with.
	context.allocator = r.samples.allocator
	contracts.usage_samples_clear(&r.samples)
	delete(r.samples)
	r^ = {}
}

@(private = "file")
usage_cursor_marker_in :: proc(f: contracts.Usage_Transcript_Format, s: string) -> bool {
	return contracts.usage_line_has_marker(f, s)
}

// usage_cursor_skip_scan looks for the usage and entry markers in the next
// piece of a line being skipped. overlap keeps the last bytes of the previous
// piece so a marker split between two reads is still seen.
@(private = "file")
usage_cursor_skip_scan :: proc(f: contracts.Usage_Transcript_Format, pos: ^Usage_Transcript_Pos, overlap: ^[dynamic]u8, piece: []u8) {
	if pos.skip_marker && pos.skip_entry do return
	append(overlap, ..piece)
	buf := overlap^
	if !pos.skip_marker do pos.skip_marker = contracts.usage_line_has_marker(f, string(buf[:]))
	if !pos.skip_entry do pos.skip_entry = contracts.usage_line_has_entry_marker(f, string(buf[:]))
	keep := min(len(buf), 32)
	copy(buf[:keep], buf[len(buf) - keep:])
	resize(overlap, keep)
}

// usage_transcript_advance reads what was appended to pos.path since
// pos.offset and parses it with the provider's format, updating pos in place.
// read_max bounds the bytes read (raised to LINE_MAX + one chunk). Runs
// without any bridge lock (file I/O).
usage_transcript_advance :: proc(pos: ^Usage_Transcript_Pos, read_max: i64 = USAGE_CURSOR_READ_MAX, allocator := context.allocator) -> (r: Usage_Cursor_Result) {
	context.allocator = allocator
	r.samples = make([dynamic]contracts.Usage_Sample)
	format, has_format := contracts.usage_transcript_format_for(pos.provider)
	if !has_format || strings.trim_space(pos.path) == "" do return

	f, oerr := os.open(pos.path)
	if oerr != nil do return
	defer os.close(f)
	info, serr := os.fstat(f, context.temp_allocator)
	if serr != nil do return
	r.opened = true
	size := info.size
	inode := u64(info.inode)

	replaced := pos.inode != 0 && inode != 0 && inode != pos.inode
	if replaced || size < pos.offset {
		// A new or truncated file: everything in it is new content.
		pos.offset, pos.skipping, pos.skip_marker, pos.skip_entry = 0, false, false, false
		pos.has_meta = false
		delete(pos.meta_stream); pos.meta_stream = ""
		delete(pos.model); pos.model = ""
		if pos.prime_until != USAGE_CURSOR_PRIME_AT_OPEN do pos.prime_until = 0
	}
	pos.inode = inode
	if pos.prime_until == USAGE_CURSOR_PRIME_AT_OPEN do pos.prime_until = size
	if size <= pos.offset do return

	st := contracts.Usage_Parse_State{stream = strings.clone(pos.meta_stream), has_meta = pos.has_meta, model = strings.clone(pos.model)}
	defer {
		delete(pos.meta_stream); delete(pos.model)
		pos.meta_stream = strings.clone(st.stream)
		pos.model = strings.clone(st.model)
		pos.has_meta = st.has_meta
		contracts.usage_parse_state_destroy(&st)
	}

	// A line is only committed once whole, so the budget must fit the longest
	// buffered line or the cursor would re-read it forever.
	end := min(size, pos.offset + max(read_max, USAGE_CURSOR_LINE_MAX + USAGE_CURSOR_CHUNK))
	r.more = end < size
	chunk := make([]u8, USAGE_CURSOR_CHUNK)
	defer delete(chunk)
	line := make([dynamic]u8)
	defer delete(line)
	// Bytes of the skipped line's previous piece, so a marker split across
	// two reads is still seen.
	overlap := make([dynamic]u8)
	defer delete(overlap)

	read_at := pos.offset
	committed := pos.offset
	for read_at < end {
		want := int(min(i64(len(chunk)), end - read_at))
		n, rerr := os.read_at(f, chunk[:want], read_at)
		if n <= 0 || (rerr != nil && rerr != .EOF) do break
		data := chunk[:n]
		for len(data) > 0 {
			nl := strings.index_byte(string(data), '\n')
			piece := data if nl < 0 else data[:nl]
			if pos.skipping {
				usage_cursor_skip_scan(format, pos, &overlap, piece)
			} else {
				if len(line) + len(piece) > USAGE_CURSOR_LINE_MAX {
					usage_cursor_skip_scan(format, pos, &overlap, line[:])
					usage_cursor_skip_scan(format, pos, &overlap, piece)
					clear(&line)
					pos.skipping = true
				} else {
					append(&line, ..piece)
				}
			}
			if nl < 0 {
				read_at += i64(len(data))
				data = data[len(data):]
				if pos.skipping do committed = read_at // mid-line, resumable
				continue
			}
			// A whole line ends at read_at + nl.
			line_end := read_at + i64(nl) + 1
			if pos.skipping {
				if pos.skip_marker && pos.skip_entry do r.lost_usage_line = true
				pos.skipping, pos.skip_marker, pos.skip_entry = false, false, false
				clear(&overlap)
			} else if usage_cursor_marker_in(format, string(line[:])) {
				before := len(r.samples)
				_ = format.parse(&st, string(line[:]), &r.samples)
				for &s in r.samples[before:] {
					if pos.sidechain { s.sidechain = true; s.has_context = false; s.context_tokens = 0 }
					if s.stream == "" && pos.stream != "" { delete(s.stream); s.stream = strings.clone(pos.stream) }
				}
				if line_end <= pos.prime_until do r.primed = len(r.samples)
			}
			clear(&line)
			read_at = line_end
			data = data[nl + 1:]
			committed = line_end
		}
	}
	// An unterminated last line is not committed: it is read once it ends.
	pos.offset = committed
	return
}

// usage_cursor_lost_line_log notes (once per call site) that an over-long
// line carried usage the cursor could not parse.
usage_cursor_lost_line_log :: proc(instance_id, path: string) {
	fmt.eprintfln("bridge usage: skipped a transcript line over %d bytes that carried usage (instance %s, %s)", USAGE_CURSOR_LINE_MAX, instance_id, path)
}
