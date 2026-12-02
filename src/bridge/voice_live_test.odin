package main

import "core:fmt"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import c "odin_test:contracts"
import speech "odin_test:lib/speech"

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
			bridge_voice_file_destroy(&entry)
			delete(entry.utterance)
			clear_voice_queue(&entry.outbound)
			delete(entry.outbound)
		}
		if congested {
			// Leave exactly enough room for normal readiness, but not for
			// transcript.final. This was the silent-loss boundary.
			testing.expect(t, bridge_voice_control(&entry, {type = "speech.ready", utterance_id = entry.utterance}))
			free_bytes := entry.out_bytes
			clear_voice_queue(&entry.outbound)
			filled := strings.repeat("x", BRIDGE_VOICE_QUEUE_CAP-free_bytes)
			append(&entry.outbound, filled)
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
			testing.expect(t, strings.contains(entry.outbound[0], `"type":"voice_close"`) &&
				strings.contains(entry.outbound[0], `"error":"voice_backpressure"`) &&
				!strings.contains(entry.outbound[0], "speech.ready"))
		} else {
			if !testing.expect_value(t, len(entry.outbound), 2) do continue
			testing.expect(t, strings.contains(entry.outbound[0], `"type":"transcript.final"`) &&
				strings.contains(entry.outbound[1], `"type":"speech.ready"`), "queue final before readiness")
		}
	}
}

@(test)
voice_bridge_tts_turn_end_follows_existing_segment_markers :: proc(t: ^testing.T) {
	entry := Bridge_Voice_Attachment{id = "call", tts_command = c.Voice_Test_Command{}}
	defer {
		bridge_voice_tts_destroy(&entry)
		clear_voice_queue(&entry.outbound)
		delete(entry.outbound)
	}
	// A finalized code-only reply has no synth job but must unlock the
	// browser queue just like a reply whose last audio has drained.
	bridge_voice_tts_text(&entry, {turn_id = "quiet", turn_seq = 1, text = "~~~odin\nprivate.call()\n~~~", final = true})
	bridge_voice_tts_poll(&entry)
	bridge_voice_tts_poll(&entry)
	if !testing.expect_value(t, len(entry.outbound), 1) do return
	testing.expect(t, strings.contains(entry.outbound[0], `"type":"tts.turn.end"`) &&
		strings.contains(entry.outbound[0], `"turn_id":"quiet"`) &&
		!strings.contains(entry.outbound[0], "private.call"), entry.outbound[0])
}
