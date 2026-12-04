package http

import "core:encoding/json"
import "core:time"
import c "odin_test:contracts"
import d "odin_test:hub/domain"
import platform "odin_test:hub/platform"
import r "odin_test:hub/repository/iface"
import runtime "odin_test:hub/service/bridge_runtime"
import project "odin_test:hub/service/project"
import voice "odin_test:hub/service/voice"
import speech "odin_test:lib/speech"

voice_provider_test_handler :: proc(h: ^Voice_Handlers, req: Request, auth: c.Auth_Context, id: string) -> Response {
	input: c.Voice_Test_Input
	if _, ok := voice_body_with_limit(req, &input, c.VOICE_TEST_MAX_AUDIO_B64+4096, "op", "audio_b64", "text"); !ok ||
		!speech.test_input_valid(input) {
		return voice_error(req, voice.invalid("expected a health, stt, or tts provider test"))
	}
	provider: c.Voice_Provider
	target: c.Voice_Target
	{
		uow, began, err := r.unit_of_work_begin(h.factory)
		if !began do return voice_error(req, err)
		defer r.unit_of_work_rollback(&uow)
		provider, err = uow.repos.voice.get(uow.repos.voice.ctx, auth.user_id, id)
		if err.code != .None do return voice_error(req, err)
		if input.op != "health" && input.op != provider.kind do return voice_error(req, voice.invalid("test does not match provider kind"))
		target, err = voice.resolve(uow.repos, auth, provider.location)
		if err.code != .None do return voice_error(req, err)
		if voice.needs_reseal(provider, target) {
			return voice_error(req, d.domain_error(.Conflict, "voice connection or execution bridge changed; re-enter voice credentials"))
		}
	}
	if input.op == "stt" {
		if _, ok := speech.test_clip(input.audio_b64); !ok do return voice_error(req, voice.invalid("expected a WAV or Ogg/Opus clip no longer than 10 seconds"))
	}
	result, err := voice_relay_resolving_app(h, auth, provider, target, input)
	if err.code != .None do return voice_error(req, err)
	// Persist only the test summary. Never write the transcript or input/output
	// audio to the registry, and never replace settings from the old snapshot.
	{
		uow, began, db_err := r.unit_of_work_begin(h.factory)
		if !began do return voice_error(req, db_err)
		defer r.unit_of_work_rollback(&uow)
		repo := &uow.repos.voice
		latest, get_err := repo.get(repo.ctx, auth.user_id, id)
		if get_err.code != .None do return voice_error(req, get_err)
		if voice_test_snapshot_matches(provider, latest) {
			latest.last_test = c.Voice_Last_Test{at = platform.clock_now(h.clock), op = input.op,
				ok = result.ok, error = result.error, metrics = result.metrics}
			if put_err := repo.put(repo.ctx, latest, false); put_err.code != .None do return voice_error(req, put_err)
			if commit_err := voice_commit(&uow); commit_err.code != .None do return voice_error(req, commit_err)
		}
	}
	return voice_reply(req, struct {
		ok: bool,
		error, text, language, audio_b64, audio_format: string,
		sample_rate: int,
		metrics: map[string]f64,
		models: []c.Voice_Test_Model `json:"models,omitempty"`,
	}{result.ok, result.error, result.text, result.language, result.audio_b64, result.audio_format, result.sample_rate, result.metrics, result.models})
}

voice_relay_resolving_app :: proc(h: ^Voice_Handlers, auth: c.Auth_Context, provider: c.Voice_Provider,
	target: c.Voice_Target, input: c.Voice_Test_Input, playback := false, playback_voice := "") -> (c.Voice_Test_Result, d.Domain_Error) {
	start := time.tick_now()
	result, err := voice_test_relay(h, provider, target, input, c.VOICE_TEST_TIMEOUT_MS, playback, playback_voice)
	if err.code != .None do return {}, err
	// An app could restart or move after the first resolution. Retry once only
	// if the owner-scoped projection supplies a different endpoint tuple;
	// never retry a request that may have reached the engine.
	if provider.location.kind == "app" && !result.ok &&
		(result.error == c.APP_STREAM_REASON_STALE_GENERATION || result.error == c.APP_STREAM_REASON_SERVICE_GONE) {
		refreshed: c.Voice_Target
		{
			uow, began, resolve_err := r.unit_of_work_begin(h.factory)
			if !began do return {}, resolve_err
			defer r.unit_of_work_rollback(&uow)
			repo := &uow.repos.voice
			latest, get_err := repo.get(repo.ctx, auth.user_id, provider.id)
			if get_err.code != .None do return {}, get_err
			if voice_test_snapshot_matches(provider, latest) {
				candidate, candidate_err := voice.resolve(uow.repos, auth, provider.location)
				if candidate_err.code == .None do refreshed = candidate
			}
		}
		remaining := c.VOICE_TEST_TIMEOUT_MS-int(time.tick_since(start)/time.Millisecond)
		if remaining > 0 && refreshed.bridge_id != "" &&
			(refreshed.bridge_id != target.bridge_id || refreshed.run_id != target.run_id || refreshed.generation != target.generation) {
			if voice.needs_reseal(provider, refreshed) {
				return {}, d.domain_error(.Conflict, "voice connection or execution bridge changed; re-enter voice credentials")
			}
			return voice_test_relay(h, provider, refreshed, input, remaining, playback, playback_voice)
		}
	}
	return result, {}
}

// A running test must not overwrite a newer provider edit or credential binding.
voice_test_snapshot_matches :: proc(a, b: c.Voice_Provider) -> bool {
	if a.secret_version != b.secret_version || a.secret_bridge_id != b.secret_bridge_id || a.connection_revision != b.connection_revision do return false
	left, le := json.marshal(a.config, allocator = context.temp_allocator)
	right, re := json.marshal(b.config, allocator = context.temp_allocator)
	return le == nil && re == nil && string(left) == string(right)
}

voice_test_relay :: proc(h: ^Voice_Handlers, provider: c.Voice_Provider, target: c.Voice_Target, input: c.Voice_Test_Input,
	timeout_ms: int, playback := false, playback_voice := "", draft_sealed := "", draft_config_json := "") -> (c.Voice_Test_Result, d.Domain_Error) {
	command_id := platform.generate_id(h.ids, "cmd_vt_")
	command := c.Voice_Test_Command{
		type = "voice_test", command_id = command_id, provider_id = provider.id, secret_version = provider.secret_version,
		config = provider.config, op = input.op, audio_b64 = input.audio_b64, text = input.text,
		playback = playback, playback_voice = playback_voice,
		draft_sealed = draft_sealed, draft_config_json = draft_config_json,
	}
	if provider.location.kind == "app" {
		command.app = c.Voice_Test_App{target.run_id, provider.location.service, target.generation}
	}
	body, jerr := json.marshal(command, allocator = context.temp_allocator)
	if jerr != nil do return {}, d.domain_error(.Internal_Error, "voice test relay encoding failed")
	reply, received, err := runtime.send_runtime_command_wait(h.bridges, project.Runtime_Command{
		bridge_id = target.bridge_id, command_id = command_id, body_json = string(body),
	}, timeout_ms)
	if !received do return {}, err
	defer delete(reply)

	result: c.Voice_Test_Result
	if json.unmarshal_string(reply, &result, allocator = context.temp_allocator) != nil ||
		result.type != "voice_test_result" || result.command_id != command_id {
		return {}, d.domain_error(.Internal_Error, "uncorrelated voice test result")
	}
	return result, {}
}
