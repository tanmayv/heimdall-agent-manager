package http

import "core:strings"
import c "odin_test:contracts"
import d "odin_test:hub/domain"
import r "odin_test:hub/repository/iface"
import voice "odin_test:hub/service/voice"
import vault "odin_test:lib/vault"

Voice_Discovery_Input :: struct {
	// Preserve exact bytes so the browser can bind its seal to this draft.
	config_json, provider_id, bridge_id, sealed: string,
}

voice_discovery_handler :: proc(h: ^Voice_Handlers, req: Request, auth: c.Auth_Context) -> Response {
	input: Voice_Discovery_Input
	target_only := path_part(req.path, 5) == "target"
	bad := voice.invalid("expected a voice connection draft without unsealed credentials")
	if _, ok := voice_body_with_limit(req, &input, 256*1024, "config_json", "provider_id", "bridge_id", "sealed"); !ok do return voice_error(req, bad)
	draft := c.voice_provider_defaults()
	if !voice_decode_provider(Request{body = input.config_json}, &draft) do return voice_error(req, bad)
	draft = c.voice_discovery_config(draft)
	config := draft
	if err := voice.normalize_provider(&config); err.code != .None do return voice_error(req, err)
	if input.provider_id != "" && (!strings.has_prefix(input.provider_id, "vp_") || !c.voice_token_valid(input.provider_id, 128)) do return voice_error(req, bad)
	if target_only && (input.sealed != "" || input.bridge_id != "") || (input.sealed == "") != (input.bridge_id == "") do return voice_error(req, bad)
	if input.sealed != "" {
		if len(input.sealed) > 64*1024 || !vault.is_armored(input.sealed) do return voice_error(req, bad)
		if _, _, _, parsed := vault.envelope_parse(input.sealed, context.temp_allocator); parsed != .Ok do return voice_error(req, bad)
	}
	provider := c.Voice_Provider{id = "voice_discovery", config = config}
	target: c.Voice_Target
	{
		uow, began, err := r.unit_of_work_begin(h.factory)
		if !began do return voice_error(req, err)
		defer r.unit_of_work_rollback(&uow)
		stored: c.Voice_Provider
		if input.provider_id != "" {
			repo := &uow.repos.voice
			stored, err = repo.get(repo.ctx, auth.user_id, input.provider_id)
			if err.code != .None do return voice_error(req, err)
			if stored.kind != config.kind do return voice_error(req, voice.invalid("provider kind cannot be changed"))
		}
		target, err = voice.resolve(uow.repos, auth, config.location)
		if err.code != .None do return voice_error(req, err)
		if target_only do return voice_reply(req, struct{bridge_id, run_id: string, generation: i64}{target.bridge_id, target.run_id, target.generation})
		if input.sealed != "" && input.bridge_id != target.bridge_id do return voice_error(req, d.domain_error(.Conflict, "execution bridge changed; refresh choices"))
		if input.sealed == "" && stored.secret_version != "" {
			// Don't send stored credentials to changed endpoints or with changed auth/TLS.
			if voice.connection_changed(stored.config, config) || voice.needs_reseal(stored, target) {
				return voice_error(req, d.domain_error(.Conflict, "connection changed; re-enter credentials to load choices"))
			}
			provider.id, provider.secret_version = stored.id, stored.secret_version
		}
	}

	draft_json: string
	if input.sealed != "" {
		// Preserve the wire projection, not the URL normalization the Hub used
		// for routing. The bridge independently projects and checks exact bytes.
		provider.config = draft
		draft_json = input.config_json
	}
	result, err := voice_test_relay(h, provider, target, {op = "discover"}, c.VOICE_TEST_TIMEOUT_MS, draft_sealed = input.sealed, draft_config_json = draft_json)
	if err.code != .None do return voice_error(req, err)
	return voice_reply(req, struct {
		ok: bool,
		error: string,
		models: []c.Voice_Test_Model `json:"models,omitempty"`,
		voices: []string `json:"voices,omitempty"`,
	}{result.ok, result.error, result.models, result.voices})
}
