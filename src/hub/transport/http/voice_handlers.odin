package http

import "core:encoding/json"
import "core:strconv"
import "core:strings"
import "core:sync"
import c "odin_test:contracts"
import d "odin_test:hub/domain"
import platform "odin_test:hub/platform"
import r "odin_test:hub/repository/iface"
import agent "odin_test:hub/service/agent"
import bridge "odin_test:hub/service/bridge"
import events "odin_test:hub/service/events"
import auth_svc "odin_test:hub/service/auth"
import runtime "odin_test:hub/service/bridge_runtime"
import project "odin_test:hub/service/project"
import voice "odin_test:hub/service/voice"
import vault "odin_test:lib/vault"

Voice_Handlers :: struct {
	auth: ^auth_svc.Auth_Service,
	factory: ^r.Unit_Of_Work_Factory,
	bridges: ^project.Bridge_Runtime_Registry,
	ids: ^platform.ID_Generator,
	clock: ^platform.Clock,
	agents: ^agent.Agent_Service,
	bridge_info: ^bridge.Bridge_Service,
	user: ^User_Handlers,
	event_bus: ^events.User_Event_Bus,
	live: Voice_Live_Hub,
	// Serialize bridge writes for a provider without holding the database lock across I/O.
	secret_locks: [32]sync.Mutex,
}

router_add_voice :: proc(router: ^Router, h: ^Voice_Handlers) {
	voice.call_registry_init(&h.live.calls)
	h.live.sockets = make(map[string]^Voice_Live_Socket)
	router_add(router, "POST", "/api/v1/voice/sessions", rawptr(h), voice_call_post)
	router_add(router, "POST", "/api/v1/voice/sessions/release", rawptr(h), voice_call_release)
	router_add(router, "POST", "/api/v1/voice/sessions/focus", rawptr(h), voice_call_focus)
	router_add_upgrade(router, "GET", "/api/v1/voice/sessions/*", rawptr(h), voice_call_ws)
	for route in ([]struct{method, path: string}{
		{"POST", "/api/v1/voice/discovery"}, {"POST", "/api/v1/voice/discovery/target"},
		{"GET", "/api/v1/voice/providers"}, {"POST", "/api/v1/voice/providers"},
		{"GET", "/api/v1/voice/providers/*"}, {"PUT", "/api/v1/voice/providers/*"},
		{"DELETE", "/api/v1/voice/providers/*"}, {"GET", "/api/v1/voice/providers/*/target"},
		{"POST", "/api/v1/voice/providers/*/test"}, {"PUT", "/api/v1/voice/providers/*/secrets"}, {"GET", "/api/v1/voice/profile"},
		{"PUT", "/api/v1/voice/profile"}, {"DELETE", "/api/v1/voice/profile"},
		{"POST", "/api/v1/voice/playback"},
	}) {
		router_add(router, route.method, route.path, rawptr(h), voice_handler)
	}
}

voice_fields :: proc(obj: json.Object, allowed: ..string) -> bool {
	next: for key in obj {
		for name in allowed do if key == name do continue next
		return false
	}
	return true
}

voice_body :: proc(req: Request, out: ^$T, allowed: ..string) -> (json.Object, bool) {
	return voice_body_with_limit(req, out, 96*1024, ..allowed)
}

voice_body_with_limit :: proc(req: Request, out: ^$T, limit: int, allowed: ..string) -> (json.Object, bool) {
	obj, ok := voice_body_object(req, limit, ..allowed)
	if !ok do return nil, false
	return obj, json.unmarshal_string(req.body, out, .JSON, context.temp_allocator) == nil
}

voice_body_object :: proc(req: Request, limit: int, allowed: ..string) -> (json.Object, bool) {
	if len(req.body) > limit || strings.index_byte(req.body, 0) >= 0 do return nil, false
	value, err := json.parse_string(req.body, json.DEFAULT_SPECIFICATION, true, context.temp_allocator)
	obj, ok := value.(json.Object)
	if err != .None || !ok || !voice_fields(obj, ..allowed) do return nil, false
	return obj, true
}

voice_decode_provider :: proc(req: Request, p: ^c.Voice_Provider_Config) -> bool {
	obj, ok := voice_body(req, p, "name", "kind", "protocol", "location", "base_path", "auth_style", "auth_name",
		"headers", "tls_verify", "ca_pem", "connect_timeout_ms", "request_timeout_ms", "model", "voice", "language",
		"speed", "sample_rate", "response_format", "extra_json")
	if !ok do return false
	loc, lok := obj["location"].(json.Object)
	if !lok || !voice_fields(loc, "kind", "app_id", "env", "service", "bridge_id", "host", "port", "scheme", "url", "run_from_bridge_id", "allow_plain_http") do return false
	if entries, exists := obj["headers"]; exists && entries != nil {
		headers, array := entries.(json.Array)
		if !array do return false
		for entry in headers {
			h, object := entry.(json.Object)
			if !object || !voice_fields(h, "name", "value", "secret") do return false
		}
	}
	return true
}

