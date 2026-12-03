package main

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"
import c "odin_test:contracts"
import speech "odin_test:lib/speech"
import fake "odin_test:lib/speech/testengine"

@(test)
voice_bridge_barge_in_cancels_live_and_prefetch_and_fences_late_text :: proc(t: ^testing.T) {
	// These are the exact flags passed into the provider's streamed HTTP
	// transfers. Both workers may already have filled buffers at barge-in.
	active := Bridge_Voice_TTS{turn = "turn-a", turn_seq = 1}
	prefetch := Bridge_Voice_TTS{turn = "turn-a", turn_seq = 1}
	entry := Bridge_Voice_Attachment{turn = strings.clone("turn-a"), turn_seq = 1, tail = strings.clone("partial"),
		jobs = {&active, &prefetch}, tts_command = c.Voice_Test_Command{}}
	append(&entry.groups, strings.clone("pending group"))
	bridge_voice_tts_cancel(&entry, "unrelated", 1)
	testing.expect(t, !sync.atomic_load(&active.cancel) && !sync.atomic_load(&prefetch.cancel))
	testing.expect_value(t, len(entry.groups), 1)
	bridge_voice_tts_cancel(&entry, "turn-a", 1)
	testing.expect(t, sync.atomic_load(&active.cancel) && sync.atomic_load(&prefetch.cancel))
	testing.expect_value(t, len(entry.groups), 0)
	testing.expect_value(t, entry.tail, "")
	bridge_voice_tts_text(&entry, {turn_id = "turn-a", turn_seq = 1, text = "Must stay cancelled.", final = true})
	testing.expect_value(t, len(entry.groups), 0)
	entry.jobs = {}
	bridge_voice_tts_destroy(&entry)
}

@(test)
voice_bridge_codec_keeps_realtime_pcm_and_wraps_local_file_bytes :: proc(t: ^testing.T) {
	cmd := c.Voice_Test_Command{}
	cmd.config.location.kind = "url"
	cmd.config.protocol = c.VOICE_STT_ELEVENLABS_REALTIME
	testing.expect_value(t, bridge_voice_codec(cmd, true), "pcm16")
	cmd.config.protocol = c.VOICE_STT_DEEPGRAM
	testing.expect_value(t, bridge_voice_codec(cmd, true), "pcm16")
	cmd.config.protocol = "openai-realtime-transcription"
	testing.expect_value(t, bridge_voice_codec(cmd, true), "pcm16")
	cmd.config.protocol = "openai-transcriptions"
	testing.expect_value(t, bridge_voice_codec(cmd), "pcm16")
	testing.expect_value(t, bridge_voice_codec(cmd, true), "ogg-opus")
	cmd.config.location.kind = "app"
	testing.expect_value(t, bridge_voice_codec(cmd, true), "pcm16")
	pcm: [48000]byte
	format, seconds := speech.audio_info(bridge_voice_wav(pcm[:]))
	testing.expect_value(t, format, speech.Audio_Format.WAV)
	testing.expect_value(t, seconds, 1.0)
}

@(test)
voice_bridge_streaming_text_keeps_split_code_private :: proc(t: ^testing.T) {
	entry := Bridge_Voice_Attachment{tts_command = c.Voice_Test_Command{}}
	defer bridge_voice_tts_destroy(&entry)
	bridge_voice_tts_text(&entry, {turn_id = "turn-a", turn_seq = 1, text = "A short answer. "})
	testing.expect_value(t, len(entry.groups), 1)
	testing.expect_value(t, entry.groups[0], "A short answer.")
	bridge_voice_tts_text(&entry, {turn_id = "turn-a", turn_seq = 1, text = "\n``"})
	bridge_voice_tts_text(&entry, {turn_id = "turn-a", turn_seq = 1, text = "`odin\nprivate.call()\n``"})
	bridge_voice_tts_text(&entry, {turn_id = "turn-a", turn_seq = 1, text = "`\nSafe again.", final = true})
	testing.expect_value(t, len(entry.groups), 2)
	testing.expect_value(t, entry.groups[1], "Safe again.")
}

@(test)
voice_bridge_streaming_reply_preserves_every_sentence_across_paragraphs :: proc(t: ^testing.T) {
	first :: "Text to speech is much more expensive."
	paragraph :: first + " ElevenLabs charges it per character, so a minute of spoken reply costs roughly 5 to 15 cents depending on your plan. Speech to text is charged per minute of audio, at about half a cent to a cent and a half per minute. Prices change, so those are rough figures."
	second :: "Long agent replies being read aloud are probably what's using up your credits."
	reply := paragraph + "\n\n" + second
	for chunk_size in 1..=len(reply) {
		entry := Bridge_Voice_Attachment{tts_command = c.Voice_Test_Command{}, start_tick = time.tick_now()}
		defer bridge_voice_tts_destroy(&entry)
		for start := 0; start < len(reply); start += chunk_size {
			end := min(start+chunk_size, len(reply))
			bridge_voice_tts_text(&entry, {turn_id = "reply", turn_seq = 1, text = reply[start:end], final = end == len(reply)})
		}
		got := strings.join(entry.groups[:], " ", context.temp_allocator)
		testing.expect(t, got == paragraph + " " + second, fmt.tprintf("chunk size %d: %q", chunk_size, got))
	}
}

