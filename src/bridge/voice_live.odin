package main

import "base:runtime"
import "core:encoding/base64"
import "core:encoding/json"
import "core:fmt"
import "core:mem/virtual"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import c "odin_test:contracts"
import jsonx "odin_test:lib/jsonx"
import speech "odin_test:lib/speech"
import ws "odin_test:lib/ws"

BRIDGE_VOICE_CALLS_CAP :: 32
BRIDGE_VOICE_QUEUE_CAP :: 128 * 1024
BRIDGE_VOICE_PCM_BYTES_PER_SECOND :: 48000
BRIDGE_VOICE_AUDIO_CAP :: 60 * BRIDGE_VOICE_PCM_BYTES_PER_SECOND
BRIDGE_VOICE_SNAPSHOT_STEP :: 9 * BRIDGE_VOICE_PCM_BYTES_PER_SECOND / 10
BRIDGE_VOICE_SNAPSHOT_AUTO_STEP :: 3 * BRIDGE_VOICE_SNAPSHOT_STEP
BRIDGE_VOICE_SNAPSHOT_TIMEOUT_MS :: 4000
BRIDGE_VOICE_TRANSCRIPT_CAP :: 4096
BRIDGE_VOICE_TTS_CAP :: 512 * 1024
BRIDGE_VOICE_DRAIN_BUDGET :: 64 * 1024

Bridge_Voice_Outbound_Kind :: enum { Control, Audio, Optional }
Bridge_Voice_Outbound :: struct {
	wire: string,
	kind: Bridge_Voice_Outbound_Kind,
}

Bridge_Voice_Attachment :: struct {
	// Fields before the worker marker are shared under bridge_voice_mu,
	// except stop, which is passed directly to the speech HTTP cancellation hook.
	id, open: string,
	inbound: [dynamic]string,
	outbound: [dynamic]Bridge_Voice_Outbound,
	in_bytes, out_bytes: int,
	debug_wire_seq: [2]int,
	stop, finished: bool,
	// The rest belongs exclusively to the attachment worker.
	stt: speech.Realtime_STT,
	file_stt, snapshot_stt: ^Bridge_Voice_File_STT,
	snapshot_bytes: int,
	stt_command, tts_command: Maybe(c.Voice_Test_Command),
	codec, utterance: string,
	language: speech.Language_Policy,
	voice_by_language: map[string]string,
	collecting, waiting, stt_failed: bool,
	// Immutable after open. Only the attachment worker owns the counters/ticks.
	debug_report, debug_stt_first_frame, debug_stt_first_result: bool,
	debug_filter_seq, debug_stt_seq: int,
	debug_stt_start: time.Tick,
	last_speech, speech_started: time.Tick,
	pcm_or_ogg: [dynamic]byte,
	filter: speech.Speakable_Filter,
	grouper: speech.Grouper,
	turn, tail, markdown_tail: string,
	groups: [dynamic]string,
	jobs: [2]^Bridge_Voice_TTS,
	seq, next_segment: u32,
	start_tick: time.Tick,
	turn_seq: u64,
	turn_cancelled, turn_final: bool,
}

Bridge_Voice_File_STT :: struct {
	attachment: ^Bridge_Voice_Attachment,
	worker: ^thread.Thread,
	clip: [dynamic]byte,
	pcm, advisory, recognized: bool,
	language: string,
	cancel, done: bool,
	text, detected, err: string,
	http_status: int,
	debug_utterance: string,
	debug_id: int,
}

Bridge_Voice_TTS :: struct {
	mu: sync.Mutex,
	attachment: ^Bridge_Voice_Attachment,
	text, segment_id, turn, voice: string,
	turn_seq: u64,
	audio: [dynamic]byte,
	done, cancel, started, error_reported: bool,
	debug_start: time.Tick,
	debug_first: bool,
	worker: ^thread.Thread,
	error: speech.Speech_Error,
}

bridge_voice_mu: sync.Mutex
bridge_voice_calls: map[string]^Bridge_Voice_Attachment

bridge_voice_receive :: proc(raw: string, conn: ^ws.Connection = nil) -> bool {
	type := jsonx.extract_string(raw, "type", top_level_only = true, allocator = context.temp_allocator)
	if type != c.VOICE_OPEN && type != c.VOICE_DATA && type != c.VOICE_CLOSE do return false
	id := jsonx.extract_string(raw, "session_id", top_level_only = true, allocator = context.temp_allocator)
	if !c.voice_token_valid(id, 160) do return true
	sync.mutex_lock(&bridge_voice_mu)
	locked := true
	defer if locked do sync.mutex_unlock(&bridge_voice_mu)
	entry := bridge_voice_calls[id]
	if type == c.VOICE_OPEN {
		if entry != nil do return true
		if refusal := bridge_voice_open_refusal(id, len(bridge_voice_calls), len(raw)); refusal != "" {
			sync.mutex_unlock(&bridge_voice_mu)
			locked = false
			if conn != nil do _ = ws.send_text_sensitive(conn, refusal)
			return true
		}
		entry = new(Bridge_Voice_Attachment)
		entry.id, entry.open = strings.clone(id), strings.clone(raw)
		if bridge_voice_calls == nil do bridge_voice_calls = make(map[string]^Bridge_Voice_Attachment)
		bridge_voice_calls[entry.id] = entry
		thread.run_with_data(entry, bridge_voice_worker)
		return true
	}
	if entry == nil || entry.finished || sync.atomic_load(&entry.stop) do return true
	if type == c.VOICE_CLOSE || len(raw) > BRIDGE_VOICE_QUEUE_CAP-entry.in_bytes {
		bridge_voice_stop_locked(entry, "voice_backpressure" if type != c.VOICE_CLOSE else "")
		return true
	}
	append(&entry.inbound, strings.clone(raw))
	entry.in_bytes += len(raw)
	return true
}

// Before stopping for overflow, replace pending data with a bounded terminal
// control so the Hub does not leave the other bridge and browser attached.
bridge_voice_stop_locked :: proc(entry: ^Bridge_Voice_Attachment, error: string) {
	if sync.atomic_load(&entry.stop) do return
	clear_voice_queue(&entry.inbound)
	clear_voice_outbound(entry)
	entry.in_bytes = 0
	if error != "" {
		bridge_voice_log_error(entry.id, nil, "attachment", error, "attachment queue overflow")
		if notice := bridge_voice_close_json(entry.id, error); notice != "" {
			append(&entry.outbound, Bridge_Voice_Outbound{wire = strings.clone(notice)})
			entry.out_bytes = len(notice)
		}
	}
	sync.atomic_store(&entry.stop, true)
}