voice_decode_profile :: proc(req: Request, p: ^c.Voice_Profile) -> bool {
	obj, ok := voice_body_object(req, 96*1024, "enabled", "stt_provider_id", "tts_provider_id", "language", "voice_by_language",
		"vad", "interrupt_policy", "tool_cue", "auto_hangup_min", "speaker_lock")
	if !ok do return false
	if value, exists := obj["speaker_lock"]; exists {
		lock, object := value.(json.Object)
		if !object || !voice_profile_integer_tokens_fit(req.body) || !voice_speaker_lock_fields(lock) do return false
	}
	if json.unmarshal_string(req.body, p, .JSON, context.temp_allocator) != nil do return false
	if v, exists := obj["vad"]; exists {
		vad, object := v.(json.Object)
		if !object || !voice_fields(vad, "threshold", "min_speech_ms", "silence_ms", "barge_in_ms") do return false
		if value, supplied := vad["barge_in_ms"]; supplied {
			if _, integer := value.(json.Integer); !integer do return false
		} else {
			p.vad.barge_in_ms = c.DEFAULT_VOICE_BARGE_IN_MS
		}
	}
	if lock, exists := obj["speaker_lock"].(json.Object); exists {
		if _, supplied := lock["threshold"]; !supplied do p.speaker_lock.threshold = c.DEFAULT_VOICE_SPEAKER_THRESHOLD
	}
	return true
}

// The generic JSON tree stores integer tokens as i64 and can wrap an
// oversized literal before a range check sees it. Check the original
// lexemes before trusting those parsed values or the typed decoder.
voice_profile_integer_tokens_fit :: proc(body: string) -> bool {
	lexer := json.make_tokenizer(body, .JSON, true)
	for {
		token, err := json.get_token(&lexer)
		if err == .EOF do return true
		if err != .None do return false
		if token.kind == .EOF do return true
		if token.kind != .Integer || len(token.text) < 19 do continue
		// Up to 20 characters fit safely in i128, including any sign.
		if len(token.text) > 20 do return false
		value, ok := strconv.parse_i128(token.text, 10)
		if !ok || value < i128(min(i64)) || value > i128(max(i64)) do return false
	}
}

voice_speaker_lock_fields :: proc(lock: json.Object) -> bool {
	for key, value in lock {
		switch key {
		case "enabled":
			if _, ok := value.(json.Boolean); !ok do return false
		case "model", "enrolled_at":
			if _, ok := value.(json.String); !ok do return false
		case "dim":
			dim, ok := value.(json.Integer)
			if !ok || dim < 0 || dim > c.VOICE_SPEAKER_DIM do return false
		case "threshold", "seconds":
			if !voice_speaker_number(value) do return false
		case "embedding":
			if _, null := value.(json.Null); null do continue // Explicit null clears an enrollment.
			embedding, array := value.(json.Array)
			if !array || len(embedding) > c.VOICE_SPEAKER_DIM do return false
			for component in embedding do if !voice_speaker_number(component) do return false
		case:
			return false
		}
	}
	return true
}

voice_speaker_number :: proc(value: json.Value) -> bool {
	_, float := value.(json.Float)
	_, integer := value.(json.Integer)
	return float || integer
}

voice_wire_provider :: proc(provider: c.Voice_Provider) -> c.Voice_Provider {
	p := provider
	p.connection_revision = voice.connection_revision(provider)
	return p
}

voice_reply :: proc(req: Request, body: $T, status := 200) -> Response {
	return respond_success_typed(body, req.request_id, auth_ctx_server_time(req), status)
}

voice_error :: proc(req: Request, err: d.Domain_Error) -> Response {
	return respond_error(err, req.request_id)
}

voice_commit :: proc(uow: ^r.Unit_Of_Work) -> d.Domain_Error {
	ok, err := r.unit_of_work_commit(uow)
	if ok {
		uow^ = {}
	} else if err.code == .None {
		return d.domain_error(.Internal_Error, "voice registry commit failed")
	}
	return err
}