@(test)
voice_bridge_remembers_stale_cancellations_across_long_calls :: proc(t: ^testing.T) {
	entry := Bridge_Voice_Attachment{tts_command = c.Voice_Test_Command{}}
	defer bridge_voice_tts_destroy(&entry)
	bridge_voice_tts_cancel(&entry, "cancelled", 1)
	for seq in 2..=260 {
		id := fmt.tprintf("turn-%d", seq)
		bridge_voice_tts_text(&entry, {turn_id = id, turn_seq = u64(seq), text = "Keep speaking.", final = true})
		if !testing.expect_value(t, len(entry.groups), 1) do return
		// Stand in for playback consuming the completed group.
		delete(entry.groups[0])
		clear(&entry.groups)
	}
	bridge_voice_tts_text(&entry, {turn_id = "cancelled", turn_seq = 1, text = "Very late text.", final = true})
	testing.expect_value(t, len(entry.groups), 0)
	testing.expect(t, !sync.atomic_load(&entry.stop))
}

@(test)
voice_bridge_capacity_returns_an_attachment_scoped_refusal :: proc(t: ^testing.T) {
	testing.expect_value(t, bridge_voice_open_refusal("other", BRIDGE_VOICE_CALLS_CAP-1, 1024), "")
	got := bridge_voice_open_refusal("call_42", BRIDGE_VOICE_CALLS_CAP, 1024)
	testing.expect(t, strings.contains(got, `"type":"voice_close"`) &&
		strings.contains(got, `"session_id":"call_42"`) && strings.contains(got, `"error":"voice_bridge_capacity"`), got)
}

@(test)
voice_bridge_file_completion_preserves_final_or_reports_backpressure :: proc(t: ^testing.T) {
	text := strings.repeat("transcribed words ", 100, context.temp_allocator)
	for congested in ([]bool{false, true}) {
		entry := Bridge_Voice_Attachment{id = "attachment", utterance = strings.clone("utterance")}
		defer {
			bridge_voice_file_destroy(&entry.file_stt)
			delete(entry.utterance)
			clear_voice_outbound(&entry)
			delete(entry.outbound)
		}
		if congested {
			// Leave exactly enough room for normal readiness, but not for
			// transcript.final. This was the silent-loss boundary.
			testing.expect(t, bridge_voice_control(&entry, {type = "speech.ready", utterance_id = entry.utterance}))
			free_bytes := entry.out_bytes
			clear_voice_outbound(&entry)
			filled := strings.repeat("x", BRIDGE_VOICE_QUEUE_CAP-free_bytes)
			append(&entry.outbound, Bridge_Voice_Outbound{wire = filled})
			entry.out_bytes = len(filled)
		}
		job := new(Bridge_Voice_File_STT)
		job.text = strings.clone(text)
		job.worker = thread.create_and_start_with_data(nil, proc(_: rawptr) {})
		if !testing.expect(t, job.worker != nil) {
			bridge_voice_file_free(job)
			return
		}
		entry.file_stt = job
		sync.atomic_store(&job.done, true)
		bridge_voice_stt_poll(&entry)

		testing.expect(t, entry.file_stt == nil && entry.utterance == "", "always release completed utterance state")
		if congested {
			testing.expect(t, sync.atomic_load(&entry.stop), "do not report readiness after losing the final")
			if !testing.expect_value(t, len(entry.outbound), 1) do continue
			testing.expect(t, strings.contains(entry.outbound[0].wire, `"type":"voice_close"`) &&
				strings.contains(entry.outbound[0].wire, `"error":"voice_backpressure"`) &&
				!strings.contains(entry.outbound[0].wire, "speech.ready"))
		} else {
			if !testing.expect_value(t, len(entry.outbound), 2) do continue
			testing.expect(t, strings.contains(entry.outbound[0].wire, `"type":"transcript.final"`) &&
				strings.contains(entry.outbound[1].wire, `"type":"speech.ready"`), "queue final before readiness")
		}
	}
}

@(test)
voice_bridge_tts_turn_end_follows_existing_segment_markers :: proc(t: ^testing.T) {
	entry := Bridge_Voice_Attachment{id = "call", tts_command = c.Voice_Test_Command{}}
	defer {
		bridge_voice_tts_destroy(&entry)
		clear_voice_outbound(&entry)
		delete(entry.outbound)
	}
	// A finalized code-only reply has no synth job but must unlock the
	// browser queue just like a reply whose last audio has drained.
	bridge_voice_tts_text(&entry, {turn_id = "quiet", turn_seq = 1, text = "~~~odin\nprivate.call()\n~~~", final = true})
	bridge_voice_tts_poll(&entry)
	bridge_voice_tts_poll(&entry)
	if !testing.expect_value(t, len(entry.outbound), 1) do return
	testing.expect(t, strings.contains(entry.outbound[0].wire, `"type":"tts.turn.end"`) &&
		strings.contains(entry.outbound[0].wire, `"turn_id":"quiet"`) &&
		!strings.contains(entry.outbound[0].wire, "private.call"), entry.outbound[0].wire)
}