bridge_voice_close_json :: proc(id, reason: string) -> string {
	bytes, err := json.marshal(c.Voice_Live_Frame{type = c.VOICE_CLOSE, session_id = id,
		control = c.Voice_Live_Control{type = "error", error = reason}}, allocator = context.temp_allocator)
	return string(bytes) if err == nil else ""
}

bridge_voice_open_refusal :: proc(id: string, count, size: int) -> string {
	reason := "voice_bridge_capacity" if count >= BRIDGE_VOICE_CALLS_CAP else ("voice_bad_open" if size > 64*1024 else "")
	if reason == "" do return ""
	bridge_voice_log_error(id, nil, "attachment", reason, reason)
	return bridge_voice_close_json(id, reason)
}

bridge_voice_disconnected :: proc() {
	sync.mutex_guard(&bridge_voice_mu)
	for _, entry in bridge_voice_calls {
		sync.atomic_store(&entry.stop, true)
		clear_voice_outbound(entry)
		clear_voice_queue(&entry.inbound)
		entry.out_bytes, entry.in_bytes = 0, 0
	}
}

clear_voice_queue :: proc(queue: ^[dynamic]string) {
	for item in queue^ do delete(item)
	clear(queue)
}

clear_voice_outbound :: proc(entry: ^Bridge_Voice_Attachment) {
	for item in entry.outbound do delete(item.wire)
	clear(&entry.outbound)
	entry.out_bytes = 0
}

// Move FIFO frames to the runtime writer's batch. The caller owns their bytes.
bridge_voice_take_outbound_locked :: proc(entry: ^Bridge_Voice_Attachment, frames: ^[dynamic]string, budget: ^int) {
	n := 0
	for item in entry.outbound {
		if len(item.wire) > budget^ do break
		append(frames, item.wire)
		budget^ -= len(item.wire)
		entry.out_bytes -= len(item.wire)
		n += 1
	}
	copy(entry.outbound[:], entry.outbound[n:])
	resize(&entry.outbound, len(entry.outbound)-n)
}

bridge_voice_drain :: proc(conn: ^ws.Connection) -> bool {
	frames: [dynamic]string
	frames.allocator = context.temp_allocator
	more := false
	budget := BRIDGE_VOICE_DRAIN_BUDGET
	{
		sync.mutex_guard(&bridge_voice_mu)
		finished: [dynamic]^Bridge_Voice_Attachment
		finished.allocator = context.temp_allocator
		for _, entry in bridge_voice_calls {
			bridge_voice_take_outbound_locked(entry, &frames, &budget)
			more = more || len(entry.outbound) != 0
			if entry.finished && len(entry.outbound) == 0 do append(&finished, entry)
		}
		for entry in finished {
			delete_key(&bridge_voice_calls, entry.id)
			clear_voice_queue(&entry.inbound)
			delete(entry.inbound)
			delete(entry.outbound)
			delete(entry.id)
			delete(entry.open)
			free(entry)
		}
	}
	for frame in frames {
		_ = ws.send_text_sensitive(conn, frame)
		delete(frame)
	}
	return more
}

bridge_voice_pop :: proc(entry: ^Bridge_Voice_Attachment) -> string {
	sync.mutex_guard(&bridge_voice_mu)
	if len(entry.inbound) == 0 do return ""
	raw := entry.inbound[0]
	ordered_remove(&entry.inbound, 0)
	entry.in_bytes -= len(raw)
	return raw
}

bridge_voice_encode :: proc(entry: ^Bridge_Voice_Attachment, frame: c.Voice_Live_Frame) -> string {
	frame := frame
	frame.session_id = entry.id
	if frame.type == "" do frame.type = c.VOICE_DATA
	bytes, err := json.marshal(frame, allocator = context.temp_allocator)
	return string(bytes) if err == nil && len(bytes) <= 8192 else ""
}

bridge_voice_reclaim_locked :: proc(entry: ^Bridge_Voice_Attachment, incoming: int, kind: Bridge_Voice_Outbound_Kind) {
	for i := len(entry.outbound)-1; i >= 0 && incoming > BRIDGE_VOICE_QUEUE_CAP-entry.out_bytes; i -= 1 {
		item := entry.outbound[i]
		if item.kind != kind do continue
		entry.out_bytes -= len(item.wire)
		ordered_remove(&entry.outbound, i)
		delete(item.wire)
	}
}

bridge_voice_enqueue_locked :: proc(entry: ^Bridge_Voice_Attachment, wire: string, kind: Bridge_Voice_Outbound_Kind, required := false) -> bool {
	if wire == "" || sync.atomic_load(&entry.stop) do return false
	if required {
		// A combined attachment must be able to publish the STT final and
		// readiness even if TTS filled the shared queue. Preserve control order.
		bridge_voice_reclaim_locked(entry, len(wire), .Optional)
		bridge_voice_reclaim_locked(entry, len(wire), .Audio)
	}
	if len(wire) > BRIDGE_VOICE_QUEUE_CAP-entry.out_bytes do return false
	append(&entry.outbound, Bridge_Voice_Outbound{strings.clone(wire), kind})
	entry.out_bytes += len(wire)
	return true
}

bridge_voice_emit :: proc(entry: ^Bridge_Voice_Attachment, frame: c.Voice_Live_Frame, debug := false) -> bool {
	frame := frame
	if debug do sync.mutex_lock(&bridge_voice_mu)
	defer if debug do sync.mutex_unlock(&bridge_voice_mu)
	control, _ := frame.control.?
	if debug {
		role := 0 if control.type == "debug.stt" else 1
		entry.debug_wire_seq[role] += 1
		control.debug_seq = entry.debug_wire_seq[role]
		frame.control = control
	}
	wire := bridge_voice_encode(entry, frame)
	if !debug do sync.mutex_lock(&bridge_voice_mu)
	defer if !debug do sync.mutex_unlock(&bridge_voice_mu)
	if debug && len(wire) + entry.out_bytes > BRIDGE_VOICE_QUEUE_CAP / 4 do return false
	kind := Bridge_Voice_Outbound_Kind.Control
	if frame.stream == "down" do kind = .Audio
	if debug || control.type == "transcript.partial" do kind = .Optional
	return bridge_voice_enqueue_locked(entry, wire, kind)
}

