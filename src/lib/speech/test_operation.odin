package speech

import "core:encoding/base64"
import "core:strings"
import "core:time"
import c "odin_test:contracts"

test_input_valid :: proc(input: c.Voice_Test_Input) -> bool {
	switch input.op {
	case "health": return input.audio_b64 == "" && input.text == ""
	case "stt": return input.text == "" && input.audio_b64 != "" && len(input.audio_b64) <= c.VOICE_TEST_MAX_AUDIO_B64
	case "tts": return input.audio_b64 == "" && len(input.text) <= 2048 && strings.trim_space(input.text) != "" && char_count(input.text) <= 300
	}
	return false
}

// "discover" is bridge-internal, not an operation on the saved test route.
bridge_test_input_valid :: proc(command: c.Voice_Test_Command) -> bool {
	if command.op == "discover" do return command.audio_b64 == "" && command.text == ""
	return test_input_valid({command.op, command.audio_b64, command.text})
}

test_clip :: proc(encoded: string) -> ([]byte, bool) {
	if encoded == "" || len(encoded) > c.VOICE_TEST_MAX_AUDIO_B64 do return nil, false
	audio, err := base64.decode(encoded, allocator = context.temp_allocator)
	if err != nil || len(audio) > c.VOICE_TEST_MAX_AUDIO_BYTES do return nil, false
	format, seconds := audio_info(audio)
	return audio, (format == .WAV || format == .Ogg_Opus) && seconds <= c.VOICE_TEST_MAX_SECONDS
}

// Shared execution for the bridge command and a hermetic transport fixture.
// Bridge-only target selection and secret loading happen before this function.
run_provider_test :: proc(p: Provider, command: c.Voice_Test_Command) -> c.Voice_Test_Result {
	start := time.tick_now()
	res := c.Voice_Test_Result{type = "voice_test_result", command_id = command.command_id, playback = command.playback,
		metrics = make(map[string]f64, context.temp_allocator)}
	defer res.metrics["elapsed_ms"] = time.duration_milliseconds(time.tick_since(start))
	if !bridge_test_input_valid(command) {
		res.error = "voice_bad_request"
		return res
	}
	switch command.op {
	case "health", "discover":
		start := time.tick_now()
		status, models, err := health(p, filter_kind = command.op == "discover")
		res.models = models
		if command.op == "discover" && err == "" && p.config.kind == "tts" {
			need_fallback := len(models) == 0
			for model in models do need_fallback = need_fallback || len(model.voices) == 0
			left := min(2000, p.config.request_timeout_ms - int(time.tick_since(start)/time.Millisecond))
			if need_fallback && left > 0 do res.voices = discover_voices(p, left)
		}
		res.error = string(err)
		if status > 0 do res.metrics["http_status"] = f64(status)
	case "stt":
		if p.config.kind != "stt" {
			res.error = "voice_wrong_provider_kind"
			break
		}
		clip, ok := test_clip(command.audio_b64)
		if !ok {
			res.error = "voice_invalid_audio"
			break
		}
		out: Transcription
		meter: Meter
		err: Speech_Error
		if p.config.protocol == c.VOICE_STT_DEEPGRAM || p.config.protocol == c.VOICE_STT_ELEVENLABS_REALTIME {
			out, meter, err = realtime_test_linear16_clip(p, clip)
		} else {
			out, meter, err = transcribe(p, clip, max_seconds = c.VOICE_TEST_MAX_SECONDS)
		}
		res.error = string(err)
		if err == "" {
			res.text, res.language = out.text, out.language
			res.metrics["stt_seconds"] = meter.stt_seconds
		}
	case "tts":
		if p.config.kind != "tts" {
			res.error = "voice_wrong_provider_kind"
			break
		}
		out, meter, err := speak(p, command.text, {voice = command.playback_voice})
		res.error = string(err)
		if err == "" {
			max_bytes := c.VOICE_PLAYBACK_MAX_AUDIO_BYTES if command.playback else 48000*c.VOICE_TEST_MAX_SECONDS
			if len(out.audio)%2 != 0 || len(out.audio) > max_bytes {
				res.error = "voice_invalid_test_audio"
				break
			}
			encoded, enc_err := base64.encode(out.audio, allocator = context.temp_allocator)
			if enc_err != nil {
				res.error = "voice_encoding_failed"
				break
			}
			res.audio_b64, res.audio_format, res.sample_rate = encoded, "pcm", 24000
			res.metrics["tts_chars"] = f64(meter.tts_chars)
			res.metrics["duration_s"] = out.duration_s
		}
	}
	res.ok = res.error == ""
	return res
}