@(test)
voice_bridge_playback_transport_failure_emits_a_tts_error_and_finishes_the_turn :: proc(t: ^testing.T) {
	entry := Bridge_Voice_Attachment{id = "call", turn = strings.clone("reply"), turn_seq = 1,
		turn_final = true, tts_command = c.Voice_Test_Command{provider_id = "vp_tts_fixture"}}
	defer {
		bridge_voice_tts_destroy(&entry)
		clear_voice_outbound(&entry)
		delete(entry.outbound)
	}
	// Model a completed synthesis job whose HTTP connection failed before audio
	// arrived. Exercise the call relay, not just the error classification.
	job := new(Bridge_Voice_TTS)
	job.done = true
	// Match worker-owned error storage, which the relay frees on completion.
	job.error = speech.Speech_Error(strings.clone("connect failed", runtime.heap_allocator()))
	job.worker = thread.create_and_start_with_data(nil, proc(_: rawptr) {})
	if !testing.expect(t, job.worker != nil) {
		bridge_voice_tts_free_job(job)
		return
	}
	entry.jobs[0] = job
	bridge_voice_tts_poll(&entry)

	if !testing.expect_value(t, len(entry.outbound), 2) do return
	testing.expect(t, strings.contains(entry.outbound[0].wire, `"type":"error"`) &&
		strings.contains(entry.outbound[0].wire, `"error":"voice_tts_connection_failed"`) &&
		!strings.contains(entry.outbound[0].wire, "connect failed"))
	testing.expect(t, strings.contains(entry.outbound[1].wire, `"type":"tts.turn.end"`))
}

@(test)
voice_bridge_elevenlabs_tts_failure_emits_only_the_stable_code :: proc(t: ^testing.T) {
	entry := Bridge_Voice_Attachment{id = "call", tts_command = c.Voice_Test_Command{
		provider_id = "vp_tts_fixture", config = {protocol = "elevenlabs-stream-input"}}}
	defer {
		clear_voice_outbound(&entry)
		delete(entry.outbound)
	}
	bridge_voice_tts_error(&entry, "voice_elevenlabs_provider_error: private-provider-text")
	if !testing.expect_value(t, len(entry.outbound), 1) do return
	testing.expect(t, strings.contains(entry.outbound[0].wire, `"error":"voice_elevenlabs_provider_error"`) &&
		!strings.contains(entry.outbound[0].wire, "private-provider-text"))
}