bridge_voice_control :: proc(entry: ^Bridge_Voice_Attachment, control: c.Voice_Live_Control) -> bool {
	return bridge_voice_emit(entry, {control = control})
}

bridge_voice_debug_control :: proc(entry: ^Bridge_Voice_Attachment, control: c.Voice_Live_Control) -> bool {
	return bridge_voice_emit(entry, {control = control}, debug = true)
}

// Opt-in controls are ephemeral and best effort. Use only diagnostic scalars
// and speech-route text. Never forward provider configuration or error bodies.
bridge_voice_debug_text :: proc(entry: ^Bridge_Voice_Attachment, control: c.Voice_Live_Control, text: string) {
	control := control
	remaining := text
	for part := 1; ; part += 1 {
		n := min(1024, len(remaining))
		// Split on UTF-8 boundaries, leaving room for worst-case JSON escaping.
		for n < len(remaining) && (remaining[n] & 0xc0) == 0x80 do n -= 1
		control.text = remaining[:n]
		control.debug_part, control.debug_last = part, n == len(remaining)
		if !bridge_voice_debug_control(entry, control) || control.debug_last do break
		remaining = remaining[n:]
	}
}

bridge_voice_debug_elapsed :: proc(start: time.Tick) -> f64 {
	return f64(time.tick_since(start)) / f64(time.Millisecond)
}

bridge_voice_debug_stt_job :: proc(entry: ^Bridge_Voice_Attachment, job: ^Bridge_Voice_File_STT) {
	if !entry.debug_report do return
	entry.debug_stt_seq += 1
	job.debug_id = entry.debug_stt_seq
	job.debug_utterance = strings.clone(entry.utterance)
}

bridge_voice_log_error :: proc(session_id: string, command: Maybe(c.Voice_Test_Command),
	stage, code, detail: string, http_status := 0) {
	cmd, _ := command.?
	// These are internal diagnostics, never raw provider bodies, URLs or audio.
	fmt.eprintfln("bridge voice: session=%q stage=%s provider=%q protocol=%q code=%q http_status=%d detail=%q",
		session_id, stage, cmd.provider_id, cmd.config.protocol, code, http_status, detail)
}

bridge_voice_tts_error :: proc(entry: ^Bridge_Voice_Attachment, detail: string, retry := false) -> bool {
	code := "voice_tts_failed"
	if strings.has_prefix(detail, "voice_tts_") {
		code = detail
	} else if detail == "timed out" {
		code = "voice_tts_timeout"
	} else if bridge_voice_connection_error(detail) {
		code = "voice_tts_connection_failed"
	}
	control := c.Voice_Live_Control{type = "error", error = code}
	// A completed job can defer its error until the PCM drains. Errors
	// without a retained job instead use the required-control admission.
	admitted := bridge_voice_control(entry, control) if retry else bridge_voice_required_control(entry, control)
	if admitted || !retry do bridge_voice_log_error(entry.id, entry.tts_command, "tts", code, detail)
	return admitted
}

// Completion controls are not droppable. A client must never see readiness
// after its final transcript or terminal error failed to enter the queue.
bridge_voice_required_control :: proc(entry: ^Bridge_Voice_Attachment, control: c.Voice_Live_Control) -> bool {
	wire := bridge_voice_encode(entry, {control = control})
	sync.mutex_guard(&bridge_voice_mu)
	if bridge_voice_enqueue_locked(entry, wire, .Control, required = true) do return true
	bridge_voice_stop_locked(entry, "voice_backpressure")
	return false
}

bridge_voice_connection_error :: proc(detail: string) -> bool {
	switch detail {
	case "DNS resolution failed", "connect failed", "TLS handshake failed",
		"TLS certificate verification failed", "send failed", "receive failed":
		return true
	}
	return false
}

bridge_voice_stt_code :: proc(detail: string) -> string {
	switch detail {
	case "response did not decode": return "voice_stt_invalid_response"
	case "timed out": return "voice_stt_timeout"
	}
	if bridge_voice_connection_error(detail) do return "voice_stt_connection_failed"
	return detail if strings.has_prefix(detail, "voice_") else "voice_stt_failed"
}

bridge_voice_stt_error :: proc(entry: ^Bridge_Voice_Attachment, detail: string, http_status := 0) {
	code := bridge_voice_stt_code(detail)
	bridge_voice_log_error(entry.id, entry.stt_command, "stt", code, detail, http_status)
	entry.stt_failed = true
	bridge_voice_required_control(entry, {type = "error", error = code})
}

bridge_voice_provider :: proc(command: c.Voice_Test_Command) -> (p: speech.Provider, reason: string) {
	p.config = command.config
	p.url, reason = bridge_voice_test_target(command)
	if reason != "" do return
	if command.secret_version != "" {
		secret, ok := bridge_voice_load_secrets(command.provider_id, command.secret_version)
		if !ok { reason = "voice_credentials_unavailable"; return }
		p.secrets = secret
	}
	return
}

bridge_voice_codec :: proc(stt: c.Voice_Test_Command, browser_ogg_opus := false) -> string {
	if !browser_ogg_opus do return "pcm16"
	if c.voice_realtime_stt_protocol(stt.config.protocol) do return "pcm16"
	loc := stt.config.location
	if loc.kind == "app" || (loc.kind == "bridge" && (loc.host == "" || loc.host == "localhost" ||
		loc.host == "::1" || strings.has_prefix(loc.host, "127."))) { return "pcm16" }
	return "ogg-opus"
}