voice_handler :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Voice_Handlers)(ctx)
	auth, ok, refused := require_auth_any(h.auth, req)
	if !ok do return refused
	if auth.user_id == "" || auth.kind != .Session && auth.kind != .OIDC do return voice_error(req, d.domain_error(.Forbidden, "voice settings require a user session"))
	if req.path == "/api/v1/voice/playback" do return voice_playback_handler(h, req, auth)
	if path_part(req.path, 4) == "discovery" do return voice_discovery_handler(h, req, auth)
	id, action := path_part(req.path, 5), path_part(req.path, 6)
	if (id != "" || action != "") && (!strings.has_prefix(id, "vp_") || !c.voice_token_valid(id, 128)) do return voice_error(req, voice.invalid("invalid voice provider ID"))
	if action == "secrets" do return voice_secrets_handler(h, req, auth, id)
	if action == "test" do return voice_provider_test_handler(h, req, auth, id)
	uow, began, begin_err := r.unit_of_work_begin(h.factory)
	if !began do return voice_error(req, begin_err)
	defer r.unit_of_work_rollback(&uow)
	repo, owner := &uow.repos.voice, auth.user_id
	if path_part(req.path, 4) == "profile" do return voice_profile_handler(&uow, req, owner)
	if req.method == "GET" && id == "" {
		rows, err := repo.list(repo.ctx, owner)
		if err.code != .None do return voice_error(req, err)
		for &row in rows do row = voice_wire_provider(row)
		return voice_reply(req, struct {providers: []c.Voice_Provider}{rows})
	}
	p: c.Voice_Provider
	if id != "" {
		err: d.Domain_Error
		p, err = repo.get(repo.ctx, owner, id)
		if err.code != .None do return voice_error(req, err)
	}
	bad := voice.invalid("the body must match the voice API and contain no unsealed secrets")
	switch req.method {
	case "GET":
		if action == "target" {
			target, err := voice.resolve(uow.repos, auth, p.location)
			if err.code != .None do return voice_error(req, err)
			return voice_reply(req, struct {bridge_id, address, run_id, connection_revision: string, port: int, generation: i64, reseal_required: bool}{target.bridge_id, target.address, target.run_id, voice.connection_revision(p), target.port, target.generation, voice.needs_reseal(p, target)})
		}
		return voice_reply(req, voice_wire_provider(p))
	case "POST", "PUT":
		config := voice.provider_defaults()
		if !voice_decode_provider(req, &config) do return voice_error(req, bad)
		if err := voice.normalize_provider(&config); err.code != .None do return voice_error(req, err)
		if err := voice.validate_location_access(uow.repos, auth, config.location); err.code != .None do return voice_error(req, err)
		create := req.method == "POST"
		stamp := platform.clock_now(h.clock)
		if create {
			p = {id = platform.generate_id(h.ids, "vp_"), owner_user_id = owner, created_at = stamp}
		} else if p.kind != config.kind {
			return voice_error(req, voice.invalid("provider kind cannot be changed"))
		}
		if create || voice.connection_changed(p.config, config) {
			p.connection_revision = platform.generate_id(h.ids, "vpc_")
			// Persist the destination and the fence in the same transaction. The
			// version remains reserved, but an empty bridge cannot satisfy resolve.
			p.secret_bridge_id = ""
			p.last_test = nil
		}
		p.config = config
		p.updated_at = stamp
		if err := repo.put(repo.ctx, p, create); err.code != .None do return voice_error(req, err)
		if err := voice_commit(&uow); err.code != .None do return voice_error(req, err)
		return voice_reply(req, voice_wire_provider(p), 201 if create else 200)
	case "DELETE":
		profile, err := repo.profile(repo.ctx, owner)
		if err.code != .None && err.code != .Not_Found do return voice_error(req, err)
		if profile.stt_provider_id == id || profile.tts_provider_id == id do return voice_error(req, d.domain_error(.Conflict, "provider is in use by voice profile"))
		if derr := repo.remove(repo.ctx, owner, id); derr.code != .None {
		return voice_error(req, derr)
		}
		if cerr := voice_commit(&uow); cerr.code != .None do return voice_error(req, cerr)
		return voice_reply(req, struct {deleted: bool}{true})
	}
	return voice_error(req, voice.invalid("invalid voice operation"))
}

voice_profile_handler :: proc(uow: ^r.Unit_Of_Work, req: Request, owner: string) -> Response {
	repo := &uow.repos.voice
	switch req.method {
	case "GET":
		profile, err := repo.profile(repo.ctx, owner)
		if err.code != .None do return voice_error(req, err)
		// Profiles persisted before this option was introduced have no value.
		if profile.vad.barge_in_ms == 0 do profile.vad.barge_in_ms = c.DEFAULT_VOICE_BARGE_IN_MS
		if profile.speaker_lock.threshold == 0 do profile.speaker_lock.threshold = c.DEFAULT_VOICE_SPEAKER_THRESHOLD
		return voice_reply(req, profile)
	case "PUT":
		profile := voice.profile_defaults()
		if !voice_decode_profile(req, &profile) do return voice_error(req, voice.invalid("invalid voice profile body"))
		if err := voice.validate_profile(repo, owner, profile); err.code != .None do return voice_error(req, err)
		if err := repo.profile_put(repo.ctx, owner, profile); err.code != .None do return voice_error(req, err)
		if err := voice_commit(uow); err.code != .None do return voice_error(req, err)
		return voice_reply(req, profile)
	case "DELETE":
		if err := repo.profile_remove(repo.ctx, owner); err.code != .None do return voice_error(req, err)
		if err := voice_commit(uow); err.code != .None do return voice_error(req, err)
		return voice_reply(req, struct {deleted: bool}{true})
	}
	return voice_error(req, voice.invalid("invalid voice profile operation"))
}