@(test)
voice_bridge_rest_snapshots_lock_auto_and_do_not_replace_the_final :: proc(t: ^testing.T) {
	sync.mutex_guard(&bridge_test_config_mutex)
	// The attachment and its workers pass heap-owned strings across threads,
	// as in production. The test thread's tracking allocator cannot free
	// allocations independently made by these real worker threads.
	context.allocator = runtime.heap_allocator()
	entry := Bridge_Voice_Attachment{id = "caption_call", codec = "pcm16"}
	defer {
		bridge_voice_file_destroy(&entry.snapshot_stt)
		bridge_voice_file_destroy(&entry.file_stt)
		delete(entry.language.locked)
		delete(entry.utterance)
		delete(entry.pcm_or_ogg)
		clear_voice_outbound(&entry)
		delete(entry.outbound)
	}

	// No sleeps or shared files. The first engine returns a language code in
	// verbose JSON. Pinned snapshots and the final get distinct engines.
	detected, preview, final: fake.Engine
	if !testing.expect(t, fake.start(&detected, `{"text":"first preview","language":"hi"}`)) do return
	defer fake.destroy(&detected)
	if !testing.expect(t, fake.start(&preview, `{"text":"later preview"}`)) do return
	defer fake.destroy(&preview)
	if !testing.expect(t, fake.start(&final, `{"text":"independent final"}`)) do return
	defer fake.destroy(&final)
	command := c.Voice_Test_Command{config = {protocol = "openai-transcriptions", model = "fixture",
		base_path = "/v1", connect_timeout_ms = 1500, request_timeout_ms = 3000,
		location = {kind = "bridge", bridge_id = bridge_config.daemon_id, scheme = "http", host = "127.0.0.1", port = detected.port}}}
	entry.stt_command = command
	bridge_voice_stt_start(&entry, "utterance")
	resize(&entry.pcm_or_ogg, BRIDGE_VOICE_SNAPSHOT_AUTO_STEP-2)
	// The rest is VAD padding. Keep a short audible section in each snapshot.
	voice_test_pcm(entry.pcm_or_ogg[:BRIDGE_VOICE_PCM_BYTES_PER_SECOND/5], 700)
	bridge_voice_snapshot_poll(&entry)
	if !testing.expect(t, entry.snapshot_stt == nil, "no Auto request before 2.7 s of PCM") do return
	resize(&entry.pcm_or_ogg, BRIDGE_VOICE_SNAPSHOT_AUTO_STEP)
	bridge_voice_snapshot_poll(&entry)
	if !testing.expect(t, entry.snapshot_stt != nil) do return
	thread.join(entry.snapshot_stt.worker)
	fake.stop(&detected)
	bridge_voice_snapshot_poll(&entry)
	if !testing.expect_value(t, len(entry.outbound), 2) do return
	testing.expect(t, strings.contains(entry.outbound[1].wire, "first preview") &&
		strings.contains(entry.outbound[1].wire, `"type":"transcript.partial"`) &&
		strings.contains(entry.outbound[1].wire, `"stage":"snapshot"`))
	testing.expect(t, strings.contains(detected.request, "verbose_json") && !strings.contains(detected.request, `name="language"`))
	testing.expect_value(t, entry.language.locked, "hi")

	// A successful empty replacement must explicitly clear the visible draft.
	// Provider failures, in contrast, must not change it.
	oversized := strings.repeat("x", BRIDGE_VOICE_TRANSCRIPT_CAP+1, context.temp_allocator)
	cases := [?]struct{body: string, status: int, publishes_clear: bool}{
		{`{"text":""}`, 200, true},
		{`{"text":" \t "}`, 200, true},
		{fmt.tprintf(`{{"text":"%s"}}`, oversized), 200, true},
		{`{"error":"temporarily unavailable"}`, 503, false},
	}
	for step in cases {
		engine: fake.Engine
		if !testing.expect(t, fake.start(&engine, step.body, status = step.status)) do return
		defer fake.destroy(&engine)
		command.config.location.port = engine.port
		entry.stt_command = command
		resize(&entry.pcm_or_ogg, len(entry.pcm_or_ogg) + BRIDGE_VOICE_SNAPSHOT_STEP)
		before := len(entry.outbound)
		bridge_voice_snapshot_poll(&entry)
		if !testing.expect(t, entry.snapshot_stt != nil) do return
		thread.join(entry.snapshot_stt.worker)
		fake.stop(&engine)
		bridge_voice_snapshot_poll(&entry)
		want := 2 if step.publishes_clear else 1
		if !testing.expect_value(t, len(entry.outbound)-before, want) do return
		if step.publishes_clear {
			wire := entry.outbound[before+1].wire
			testing.expect(t, strings.contains(wire, `"type":"transcript.partial"`) &&
				strings.contains(wire, `"stage":"snapshot"`) &&
				strings.contains(wire, `"text":""`), wire)
		}
	}

	{
		qerr := speech.queue_acquire(&bridge_speech_queue, .Live_Call, timeout = 5*time.Second)
		if !testing.expect(t, qerr == "") do return
		defer speech.queue_release(&bridge_speech_queue)
		before := len(entry.outbound)
		resize(&entry.pcm_or_ogg, len(entry.pcm_or_ogg) + BRIDGE_VOICE_SNAPSHOT_STEP)
		bridge_voice_snapshot_poll(&entry)
		if !testing.expect(t, entry.snapshot_stt != nil) do return
		thread.join(entry.snapshot_stt.worker)
		bridge_voice_snapshot_poll(&entry)
		testing.expect(t, len(entry.outbound) == before, "busy engine emits no meter or clear")
	}

	command.config.location.port = preview.port
	entry.stt_command = command
	resize(&entry.pcm_or_ogg, len(entry.pcm_or_ogg) + BRIDGE_VOICE_SNAPSHOT_STEP)
	bridge_voice_snapshot_poll(&entry)
	if !testing.expect(t, entry.snapshot_stt != nil, "after lock, request at the 0.9 s step") do return
	thread.join(entry.snapshot_stt.worker)
	fake.stop(&preview)
	// Leave the completed but unpolled preview present when speech.end
	// arrives. It must not be published or consumed as the final.
	command.config.location.port = final.port
	entry.stt_command = command
	resize(&entry.pcm_or_ogg, len(entry.pcm_or_ogg) + 320)
	full_wav := bridge_voice_wav(entry.pcm_or_ogg[:])
	bridge_voice_stt_finish(&entry)
	if !testing.expect(t, entry.file_stt != nil) do return
	thread.join(entry.file_stt.worker)
	fake.stop(&final)
	bridge_voice_stt_poll(&entry)
	testing.expect(t, entry.snapshot_stt == nil && entry.file_stt == nil)
	testing.expect(t, strings.contains(preview.request, `name="language"`) && strings.contains(preview.request, "\r\nhi\r\n"))
	testing.expect(t, strings.contains(final.request, `name="language"`) && strings.contains(final.request, string(full_wav)))
	if !testing.expect_value(t, len(entry.outbound), 13) do return
	testing.expect(t, strings.contains(entry.outbound[11].wire, `"type":"transcript.final"`) &&
		strings.contains(entry.outbound[11].wire, "independent final"))
	testing.expect(t, strings.contains(entry.outbound[12].wire, `"type":"speech.ready"`))
	for control in entry.outbound do testing.expect(t, !strings.contains(control.wire, "later preview"))
}

voice_test_pcm :: proc(pcm: []byte, amplitude: i16) {
	for i := 0; i+1 < len(pcm); i += 2 {
		sample := u16(amplitude if (i/120)%2 == 0 else -amplitude)
		pcm[i], pcm[i+1] = byte(sample), byte(sample >> 8)
	}
}