bridge_voice_worker :: proc(data: rawptr) {
	entry := (^Bridge_Voice_Attachment)(data)
	defer {
		sync.mutex_guard(&bridge_voice_mu)
		entry.finished = true
	}
	open_arena, step_arena: virtual.Arena
	if virtual.arena_init_growing(&open_arena) != nil do return
	defer virtual.arena_destroy(&open_arena)
	if virtual.arena_init_growing(&step_arena) != nil do return
	defer virtual.arena_destroy(&step_arena)
	context.temp_allocator = virtual.arena_allocator(&step_arena)
	input: c.Voice_Live_Open
	if json.unmarshal_string(entry.open, &input, allocator = virtual.arena_allocator(&open_arena)) != nil do return
	entry.start_tick = time.tick_now()
	entry.stt_command, entry.tts_command = input.stt, input.tts
	entry.debug_report = input.debug_report
	entry.language.pinned, entry.voice_by_language = input.language, input.voice_by_language
	defer bridge_voice_stt_reset(entry, true)
	defer bridge_voice_file_destroy(&entry.file_stt)
	defer bridge_voice_file_destroy(&entry.snapshot_stt)
	defer delete(entry.language.locked)
	defer bridge_voice_tts_destroy(entry)
	if stt, ok := input.stt.?; ok {
		entry.codec = bridge_voice_codec(stt, input.browser_ogg_opus)
		if !bridge_voice_control(entry, {type = "voice_codec", codec = entry.codec}) do return
	}
	if entry.debug_report {
		if stt, ok := input.stt.?; ok do bridge_voice_debug_text(entry, {type = "debug.stt", stage = "provider", language = input.language}, stt.config.name)
		if tts, ok := input.tts.?; ok do bridge_voice_debug_text(entry, {type = "debug.tts", stage = "provider", language = input.language}, tts.config.name)
	}
	for !sync.atomic_load(&entry.stop) {
		free_all(context.temp_allocator)
		raw := bridge_voice_pop(entry)
		if raw != "" {
			frame: c.Voice_Live_Frame
			if json.unmarshal_string(raw, &frame, allocator = context.temp_allocator) == nil do bridge_voice_apply(entry, frame)
			delete(raw)
		}
		bridge_voice_stt_poll(entry)
		bridge_voice_tts_poll(entry)
		if raw == "" do time.sleep(10*time.Millisecond if entry.stt.connected || entry.jobs[0] != nil else 30*time.Millisecond)
	}
}

bridge_voice_apply :: proc(entry: ^Bridge_Voice_Attachment, frame: c.Voice_Live_Frame) {
	if frame.stream == "up" {
		if !entry.collecting do return
		audio, decode_err := base64.decode(frame.data_b64, allocator = context.temp_allocator)
		if decode_err != nil || len(audio) == 0 || len(audio) > c.VOICE_AUDIO_BYTES do return
		if entry.stt.connected {
			if !speech.realtime_write(&entry.stt, audio) {
				bridge_voice_stt_error(entry, "voice_realtime_write_failed")
				bridge_voice_stt_reset(entry, true)
			}
			return
		}
		if len(audio) > BRIDGE_VOICE_AUDIO_CAP-len(entry.pcm_or_ogg) {
			bridge_voice_stt_error(entry, "voice_utterance_limit")
			bridge_voice_stt_reset(entry, true)
			return
		}
		append(&entry.pcm_or_ogg, ..audio)
		return
	}
	control, has := frame.control.?
	if !has do return
	switch control.type {
	case "speech.start": bridge_voice_stt_start(entry, control.utterance_id)
	case "speech.end":
		if entry.collecting && entry.utterance == control.utterance_id do bridge_voice_stt_finish(entry)
	case "speech.discard":
		if entry.utterance == control.utterance_id {
			if entry.file_stt != nil do speech.cancel(&entry.file_stt.cancel)
			bridge_voice_stt_reset(entry, true)
		}
	case "tts.text": bridge_voice_tts_text(entry, control)
	case "tts.cancel": bridge_voice_tts_cancel(entry, control.turn_id, control.turn_seq)
	}
}

bridge_voice_stt_reset :: proc(entry: ^Bridge_Voice_Attachment, close: bool) {
	entry.collecting, entry.waiting = false, false
	if entry.snapshot_stt != nil do speech.cancel(&entry.snapshot_stt.cancel)
	entry.snapshot_bytes = 0
	if entry.debug_report && entry.debug_stt_start != {} {
		_ = bridge_voice_debug_control(entry, {type = "debug.stt", stage = "realtime_end", utterance_id = entry.utterance,
			debug_ms = bridge_voice_debug_elapsed(entry.debug_stt_start)})
		entry.debug_stt_start = {}
	}
	if entry.utterance != "" do bridge_voice_required_control(entry, {type = "speech.ready",
		utterance_id = entry.utterance, error = "voice_stt_failed" if entry.stt_failed else ""})
	entry.stt_failed = false
	delete(entry.utterance)
	entry.utterance = ""
	delete(entry.pcm_or_ogg)
	entry.pcm_or_ogg = nil
	if close do speech.realtime_close(&entry.stt)
}

bridge_voice_stt_start :: proc(entry: ^Bridge_Voice_Attachment, id: string) {
	command, has := entry.stt_command.?
	if !has || entry.collecting || entry.waiting || entry.file_stt != nil {
		bridge_voice_required_control(entry, {type = "speech.ready", utterance_id = id, error = "voice_stt_busy"})
		return
	}
	entry.utterance = strings.clone(id)
	if entry.debug_report && c.voice_realtime_stt_protocol(command.config.protocol) {
		entry.debug_stt_start, entry.debug_stt_first_frame, entry.debug_stt_first_result = time.tick_now(), false, false
		_ = bridge_voice_debug_control(entry, {type = "debug.stt", stage = "realtime_start", utterance_id = id})
	}
	if c.voice_realtime_stt_protocol(command.config.protocol) && !entry.stt.connected {
		p, err := bridge_voice_provider(command)
		if err != "" { bridge_voice_stt_error(entry, err); bridge_voice_stt_reset(entry, true); return }
		if !bridge_voice_required_control(entry, {type = "meter.stt"}) {
			bridge_voice_stt_reset(entry, true)
			return
		}
		if open_err := speech.realtime_open(&entry.stt, p, {language = entry.language.pinned, cancel = &entry.stop}); open_err != "" {
			bridge_voice_stt_error(entry, string(open_err))
			bridge_voice_stt_reset(entry, true)
			return
		}
	}
	entry.collecting = true
	entry.speech_started, entry.last_speech = time.tick_now(), time.tick_now()
}

bridge_voice_wav :: proc(pcm: []byte) -> []byte {
	if len(pcm) == 0 || len(pcm)%2 != 0 do return nil
	data := make([]byte, 44+len(pcm), context.temp_allocator)
	copy(data, "RIFF")
	copy(data[8:], "WAVEfmt ")
	copy(data[36:], "data")
	put :: proc(data: []byte, at, value: int) {
		for i in 0..<4 do data[at+i] = byte(value >> u32(8*i))
	}
	put(data, 4, len(data)-8)
	put(data, 16, 16)
	put(data, 20, 1 | (1<<16))
	put(data, 24, 24000)
	put(data, 28, 48000)
	put(data, 32, 2 | (16<<16))
	put(data, 40, len(pcm))
	copy(data[44:], pcm)
	return data
}