voice_secret_target :: proc(uow: ^r.Unit_Of_Work, auth: c.Auth_Context, id, bridge, revision: string) -> (c.Voice_Provider, d.Domain_Error) {
	repo := &uow.repos.voice
	p, err := repo.get(repo.ctx, auth.user_id, id)
	if err.code != .None do return {}, err
	if voice.connection_revision(p) != revision do return {}, d.domain_error(.Conflict, "voice connection changed; review it and re-enter credentials")
	target, terr := voice.resolve(uow.repos, auth, p.location)
	if terr.code != .None do return {}, terr
	if bridge != target.bridge_id do return {}, d.domain_error(.Conflict, "execution bridge changed; re-enter voice credentials")
	return p, {}
}

voice_secrets_handler :: proc(h: ^Voice_Handlers, req: Request, auth: c.Auth_Context, id: string) -> Response {
	input: c.Voice_Secret_Input
	if _, ok := voice_body(req, &input, "bridge_id", "version", "sealed", "connection_revision"); !ok || !c.voice_token_valid(input.bridge_id, 128) ||
		!c.voice_token_valid(input.connection_revision, 128) ||
		!c.voice_token_valid(input.version, 64) || len(input.sealed) > 64*1024 || !vault.is_armored(input.sealed) {
		return voice_error(req, voice.invalid("expected an opaque sealed voice secret operation"))
	}
	if _, _, _, parsed := vault.envelope_parse(input.sealed, context.temp_allocator); parsed != .Ok {
		return voice_error(req, voice.invalid("invalid vault envelope"))
	}
	i: u32
	for b in transmute([]byte)id do i = (i * 31 + u32(b)) % u32(len(h.secret_locks))
	sync.mutex_lock(&h.secret_locks[i])
	defer sync.mutex_unlock(&h.secret_locks[i])

	{
		uow, ok, err := r.unit_of_work_begin(h.factory)
		if !ok do return voice_error(req, err)
		defer r.unit_of_work_rollback(&uow)
		provider, terr := voice_secret_target(&uow, auth, id, input.bridge_id, input.connection_revision)
		if terr.code != .None do return voice_error(req, terr)
		if provider.secret_version == input.version do return voice_error(req, d.domain_error(.Conflict, "use a fresh voice secret version"))
	}
	command_id := platform.generate_id(h.ids, "cmd_vs_")
	command, jerr := json.marshal(c.Voice_Secret_Command{"voice_secret_put", command_id, id, input.version, input.sealed}, allocator = context.temp_allocator)
	if jerr != nil do return voice_error(req, d.domain_error(.Internal_Error, "voice secret relay encoding failed"))
	reply, received, err := runtime.send_runtime_command_wait(h.bridges, project.Runtime_Command{
		bridge_id = input.bridge_id, command_id = command_id, body_json = string(command),
	}, 10000)
	if !received do return voice_error(req, err)
	defer delete(reply)
	result: c.Voice_Secret_Result
	if json.unmarshal_string(reply, &result, allocator = context.temp_allocator) != nil ||
		result.type != "voice_secret_put_result" || result.command_id != command_id {
		return voice_error(req, d.domain_error(.Internal_Error, "uncorrelated voice secret result"))
		}
	if !result.ok {
		message := "bridge refused voice credentials"
		if result.error == "voice_stale_boot" do message = "bridge restarted; seal credentials again"
		if result.error == "voice_locked" do message = "unlock the execution bridge before saving credentials"
		return voice_error(req, d.domain_error(.Conflict, message))
	}
	uow, began, berr := r.unit_of_work_begin(h.factory)
	if !began do return voice_error(req, berr)
	defer r.unit_of_work_rollback(&uow)
	p, terr := voice_secret_target(&uow, auth, id, input.bridge_id, input.connection_revision)
	if terr.code != .None do return voice_error(req, terr)
	p.secret_bridge_id, p.secret_version = input.bridge_id, input.version
	p.updated_at = platform.clock_now(h.clock)
	repo := &uow.repos.voice
	if err := repo.put(repo.ctx, p, false); err.code != .None do return voice_error(req, err)
	if err := voice_commit(&uow); err.code != .None do return voice_error(req, err)
	return voice_reply(req, voice_wire_provider(p))
}