@(test)
voice_bridge_batch_silence_filter_keeps_real_short_answers :: proc(t: ^testing.T) {
	sync.mutex_guard(&bridge_test_config_mutex)
	context.allocator = runtime.heap_allocator()
	cases := [?]struct {
		ms: int,
		amplitude: i16,
		body, want, code: string,
	}{
		{1000, 0, "", "", ""},
		{1000, 8, "", "", ""},
		{50, 700, "", "", ""},
		{180, 80, `{"text":"Thank you."}`, "", ""},
		{500, 700, `{"text":"Thank you."}`, "Thank you.", ""},
		{500, 700, `{"text":"[Music]","segments":[{"avg_logprob":-1.2}]}`, "", ""},
		{500, 700, `{"text":"Thanks for watching.","segments":[{"no_speech_prob":0.9}]}`, "", ""},
		{500, 700, `{"text":"Ordinary hallucination","segments":[{"no_speech_prob":0.9,"avg_logprob":-1.4}]}`, "", ""},
		{500, 700, `{"text":"Thanks.","segments":[{"no_speech_prob":0.9,"avg_logprob":-1.4},{"avg_logprob":-0.2}]}`, "Thanks.", ""},
		{180, 80, `{"text":"Yes!","segments":[{"no_speech_prob":1,"avg_logprob":-2}]}`, "Yes!", ""},
		{180, 80, `{"text":"No."}`, "No.", ""},
		{180, 80, `{"text":"Music"}`, "Music", ""},
		{500, 700, "data: not batch JSON", "", "voice_stt_invalid_response"},
		{500, 700, "oversized response fixture", "", "voice_stt_response_limit"},
	}
	for row in cases {
		entry := Bridge_Voice_Attachment{id = "silence_filter", codec = "pcm16"}
		defer {
			bridge_voice_file_destroy(&entry.file_stt)
			delete(entry.utterance)
			delete(entry.language.locked)
			delete(entry.pcm_or_ogg)
			clear_voice_outbound(&entry)
			delete(entry.outbound)
		}
		engine: fake.Engine
		command := c.Voice_Test_Command{provider_id = "vp_stt_fixture", config = {protocol = "openai-transcriptions", model = "whisper-1",
			base_path = "/v1", connect_timeout_ms = 1500, request_timeout_ms = 3000,
			location = {kind = "bridge", bridge_id = bridge_config.daemon_id, scheme = "http", host = "127.0.0.1"}}}
		if row.body != "" {
			body := row.body
			if body == "oversized response fixture" do body = strings.repeat("x", 256*1024+1, context.temp_allocator)
			if !testing.expect(t, fake.start(&engine, body)) do return
			command.config.location.port = engine.port
		}
		defer if row.body != "" do fake.destroy(&engine)
		entry.stt_command = command
		entry.language.pinned = "en"
		bridge_voice_stt_start(&entry, "utterance")
		resize(&entry.pcm_or_ogg, BRIDGE_VOICE_PCM_BYTES_PER_SECOND*row.ms/1000)
		voice_test_pcm(entry.pcm_or_ogg[:], row.amplitude)
		bridge_voice_stt_finish(&entry)
		if !testing.expect(t, entry.file_stt != nil) do return
		thread.join(entry.file_stt.worker)
		if row.body != "" {
			fake.stop(&engine)
			testing.expect(t, strings.contains(engine.request, "verbose_json"), "pinned Whisper still requests confidence")
		}
		bridge_voice_stt_poll(&entry)
		expected := (1 if row.body == "" else 2) + (1 if row.want != "" || row.code != "" else 0)
		if !testing.expect(t, len(entry.outbound) == expected,
			fmt.tprintf("case %s: expected %d controls, got %v", row.body, expected, entry.outbound)) {
			continue
		}
		if row.want != "" {
			testing.expect(t, strings.contains(entry.outbound[1].wire, `"type":"transcript.final"`) &&
				strings.contains(entry.outbound[1].wire, row.want))
		}
		if row.code != "" {
			testing.expect(t, strings.contains(entry.outbound[1].wire, `"type":"error"`) &&
				strings.contains(entry.outbound[1].wire, row.code))
		}
		testing.expect(t, strings.contains(entry.outbound[expected-1].wire, `"type":"speech.ready"`))
		testing.expect(t, strings.contains(entry.outbound[expected-1].wire, "voice_stt_failed") == (row.code != ""))
	}
}

@(test)
voice_bridge_debug_filter_is_opt_in_and_captures_fully_removed_code :: proc(t: ^testing.T) {
	enabled_values := [?]bool{false, true}
	for enabled in enabled_values {
		entry := Bridge_Voice_Attachment{debug_report = enabled, tts_command = c.Voice_Test_Command{}}
		defer {
			bridge_voice_tts_destroy(&entry)
			clear_voice_outbound(&entry)
			delete(entry.outbound)
		}
		text := "\x60\x60\x60odin\nprivate.call()\n\x60\x60\x60"
		bridge_voice_tts_text(&entry, {turn_id = "reply", turn_seq = 1, text = text, final = true})
		if !testing.expect_value(t, len(entry.outbound), 2 if enabled else 0) do return
		testing.expect_value(t, len(entry.groups), 0)
		if !enabled do continue
		for frame, i in entry.outbound {
			raw := frame.wire
			frame: c.Voice_Live_Frame
			if !testing.expect(t, json.unmarshal_string(raw, &frame, allocator = context.temp_allocator) == nil) do return
			control, ok := frame.control.?
			if !testing.expect(t, ok) do return
			testing.expect_value(t, control.type, "debug.tts")
			testing.expect_value(t, control.stage, "filter_before" if i == 0 else "filter_after")
			testing.expect_value(t, control.text, text if i == 0 else "")
			testing.expect_value(t, control.segment_id, "1")
			testing.expect(t, control.debug_last && control.debug_part == 1)
		}
	}
}