bridge_voice_final :: proc(entry: ^Bridge_Voice_Attachment, text, language: string) {
	if strings.trim_space(text) == "" do return
	previous := entry.language.locked
	language := speech.language_observe(&entry.language, language, time.tick_since(entry.speech_started))
	if previous == "" && entry.language.locked != "" do entry.language.locked = strings.clone(entry.language.locked)
	if len(text) > BRIDGE_VOICE_TRANSCRIPT_CAP {
		bridge_voice_stt_error(entry, "voice_transcript_limit")
		return
	}
	bridge_voice_required_control(entry, {type = "transcript.final",
		utterance_id = entry.utterance, text = text, language = language, final = true})
}

bridge_voice_stt_finish :: proc(entry: ^Bridge_Voice_Attachment) {
	entry.collecting = false
	// Do not join the advisory job here. Final STT can queue independently
	// while cancellation releases any engine slot held by the snapshot.
	if entry.snapshot_stt != nil do speech.cancel(&entry.snapshot_stt.cancel)
	if entry.stt.connected {
		entry.waiting = speech.realtime_commit(&entry.stt)
		if !entry.waiting { bridge_voice_stt_error(entry, "voice_realtime_commit_failed"); bridge_voice_stt_reset(entry, true) }
		entry.last_speech = time.tick_now()
		return
	}
	if len(entry.pcm_or_ogg) == 0 {
		bridge_voice_stt_reset(entry, false)
		return
	}
	job := new(Bridge_Voice_File_STT)
	job.attachment, job.clip = entry, entry.pcm_or_ogg
	job.pcm = entry.codec == "pcm16"
	job.language = strings.clone(speech.stt_language(entry.language.locked, entry.language.pinned))
	entry.pcm_or_ogg = nil
	bridge_voice_debug_stt_job(entry, job)
	job.worker = thread.create_and_start_with_data(job, bridge_voice_file_worker)
	if job.worker == nil {
		bridge_voice_file_free(job)
		bridge_voice_stt_error(entry, "voice_stt_worker_unavailable")
		bridge_voice_stt_reset(entry, false)
		return
	}
	entry.file_stt = job
}

bridge_voice_file_worker :: proc(data: rawptr) {
	job := (^Bridge_Voice_File_STT)(data)
	defer sync.atomic_store(&job.done, true)
	entry := job.attachment
	cmd, has := entry.stt_command.?
	if !has do return
	clip := job.clip[:]
	evidence := bridge_voice_file_evidence(clip, job.pcm)
	if evidence == .Silent {
		// Treat filtered audio like a successful empty decode, including clearing
		// an advisory caption. No engine slot or billing event is needed.
		job.recognized = true
		return
	}
	if job.pcm do clip = bridge_voice_wav(clip)
	if len(clip) == 0 do return
	if job.advisory {
		if !speech.queue_try_acquire(&bridge_speech_queue, &job.cancel) do return
	} else {
		qerr := speech.queue_acquire(&bridge_speech_queue, .Live_Call, &job.cancel, 5*time.Second)
		if qerr != "" { job.err = strings.clone(string(qerr)); return }
	}
	defer speech.queue_release(&bridge_speech_queue)
	p, err := bridge_voice_provider(cmd)
	if err != "" { job.err = strings.clone(err); return }
	if job.advisory {
		p.config.connect_timeout_ms = min(p.config.connect_timeout_ms, BRIDGE_VOICE_SNAPSHOT_TIMEOUT_MS)
		p.config.request_timeout_ms = min(p.config.request_timeout_ms, BRIDGE_VOICE_SNAPSHOT_TIMEOUT_MS)
	}
	if sync.atomic_load(&job.cancel) do return
	meter := c.Voice_Live_Control{type = "meter.stt"}
	if job.advisory {
		if !bridge_voice_control(entry, meter) do return
	} else {
		// A final is not an expendable preview. Clear space from PCM when
		// needed so metering cannot silently skip the user's transcription.
		if !bridge_voice_required_control(entry, meter) do return
	}
	first_byte_ms: f64
	debug_start: time.Tick
	debug_id: string
	debug_stage := ""
	if entry.debug_report {
		debug_id = fmt.tprintf("%d", job.debug_id)
		debug_stage = "snapshot" if job.advisory else "final"
		debug_start = time.tick_now()
		_ = bridge_voice_debug_control(entry, {type = "debug.stt", stage = "batch_start", utterance_id = job.debug_utterance,
			segment_id = debug_id, language = job.language, codec = debug_stage})
	}
	result, _, stt_err := speech.transcribe(p, clip, {language = job.language,
		detect_language = true, whisper_confidence = true, cancel = &job.cancel}, max_seconds = 60,
		http_status = &job.http_status, first_byte_ms = &first_byte_ms if entry.debug_report else nil)
	if entry.debug_report {
		if first_byte_ms > 0 do _ = bridge_voice_debug_control(entry, {type = "debug.stt", stage = "batch_first_byte", utterance_id = job.debug_utterance,
			segment_id = debug_id, debug_ms = first_byte_ms})
		_ = bridge_voice_debug_control(entry, {type = "debug.stt", stage = "batch_end", utterance_id = job.debug_utterance,
			segment_id = debug_id, debug_ms = bridge_voice_debug_elapsed(debug_start)})
	}
	if stt_err != "" { job.err = strings.clone(string(stt_err)); return }
	job.recognized = true
	filtered := bridge_voice_filter_transcript(result, evidence)
	oversized := job.advisory && len(result.text) > BRIDGE_VOICE_TRANSCRIPT_CAP
	if entry.debug_report && len(result.text) <= BRIDGE_VOICE_TRANSCRIPT_CAP {
		bridge_voice_debug_text(entry, {type = "debug.stt", stage = "batch_result_filtered" if filtered else "batch_result",
			utterance_id = job.debug_utterance, segment_id = debug_id, language = result.language}, result.text)
	}
	if filtered || oversized do return
	job.text, job.detected = strings.clone(result.text), strings.clone(result.language)
}

bridge_voice_file_free :: proc(job: ^Bridge_Voice_File_STT) {
	delete(job.clip)
	delete(job.debug_utterance)
	delete(job.language)
	delete(job.text)
	delete(job.detected)
	delete(job.err)
	free(job)
}

bridge_voice_file_destroy :: proc(slot: ^^Bridge_Voice_File_STT) {
	job := slot^
	if job == nil do return
	speech.cancel(&job.cancel)
	thread.join(job.worker)
	thread.destroy(job.worker)
	bridge_voice_file_free(job)
	slot^ = nil
}

