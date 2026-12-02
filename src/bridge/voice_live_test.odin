package main

import "core:fmt"
import "core:strings"
import "core:sync"
import "core:testing"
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
	testing.expect_value(t, bridge_voice_codec(cmd), "pcm16")
	cmd.config.protocol = "openai-transcriptions"
	testing.expect_value(t, bridge_voice_codec(cmd), "ogg-opus")
	cmd.config.location.kind = "app"
	testing.expect_value(t, bridge_voice_codec(cmd), "pcm16")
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