@(test)
voice_bridge_debug_batch_reports_provider_timing_and_filtered_hypothesis :: proc(t: ^testing.T) {
	sync.mutex_guard(&bridge_test_config_mutex)
	context.allocator = runtime.heap_allocator() // Real speech worker and call loop exchange heap-owned frames.
	entry := Bridge_Voice_Attachment{id = "debug_fixture", codec = "pcm16", debug_report = true}
	defer {
		bridge_voice_file_destroy(&entry.file_stt)
		delete(entry.utterance)
		delete(entry.pcm_or_ogg)
		clear_voice_outbound(&entry)
		delete(entry.outbound)
	}
	engine: fake.Engine
	if !testing.expect(t, fake.start(&engine, `{"text":"Thanks for watching.","segments":[{"no_speech_prob":0.9}]}`)) do return
	defer fake.destroy(&engine)
	entry.stt_command = c.Voice_Test_Command{config = {protocol = "openai-transcriptions", model = "whisper-1",
		base_path = "/v1", connect_timeout_ms = 1500, request_timeout_ms = 3000,
		location = {kind = "bridge", bridge_id = bridge_config.daemon_id, scheme = "http", host = "127.0.0.1", port = engine.port}}}
	entry.language.pinned = "en"
	bridge_voice_stt_start(&entry, "utterance")
	resize(&entry.pcm_or_ogg, BRIDGE_VOICE_PCM_BYTES_PER_SECOND / 2)
	voice_test_pcm(entry.pcm_or_ogg[:], 700)
	bridge_voice_stt_finish(&entry)
	if !testing.expect(t, entry.file_stt != nil) do return
	thread.join(entry.file_stt.worker)
	fake.stop(&engine)
	bridge_voice_stt_poll(&entry)

	stages := [?]string{"batch_start", "batch_first_byte", "batch_end", "batch_result_filtered"}
	next_stage := 0
	first_ms: f64
	for frame in entry.outbound {
		raw := frame.wire
		frame: c.Voice_Live_Frame
		if !testing.expect(t, json.unmarshal_string(raw, &frame, allocator = context.temp_allocator) == nil) do return
		control, ok := frame.control.?
		if !testing.expect(t, ok) do return
		testing.expect(t, control.type != "transcript.final", "filtered transcription may not become a final reply")
		if control.type != "debug.stt" do continue
		if !testing.expect(t, next_stage < len(stages)) do return
		testing.expect_value(t, control.stage, stages[next_stage])
		testing.expect_value(t, control.utterance_id, "utterance")
		testing.expect_value(t, control.segment_id, "1")
		testing.expect_value(t, control.debug_seq, next_stage + 1)
		if control.stage == "batch_first_byte" do first_ms = control.debug_ms
		if control.stage == "batch_end" do testing.expectf(t, first_ms > 0 && control.debug_ms >= first_ms,
			"expected end >= first byte > 0, got end %v ms and first byte %v ms", control.debug_ms, first_ms)
		if control.stage == "batch_result_filtered" do testing.expect_value(t, control.text, "Thanks for watching.")
		next_stage += 1
	}
	testing.expect_value(t, next_stage, len(stages))
}

@(test)
voice_bridge_tts_turn_end_waits_for_outbound_capacity :: proc(t: ^testing.T) {
	entry := Bridge_Voice_Attachment{id = "call", turn = strings.clone("reply"), turn_seq = 1, turn_final = true}
	defer {
		bridge_voice_tts_destroy(&entry)
		clear_voice_outbound(&entry)
		delete(entry.outbound)
	}
	// The final audio/segment can consume the last bytes in the outbox.
	// Model that stage before letting the runtime writer drain it.
	filled := strings.repeat("x", BRIDGE_VOICE_QUEUE_CAP)
	append(&entry.outbound, Bridge_Voice_Outbound{wire = filled})
	entry.out_bytes = len(filled)
	bridge_voice_tts_poll(&entry)
	if !testing.expect(t, entry.turn_final && !sync.atomic_load(&entry.stop),
		"congestion must defer the end marker, not close the attachment") { return }
	testing.expect_value(t, entry.out_bytes, BRIDGE_VOICE_QUEUE_CAP)

	clear_voice_outbound(&entry)
	bridge_voice_tts_poll(&entry)
	bridge_voice_tts_poll(&entry)
	if !testing.expect_value(t, len(entry.outbound), 1) do return
	testing.expect(t, !entry.turn_final && strings.contains(entry.outbound[0].wire, `"type":"tts.turn.end"`))
}