bridge_voice_snapshot_poll :: proc(entry: ^Bridge_Voice_Attachment) {
	if job := entry.snapshot_stt; job != nil {
		if !sync.atomic_load(&job.done) do return
		if entry.collecting && !sync.atomic_load(&job.cancel) && job.err != "" {
			bridge_voice_log_error(entry.id, entry.stt_command, "stt_snapshot", bridge_voice_stt_code(job.err), job.err, job.http_status)
		}
		if entry.collecting && !sync.atomic_load(&job.cancel) && job.recognized {
			// A completed blank or oversized hypothesis replaces the old
			// preview with nothing. Skipped or failed requests do not.
			text := job.text if strings.trim_space(job.text) != "" else ""
			// Only an Auto request with a valid language code can establish a
			// lock. The duration comes from the copied PCM, not wall time.
			if text != "" && job.language == "" && bridge_voice_snapshot_language_valid(job.detected) {
				previous := entry.language.locked
				recognized := time.Duration(len(job.clip))*time.Second / BRIDGE_VOICE_PCM_BYTES_PER_SECOND
				_ = speech.language_observe(&entry.language, job.detected, recognized)
				if previous == "" && entry.language.locked != "" do entry.language.locked = strings.clone(entry.language.locked)
			}
			_ = bridge_voice_control(entry, {type = "transcript.partial", stage = "snapshot",
				utterance_id = entry.utterance, text = text})
		}
		bridge_voice_file_destroy(&entry.snapshot_stt)
	}
	cmd, has := entry.stt_command.?
	if !entry.collecting || !has || entry.codec != "pcm16" || !c.voice_batch_stt_protocol(cmd.config.protocol) do return
	language := speech.stt_language(speech.stt_language(entry.language.locked, entry.language.pinned), cmd.config.language)
	step := BRIDGE_VOICE_SNAPSHOT_AUTO_STEP if language == "" else BRIDGE_VOICE_SNAPSHOT_STEP
	if len(entry.pcm_or_ogg)-entry.snapshot_bytes < step || len(entry.pcm_or_ogg)%2 != 0 do return
	entry.snapshot_bytes = len(entry.pcm_or_ogg)
	job := new(Bridge_Voice_File_STT)
	job.attachment, job.pcm, job.advisory = entry, true, true
	job.language = strings.clone(language)
	append(&job.clip, ..entry.pcm_or_ogg[:])
	bridge_voice_debug_stt_job(entry, job)
	job.worker = thread.create_and_start_with_data(job, bridge_voice_file_worker)
	if job.worker == nil { bridge_voice_file_free(job); return }
	entry.snapshot_stt = job
}

bridge_voice_snapshot_language_valid :: proc(code: string) -> bool {
	if len(code) != 2 && len(code) != 3 do return false
	for ch in code do if ch < 'a' || ch > 'z' do return false
	return true
}

bridge_voice_stt_poll :: proc(entry: ^Bridge_Voice_Attachment) {
	if job := entry.file_stt; job != nil && sync.atomic_load(&job.done) {
		if !sync.atomic_load(&job.cancel) {
			if job.err != "" {
				bridge_voice_stt_error(entry, job.err, job.http_status)
			} else {
				bridge_voice_final(entry, job.text, job.detected)
			}
		}
		bridge_voice_file_destroy(&entry.file_stt)
		bridge_voice_stt_reset(entry, false)
	}
	if entry.collecting && time.tick_since(entry.speech_started) >= 60*time.Second {
		bridge_voice_stt_error(entry, "voice_utterance_limit")
		bridge_voice_stt_reset(entry, true)
	}
	bridge_voice_snapshot_poll(entry)
	if !entry.stt.connected do return
	if !entry.collecting && time.tick_since(entry.last_speech) >= 20*time.Second {
		if entry.waiting do bridge_voice_stt_error(entry, "voice_realtime_timeout")
		bridge_voice_stt_reset(entry, true)
		return
	}
	for _ in 0..<8 {
		received_text: bool
		ev, more := speech.realtime_poll(&entry.stt, &received_text if entry.debug_report && !entry.debug_stt_first_frame else nil)
		if received_text && entry.debug_stt_start != {} {
			entry.debug_stt_first_frame = true
			_ = bridge_voice_debug_control(entry, {type = "debug.stt", stage = "realtime_first_frame", utterance_id = entry.utterance,
				debug_ms = bridge_voice_debug_elapsed(entry.debug_stt_start)})
		}
		if entry.debug_report && entry.debug_stt_start != {} && !entry.debug_stt_first_result &&
			(ev.text != "" || ev.final || ev.replacement || ev.error != "") {
			entry.debug_stt_first_result = true
			_ = bridge_voice_debug_control(entry, {type = "debug.stt", stage = "realtime_first_result", utterance_id = entry.utterance,
				debug_ms = bridge_voice_debug_elapsed(entry.debug_stt_start)})
		}
		if ev.error != "" {
			bridge_voice_stt_error(entry, string(ev.error))
			bridge_voice_stt_reset(entry, true)
			break
		}
		if ev.final && entry.waiting {
			bridge_voice_final(entry, ev.text, "")
			bridge_voice_stt_reset(entry, speech.realtime_close_after_turn(&entry.stt))
			if !entry.stt.connected do break
		} else if !ev.final && (ev.text != "" || ev.replacement) && entry.utterance != "" && len(ev.text) <= BRIDGE_VOICE_TRANSCRIPT_CAP {
			_ = bridge_voice_control(entry, {type = "transcript.partial", stage = "replacement" if ev.replacement else "",
				utterance_id = entry.utterance, text = ev.text})
		}
		if !more do break
	}
}

bridge_voice_group :: proc(entry: ^Bridge_Voice_Attachment, text: string) {
	if text == "" do return
	if len(entry.groups) >= 32 {
		bridge_voice_tts_error(entry, "voice_tts_queue_full")
		bridge_voice_tts_cancel(entry, entry.turn, entry.turn_seq)
		return
	}
	append(&entry.groups, strings.clone(text))
}

