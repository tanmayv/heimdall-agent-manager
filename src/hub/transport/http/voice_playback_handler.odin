package http

import "core:strings"
import "core:unicode/utf8"
import c "odin_test:contracts"
import d "odin_test:hub/domain"
import r "odin_test:hub/repository/iface"
import voice "odin_test:hub/service/voice"
import speech "odin_test:lib/speech"

Voice_Playback_Input :: struct {
	provider_id, text: string,
	offset: int,
}

Voice_Playback_Clip :: struct {
	audio_b64: string,
	next_offset: int,
}

// Like live TTS, read-aloud receives text only at the speech edge. The chat
// stays sealed at rest, and neither input nor audio is written to storage.
voice_playback_handler :: proc(h: ^Voice_Handlers, req: Request, auth: c.Auth_Context) -> Response {
	input: Voice_Playback_Input
	if _, ok := voice_body_with_limit(req, &input, 6*c.ACP_ASSISTANT_MAX_BYTES+1024, "provider_id", "text", "offset");
		!ok || !c.voice_token_valid(input.provider_id, 128) || input.offset < 0 ||
		len(input.text) > c.ACP_ASSISTANT_MAX_BYTES || !utf8.valid_string(input.text) ||
		strings.index_byte(input.text, 0) >= 0 {
		return voice_error(req, voice.invalid("invalid read-aloud request"))
	}
	profile: c.Voice_Profile
	provider: c.Voice_Provider
	target: c.Voice_Target
	{
		uow, began, err := r.unit_of_work_begin(h.factory)
		if !began do return voice_error(req, err)
		defer r.unit_of_work_rollback(&uow)
		repo := &uow.repos.voice
		profile, err = repo.profile(repo.ctx, auth.user_id)
		if err.code != .None do return voice_error(req, err)
		if !profile.enabled || profile.tts_provider_id != input.provider_id {
			return voice_error(req, d.domain_error(.Conflict, "the text-to-speech profile changed"))
		}
		provider, err = repo.get(repo.ctx, auth.user_id, profile.tts_provider_id)
		if err.code != .None do return voice_error(req, err)
		if provider.kind != "tts" do return voice_error(req, voice.invalid("no text-to-speech provider configured"))
		target, err = voice.resolve(uow.repos, auth, provider.location)
		if err.code != .None do return voice_error(req, err)
		if voice.needs_reseal(provider, target) {
			return voice_error(req, d.domain_error(.Conflict, "voice connection or execution bridge changed; re-enter voice credentials"))
		}
	}

	// Filter the complete source on every request. Splitting Markdown first
	// could make a continuation inside a fenced code block look like prose.
	filtered := speech.speakable(input.text)
	if filtered == "" && input.offset == 0 do return voice_reply(req, Voice_Playback_Clip{})
	if input.offset >= len(filtered) || filtered[input.offset]&0xc0 == 0x80 {
		return voice_error(req, voice.invalid("invalid read-aloud offset"))
	}
	tail := filtered[input.offset:]
	remaining := strings.trim_space(tail)
	if remaining == "" do return voice_reply(req, Voice_Playback_Clip{})
	// The filtered text has no trailing whitespace, so any removed bytes
	// belong to the leading separator between clips.
	clip, used := speech.playback_clip(remaining)
	next := input.offset+len(tail)-len(remaining)+used
	if next == len(filtered) do next = 0
	language := speech.stt_language(profile.language, "auto")
	speaker := speech.language_voice(profile.voice_by_language, language, provider.config.voice)
	result, err := voice_relay_resolving_app(h, auth, provider, target, {op = "tts", text = clip}, true, speaker)
	if err.code != .None do return voice_error(req, err)
	if !result.ok && speech.elevenlabs_provider_failure(result.error) {
		return voice_error(req, d.domain_error(.Conflict, result.error))
	}
	if !result.ok || result.audio_b64 == "" || result.audio_format != "pcm" || result.sample_rate != 24000 {
		return voice_error(req, d.domain_error(.Conflict, "the provider could not read this message aloud"))
	}
	resp := voice_reply(req, Voice_Playback_Clip{result.audio_b64, next})
	headers := make([]c.HTTP_Header, len(resp.headers)+1, context.temp_allocator)
	copy(headers, resp.headers)
	headers[len(resp.headers)] = {"Cache-Control", "no-store"}
	resp.headers = headers
	return resp
}