// Queue full PCM frames followed by a shorter valid frame to approach
// the exact cap without substituting fake queue entries.
voice_bridge_test_fill_pcm :: proc(entry: ^Bridge_Voice_Attachment, limit: int) -> int {
	pcm := strings.repeat("AAAA", 1365, context.temp_allocator)
	audio := c.Voice_Live_Frame{stream = "down", turn_id = "reply", turn_seq = 1,
		data_b64 = strings.concatenate({pcm, "AA=="}, context.temp_allocator)}
	wire_bytes := len(bridge_voice_encode(entry, audio))
	if wire_bytes <= 0 do return 0
	count := 0
	for wire_bytes <= limit-entry.out_bytes && bridge_voice_emit(entry, audio) do count += 1
	tail := (limit-entry.out_bytes-(wire_bytes-len(audio.data_b64)))/4*4
	if tail > 0 && tail < len(audio.data_b64) {
		audio.data_b64 = audio.data_b64[:tail]
		if bridge_voice_emit(entry, audio) do count += 1
	}
	return count
}

@(test)
voice_bridge_combined_stt_completion_survives_queued_tts :: proc(t: ^testing.T) {
	sync.mutex_guard(&bridge_test_config_mutex)
	context.allocator = runtime.heap_allocator()
	transcript := strings.repeat("spoken words ", 310, context.temp_allocator)
	body := fmt.tprintf(`{{"text":"%s"}}`, transcript)
	engine: fake.Engine
	if !testing.expect(t, fake.start(&engine, body)) do return
	defer fake.destroy(&engine)
	entry := Bridge_Voice_Attachment{id = "combined", codec = "pcm16",
		stt_command = c.Voice_Test_Command{config = {protocol = "openai-transcriptions", model = "fixture",
			base_path = "/v1", connect_timeout_ms = 1500, request_timeout_ms = 3000,
			location = {kind = "bridge", bridge_id = bridge_config.daemon_id, scheme = "http", host = "127.0.0.1", port = engine.port}}},
		tts_command = c.Voice_Test_Command{}}
	defer {
		bridge_voice_file_destroy(&entry.file_stt)
		delete(entry.utterance)
		delete(entry.language.locked)
		delete(entry.pcm_or_ogg)
		clear_voice_outbound(&entry)
		delete(entry.outbound)
	}
	entry.language.pinned = "en"
	bridge_voice_stt_start(&entry, "utt")
	resize(&entry.pcm_or_ogg, BRIDGE_VOICE_PCM_BYTES_PER_SECOND/2)
	voice_test_pcm(entry.pcm_or_ogg[:], 700)
	testing.expect(t, bridge_voice_control(&entry, {type = "tts.segment", turn_id = "reply", turn_seq = 1}))
	audio_count := voice_bridge_test_fill_pcm(&entry, BRIDGE_VOICE_QUEUE_CAP)
	meter_wire := bridge_voice_encode(&entry, {control = c.Voice_Live_Control{type = "meter.stt"}})
	if !testing.expect(t, audio_count > 0 && len(meter_wire) > BRIDGE_VOICE_QUEUE_CAP-entry.out_bytes) do return
	bridge_voice_stt_finish(&entry)
	if !testing.expect(t, entry.file_stt != nil) do return
	thread.join(entry.file_stt.worker)
	fake.stop(&engine)
	testing.expect(t, strings.has_prefix(engine.request, "POST /v1/audio/transcriptions "),
		"a real non-silent request must reach the fixture")
	bridge_voice_stt_poll(&entry)
	if !testing.expect(t, !sync.atomic_load(&entry.stop), "queued PCM must not end the combined attachment") do return
	testing.expect(t, entry.file_stt == nil && entry.utterance == "" && entry.out_bytes <= BRIDGE_VOICE_QUEUE_CAP)
	frames: [dynamic]string
	defer {
		for raw in frames do delete(raw)
		delete(frames)
	}
	before := entry.out_bytes
	for len(entry.outbound) > 0 {
		budget := BRIDGE_VOICE_DRAIN_BUDGET
		start := entry.out_bytes
		bridge_voice_take_outbound_locked(&entry, &frames, &budget)
		if !testing.expect(t, entry.out_bytes < start) do return
	}
	total := 0
	for raw in frames do total += len(raw)
	testing.expect_value(t, total, before)
	testing.expect_value(t, entry.out_bytes, 0)
	last := len(frames)-1
	if !testing.expect(t, last >= 2) do return
	testing.expect(t, strings.contains(frames[0], `"type":"tts.segment"`))
	if !testing.expect(t, last >= 3) do return
	testing.expect(t, strings.contains(frames[last-2], `"type":"meter.stt"`))
	testing.expect(t, strings.contains(frames[last-1], `"type":"transcript.final"`) &&
		strings.contains(frames[last-1], strings.trim_space(transcript)))
	testing.expect(t, strings.contains(frames[last], `"type":"speech.ready"`) &&
		!strings.contains(frames[last], "voice_stt_failed"))
	testing.expect(t, len(frames)-4 < audio_count, "room was recovered from PCM")
}