bridge_voice_tts_text :: proc(entry: ^Bridge_Voice_Attachment, message: c.Voice_Live_Control) {
	if _, has := entry.tts_command.?; !has || !bridge_voice_tts_select(entry, message.turn_id, message.turn_seq) ||
		entry.turn_cancelled {
		return
	}
	markdown := strings.concatenate({entry.markdown_tail, message.text}, context.temp_allocator)
	if len(markdown) > 16*1024 {
		bridge_voice_tts_error(entry, "voice_tts_text_limit")
		bridge_voice_tts_cancel(entry, entry.turn, entry.turn_seq)
		return
	}
	complete, pending := markdown, ""
	if !message.final {
		cut := strings.last_index_byte(markdown, '\n')+1
		line := markdown[cut:]
		// At top level, plain prose with a complete sentence can stream
		// before the newline. Hold all ambiguous Markdown tokens intact.
		if entry.filter.fence == 0 && entry.filter.container_count == 0 && cut == 0 &&
			len(line) > 0 && ((line[0] >= 'A' && line[0] <= 'Z') || (line[0] >= 'a' && line[0] <= 'z') || line[0] >= 128) &&
			!strings.contains_any(line, "`~[") {
			sentence, _ := speech.next_sentence(line)
			if sentence != "" do cut = len(sentence)
		}
		complete, pending = markdown[:cut], markdown[cut:]
	}
	next_markdown := strings.clone(pending)
	delete(entry.markdown_tail)
	entry.markdown_tail = next_markdown
	filtered := speech.filter_lines(&entry.filter, complete)
	if entry.debug_report {
		entry.debug_filter_seq += 1
		filter_id := fmt.tprintf("%d", entry.debug_filter_seq)
		control := c.Voice_Live_Control{type = "debug.tts", stage = "filter_before", turn_id = entry.turn,
			turn_seq = entry.turn_seq, segment_id = filter_id, final = message.final}
		bridge_voice_debug_text(entry, control, complete)
		control.stage = "filter_after"
		bridge_voice_debug_text(entry, control, filtered)
	}
	separator := " " if entry.tail != "" && filtered != "" else ""
	text := strings.concatenate({entry.tail, separator, filtered}, context.temp_allocator)
	if len(text) > 16*1024 {
		bridge_voice_tts_error(entry, "voice_tts_text_limit")
		bridge_voice_tts_cancel(entry, entry.turn, entry.turn_seq)
		return
	}
	now := time.tick_since(entry.start_tick)
	for text != "" {
		sentence, rest := speech.next_sentence(text, message.final)
		text = rest
		if sentence == "" do break
		previous := entry.grouper.pending
		groups := speech.group_push(&entry.grouper, sentence, now)
		entry.grouper.pending = strings.clone(entry.grouper.pending)
		if len(groups) > 32-len(entry.groups) {
			delete(previous)
			bridge_voice_tts_error(entry, "voice_tts_queue_full")
			bridge_voice_tts_cancel(entry, entry.turn, entry.turn_seq)
			return
		}
		for group in groups do bridge_voice_group(entry, group)
		delete(previous)
	}
	new_tail := strings.clone(text)
	delete(entry.tail)
	entry.tail = new_tail
	if message.final {
		bridge_voice_tts_flush(entry, now, true)
		entry.turn_final = !entry.turn_cancelled
	}
}

bridge_voice_tts_flush :: proc(entry: ^Bridge_Voice_Attachment, now: time.Duration, final: bool) {
	if flushed := speech.group_flush_due(&entry.grouper, now, final); flushed != "" {
		bridge_voice_group(entry, flushed)
		delete(flushed)
	}
}

// The client assigns a monotonic ordinal to each turn on this attachment.
// A watermark is enough to reject late text, even after thousands of turns.
bridge_voice_tts_select :: proc(entry: ^Bridge_Voice_Attachment, turn: string, seq: u64) -> bool {
	if turn == "" || seq == 0 || seq < entry.turn_seq do return false
	if seq == entry.turn_seq do return turn == entry.turn
	if entry.turn_seq != 0 && !entry.turn_cancelled do bridge_voice_tts_clear(entry)
	next := strings.clone(turn)
	delete(entry.turn)
	entry.turn, entry.turn_seq, entry.turn_cancelled, entry.turn_final = next, seq, false, false
	return true
}

bridge_voice_tts_cancel :: proc(entry: ^Bridge_Voice_Attachment, turn: string, seq: u64) {
	if !bridge_voice_tts_select(entry, turn, seq) || entry.turn_cancelled do return
	bridge_voice_tts_clear(entry)
}

bridge_voice_tts_clear :: proc(entry: ^Bridge_Voice_Attachment) {
	entry.turn_cancelled, entry.turn_final = true, false
	for job in entry.jobs do if job != nil && job.turn_seq == entry.turn_seq do speech.cancel(&job.cancel)
	for group in entry.groups do delete(group)
	clear(&entry.groups)
	delete(entry.tail)
	entry.tail = ""
	delete(entry.markdown_tail)
	entry.markdown_tail = ""
	delete(entry.grouper.pending)
	entry.grouper = {}
	entry.filter = {}
}

bridge_voice_tts_free_job :: proc(job: ^Bridge_Voice_TTS) {
	delete(job.text)
	delete(job.segment_id)
	delete(job.turn)
	delete(string(job.error), runtime.heap_allocator())
	delete(job.audio)
	free(job)
}

bridge_voice_tts_destroy :: proc(entry: ^Bridge_Voice_Attachment) {
	for job in entry.jobs do if job != nil do speech.cancel(&job.cancel)
	for job in entry.jobs {
		if job == nil do continue
		thread.join(job.worker)
		thread.destroy(job.worker)
		bridge_voice_tts_free_job(job)
	}
	for group in entry.groups do delete(group)
	delete(entry.groups)
	delete(entry.turn)
	delete(entry.tail)
	delete(entry.markdown_tail)
	delete(entry.grouper.pending)
}