@(test)
voice_bridge_tts_meter_retries_one_wire_frame_until_space_or_cancel :: proc(t: ^testing.T) {
	for cancelled in ([]bool{false, true}) {
		entry := Bridge_Voice_Attachment{id = "meter"}
		defer {
			clear_voice_outbound(&entry)
			delete(entry.outbound)
		}
		job := Bridge_Voice_TTS{attachment = &entry}
		wire := bridge_voice_encode(&entry, {control = c.Voice_Live_Control{type = "meter.tts"}})
		if !testing.expect(t, strings.contains(wire, `"type":"meter.tts"`)) do return
		filled := strings.repeat("x", BRIDGE_VOICE_QUEUE_CAP)
		append(&entry.outbound, Bridge_Voice_Outbound{wire = filled})
		entry.out_bytes = len(filled)

		retries, temp_calls := 0, 0
		{
			// Reject and count any attempted scratch allocation. A blocked
			// admission should only inspect the existing wire frame.
			context.temp_allocator = runtime.Allocator{
				proc(data: rawptr, _: runtime.Allocator_Mode, _, _: int, _: rawptr, _: int,
					_ := #caller_location) -> ([]byte, runtime.Allocator_Error) {
					(^int)(data)^ += 1
					return nil, .Out_Of_Memory
				}, &temp_calls,
			}
			for _ in 0..<256 {
				if bridge_voice_tts_try_meter(&job, wire) == .Retry do retries += 1
			}
		}
		testing.expect_value(t, retries, 256)
		testing.expect_value(t, temp_calls, 0)
		testing.expect_value(t, entry.out_bytes, BRIDGE_VOICE_QUEUE_CAP)
		testing.expect_value(t, len(entry.outbound), 1)

		if cancelled {
			speech.cancel(&job.cancel)
			testing.expect_value(t, bridge_voice_tts_try_meter(&job, wire), Bridge_Voice_TTS_Meter_Result.Stopped)
		}
		clear_voice_outbound(&entry)
		if cancelled {
			testing.expect_value(t, bridge_voice_tts_try_meter(&job, wire), Bridge_Voice_TTS_Meter_Result.Stopped)
			testing.expect_value(t, len(entry.outbound), 0)
			testing.expect_value(t, entry.out_bytes, 0)
		} else {
			testing.expect_value(t, bridge_voice_tts_try_meter(&job, wire), Bridge_Voice_TTS_Meter_Result.Admitted)
			if !testing.expect_value(t, len(entry.outbound), 1) do return
			testing.expect_value(t, entry.outbound[0].wire, wire)
			testing.expect_value(t, entry.out_bytes, len(wire))
		}
	}
}

@(test)
voice_bridge_tts_error_survives_outbox_pressure_once :: proc(t: ^testing.T) {
	entry := Bridge_Voice_Attachment{id = "call", turn = strings.clone("reply"), turn_seq = 1, turn_final = true}
	defer {
		bridge_voice_tts_destroy(&entry)
		clear_voice_outbound(&entry)
		delete(entry.outbound)
	}
	job := new(Bridge_Voice_TTS)
	job.started, job.done = true, true
	job.turn, job.turn_seq, job.segment_id, job.text = strings.clone("reply"), 1, strings.clone("segment"), strings.clone("spoken reply")
	job.error = speech.Speech_Error(strings.clone("connect failed", runtime.heap_allocator()))
	job.worker = thread.create_and_start_with_data(nil, proc(_: rawptr) {})
	if !testing.expect(t, job.worker != nil) {
		bridge_voice_tts_free_job(job)
		return
	}
	entry.jobs[0] = job
	_ = voice_bridge_test_fill_pcm(&entry, BRIDGE_VOICE_QUEUE_CAP)
	bridge_voice_tts_poll(&entry)
	if !testing.expect(t, entry.jobs[0] == job && !sync.atomic_load(&entry.stop)) do return

	// Release just enough room for the error, not the segment completion.
	// More than one attachment poll must not emit the error again.
	clear_voice_outbound(&entry)
	error_wire := bridge_voice_encode(&entry, {control = c.Voice_Live_Control{type = "error", error = "voice_tts_connection_failed"}})
	_ = voice_bridge_test_fill_pcm(&entry, BRIDGE_VOICE_QUEUE_CAP-len(error_wire))
	bridge_voice_tts_poll(&entry)
	bridge_voice_tts_poll(&entry)
	if !testing.expect(t, entry.jobs[0] == job && !sync.atomic_load(&entry.stop)) do return
	errors := 0
	for frame in entry.outbound do if frame.wire == error_wire do errors += 1
	testing.expect_value(t, errors, 1)

	clear_voice_outbound(&entry)
	bridge_voice_tts_poll(&entry)
	bridge_voice_tts_poll(&entry)
	if !testing.expect_value(t, len(entry.outbound), 2) do return
	testing.expect(t, strings.contains(entry.outbound[0].wire, `"type":"tts.segment.end"`))
	testing.expect(t, strings.contains(entry.outbound[1].wire, `"type":"tts.turn.end"`))
}