bridge_voice_tts_poll :: proc(entry: ^Bridge_Voice_Attachment) {
	bridge_voice_tts_flush(entry, time.tick_since(entry.start_tick), false)
	if job := entry.jobs[0]; job != nil {
		sync.mutex_lock(&job.mu)
		cancelled := sync.atomic_load(&job.cancel)
		done, err := job.done, job.error
		if !cancelled && len(job.audio) != 0 {
			if !job.started {
				job.started = bridge_voice_control(entry, {type = "tts.segment", turn_id = job.turn, turn_seq = job.turn_seq, segment_id = job.segment_id, text = job.text})
			}
			if job.started {
				n := min(len(job.audio), c.VOICE_AUDIO_BYTES)
				bytes := base64.encode(job.audio[:n], allocator = context.temp_allocator)
				if bridge_voice_emit(entry, {stream = "down", turn_id = job.turn, turn_seq = job.turn_seq, seq = entry.seq, data_b64 = string(bytes)}) {
					entry.seq += 1
					copy(job.audio[:], job.audio[n:])
					resize(&job.audio, len(job.audio)-n)
				}
			}
		}
		ready := done && (len(job.audio) == 0 || cancelled)
		sync.mutex_unlock(&job.mu)
		if ready {
			if !cancelled {
				if err != "" && !job.error_reported {
					if !bridge_voice_tts_error(entry, string(err), retry = true) do return
					job.error_reported = true
				}
				if job.started && !bridge_voice_control(entry, {type = "tts.segment.end", turn_id = job.turn, turn_seq = job.turn_seq, segment_id = job.segment_id, text = job.text}) do return
			}
			thread.join(job.worker)
			thread.destroy(job.worker)
			bridge_voice_tts_free_job(job)
			entry.jobs[0], entry.jobs[1] = entry.jobs[1], nil
		}
	}
	for i in 0..<len(entry.jobs) {
		if entry.jobs[i] != nil || len(entry.groups) == 0 do continue
		cmd, _ := entry.tts_command.?
		job := new(Bridge_Voice_TTS)
		job.attachment = entry
		job.text = entry.groups[0]
		ordered_remove(&entry.groups, 0)
		job.turn = strings.clone(entry.turn)
		job.turn_seq = entry.turn_seq
		job.segment_id = fmt.aprintf("%s_%d", entry.turn, entry.next_segment)
		entry.next_segment += 1
		job.voice = speech.language_voice(entry.voice_by_language, speech.stt_language(entry.language.locked, entry.language.pinned), cmd.config.voice)
		job.worker = thread.create_and_start_with_data(job, bridge_voice_tts_worker)
		if job.worker == nil {
			bridge_voice_tts_free_job(job)
			bridge_voice_tts_error(entry, "voice_tts_worker_unavailable")
			return
		}
		entry.jobs[i] = job
	}
	if entry.turn_final && entry.jobs[0] == nil && entry.jobs[1] == nil && len(entry.groups) == 0 {
		// Like the segment markers, retry on the next poll if the outbound
		// writer has not drained the last audio yet. Keep the marker ordered.
		if bridge_voice_control(entry, {type = "tts.turn.end", turn_id = entry.turn, turn_seq = entry.turn_seq}) {
			entry.turn_final = false
		}
	}
}

Bridge_Voice_TTS_Meter_Result :: enum { Admitted, Retry, Stopped }

// The worker serializes once before its retry loop. Failed admissions do
// not allocate, and the shared queue owns a copy only on successful admission.
bridge_voice_tts_try_meter :: proc(job: ^Bridge_Voice_TTS, wire: string) -> Bridge_Voice_TTS_Meter_Result {
	entry := job.attachment
	sync.mutex_guard(&bridge_voice_mu)
	if sync.atomic_load(&job.cancel) || sync.atomic_load(&entry.stop) do return .Stopped
	return .Admitted if bridge_voice_enqueue_locked(entry, wire, .Control) else .Retry
}

bridge_voice_tts_worker :: proc(data: rawptr) {
	job := (^Bridge_Voice_TTS)(data)
	err: speech.Speech_Error
	defer {
		sync.mutex_guard(&job.mu)
		// The speech adapter can return an error backed by the worker temp arena.
		job.error, job.done = speech.Speech_Error(strings.clone(string(err), runtime.heap_allocator())), true
	}
	entry := job.attachment
	cmd, _ := entry.tts_command.?
	p, resolve_err := bridge_voice_provider(cmd)
	if resolve_err != "" { err = speech.Speech_Error(resolve_err); return }
	// Count the request before starting it, but let the runtime writer
	// drain a full outbox instead of abandoning synthesis for that segment.
	meter := bridge_voice_encode(entry, {control = c.Voice_Live_Control{type = "meter.tts"}})
	if meter == "" { err = "voice_tts_failed"; return }
	for result := bridge_voice_tts_try_meter(job, meter); result != .Admitted; result = bridge_voice_tts_try_meter(job, meter) {
		if result == .Stopped do return
		time.sleep(5*time.Millisecond)
	}
	if entry.debug_report {
		job.debug_start = time.tick_now()
		_ = bridge_voice_debug_control(entry, {type = "debug.tts", stage = "request_start",
			turn_id = job.turn, turn_seq = job.turn_seq, segment_id = job.segment_id})
	}
	first_byte_ms: f64
	defer if entry.debug_report {
		if first_byte_ms > 0 do _ = bridge_voice_debug_control(entry, {type = "debug.tts", stage = "request_first_byte",
			turn_id = job.turn, turn_seq = job.turn_seq, segment_id = job.segment_id, debug_ms = first_byte_ms})
		_ = bridge_voice_debug_control(entry, {type = "debug.tts", stage = "request_end", turn_id = job.turn,
			turn_seq = job.turn_seq, segment_id = job.segment_id, debug_ms = bridge_voice_debug_elapsed(job.debug_start)})
	}
	observe_text :: proc(opaque: rawptr, text: string) {
		j := (^Bridge_Voice_TTS)(opaque)
		bridge_voice_debug_text(j.attachment, {type = "debug.tts", stage = "request_text",
			turn_id = j.turn, turn_seq = j.turn_seq, segment_id = j.segment_id}, text)
	}
	_, _, err = speech.speak(p, job.text, {voice = job.voice, cancel = &job.cancel},
		consume = proc(opaque: rawptr, bytes: []byte) -> bool {
			j := (^Bridge_Voice_TTS)(opaque)
			if j.attachment.debug_report && !j.debug_first && len(bytes) > 0 {
				j.debug_first = true
				_ = bridge_voice_debug_control(j.attachment, {type = "debug.tts", stage = "request_first_audio",
					turn_id = j.turn, turn_seq = j.turn_seq, segment_id = j.segment_id,
					debug_ms = bridge_voice_debug_elapsed(j.debug_start)})
			}
			for !sync.atomic_load(&j.cancel) && !sync.atomic_load(&j.attachment.stop) {
				{
					sync.mutex_guard(&j.mu)
					if len(bytes) > BRIDGE_VOICE_TTS_CAP do return false
					if len(bytes) <= BRIDGE_VOICE_TTS_CAP-len(j.audio) {
						append(&j.audio, ..bytes)
						return true
					}
				}
				time.sleep(5*time.Millisecond)
			}
			return false
		}, userdata = job, first_byte_ms = &first_byte_ms if entry.debug_report else nil,
		observe_text = observe_text if entry.debug_report else nil)
}
