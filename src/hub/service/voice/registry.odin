package voice

import "core:encoding/json"
import "core:fmt"
import "core:strings"
import c "odin_test:contracts"
import d "odin_test:hub/domain"
import r "odin_test:hub/repository/iface"
import apps "odin_test:hub/service/apps"
import httpc "odin_test:lib/httpc"
import manifest "odin_test:lib/app_manifest"

invalid :: proc(message: string) -> d.Domain_Error {
	return d.domain_error(.Validation_Failed, message)
}

language_valid :: proc(s: string) -> bool {
	if len(s) < 2 || len(s) > 35 do return false
	for part, i in strings.split(s, "-", context.temp_allocator) {
		if len(part) < (2 if i == 0 else 1) || len(part) > 8 do return false
		for b in transmute([]byte)part {
			if !(b >= 'a' && b <= 'z' || b >= 'A' && b <= 'Z' || i > 0 && b >= '0' && b <= '9') do return false
		}
	}
	return true
}

provider_defaults :: proc() -> c.Voice_Provider_Config {
	return c.voice_provider_defaults()
}

profile_defaults :: proc() -> c.Voice_Profile {
	return {language = "auto", interrupt_policy = "cancel", auto_hangup_min = 30,
		vad = {threshold = 0.5, min_speech_ms = 250, silence_ms = 600, barge_in_ms = c.DEFAULT_VOICE_BARGE_IN_MS},
		speaker_lock = {threshold = c.DEFAULT_VOICE_SPEAKER_THRESHOLD}}
}

normalize_provider :: proc(p: ^c.Voice_Provider_Config) -> d.Domain_Error {
	if strings.trim_space(p.name) == "" || !c.voice_field_clean(p.name, 120) do return invalid("invalid voice provider name")
	switch p.kind {
	case "stt":
		if !c.voice_batch_stt_protocol(p.protocol) && !c.voice_realtime_stt_protocol(p.protocol) do return invalid("invalid STT protocol")
	case "tts":
		if p.protocol != "openai-speech" && p.protocol != "elevenlabs-stream-input" do return invalid("invalid TTS protocol")
	case: return invalid("invalid voice provider kind")
	}
	if p.base_path != "" && (!strings.has_prefix(p.base_path, "/") || strings.has_prefix(p.base_path, "//") || strings.contains_any(p.base_path, "?#\\") || !c.voice_field_clean(p.base_path, 1024)) do return invalid("invalid base path")
	switch p.auth_style {
	case "header":
		if !c.voice_header_name_valid(p.auth_name) do return invalid("invalid authentication header")
	case "query":
		if !c.voice_token_valid(p.auth_name, 128) do return invalid("invalid authentication parameter")
	case "token":
		if p.protocol != c.VOICE_STT_DEEPGRAM || p.auth_name != "" do return invalid("invalid Deepgram token authentication")
	case "bearer", "none":
		if p.auth_name != "" do return invalid("unexpected authentication name")
	case: return invalid("invalid authentication style")
	}
	if p.protocol == c.VOICE_STT_ELEVENLABS_REALTIME && (p.auth_style != "header" || !strings.equal_fold(p.auth_name, "xi-api-key")) {
		return invalid("ElevenLabs realtime requires xi-api-key header authentication")
	}
	if len(p.headers) > 32 do return invalid("too many headers")
	for h, i in p.headers {
		if !c.voice_header_name_valid(h.name) || !c.voice_field_clean(h.value, 4096) || h.secret && h.value != "" do return invalid("invalid header or unsealed secret")
		if !h.secret && (strings.equal_fold(h.name, "authorization") || strings.equal_fold(h.name, "cookie") ||
			strings.equal_fold(h.name, "x-api-key") || strings.equal_fold(h.name, "xi-api-key") || p.auth_style == "header" && strings.equal_fold(h.name, p.auth_name)) {
			return invalid("credential headers must be sealed")
		}
		for prior in p.headers[:i] do if strings.equal_fold(prior.name, h.name) do return invalid("duplicate headers")
	}
	if p.connect_timeout_ms < 1 || p.connect_timeout_ms > 120000 || p.request_timeout_ms < p.connect_timeout_ms || p.request_timeout_ms > 600000 do return invalid("invalid provider timeout")
	if !c.voice_field_clean(p.model, 512) || !c.voice_field_clean(p.voice, 512) || p.language != "" && p.language != "auto" && !language_valid(p.language) {
		return invalid("invalid model, voice or language")
	}
	if !(p.speed >= 0.25 && p.speed <= 4) || p.sample_rate < 8000 || p.sample_rate > 192000 || !c.voice_token_valid(p.response_format, 24) {
		return invalid("invalid audio options")
	}
	if len(p.ca_pem) > 32*1024 || p.ca_pem != "" && !strings.contains(p.ca_pem, "-----BEGIN CERTIFICATE-----") {
		return invalid("invalid custom CA")
	}
	if len(p.extra_json) > 16*1024 {
		return invalid("extra body too large")
	}
	extra, err := json.parse_string(p.extra_json, json.DEFAULT_SPECIFICATION, true, context.temp_allocator)
	fields, ok := extra.(json.Object)
	if err != .None || !ok do return invalid("extra body must be a JSON object")
	if p.protocol == "elevenlabs-stream-input" {
		for name in fields {
			if strings.equal_fold(name, "xi_api_key") do return invalid("credential fields must be sealed")
		}
	}
	if p.protocol == c.VOICE_STT_ELEVENLABS || p.protocol == c.VOICE_STT_ELEVENLABS_REALTIME {
		for name in fields {
			if strings.equal_fold(name, "xi_api_key") || strings.equal_fold(name, "xi-api-key") ||
				strings.equal_fold(name, "api_key") || strings.equal_fold(name, "token") {
				return invalid("credential fields must be sealed")
			}
		}
	}
	return normalize_location(&p.location)
}

normalize_location :: proc(loc: ^c.Voice_Location) -> d.Domain_Error {
	switch loc.kind {
	case "app":
		if !c.voice_token_valid(loc.app_id, 128) || !manifest.name_valid(loc.service) || loc.env != "dev" && loc.env != "prod" ||
			loc.bridge_id != "" || loc.host != "" || loc.port != 0 || loc.scheme != "" || loc.url != "" || loc.run_from_bridge_id != "" || loc.allow_plain_http {
			return invalid("invalid app location")
		}
	case "bridge":
		if !c.voice_token_valid(loc.bridge_id, 128) || loc.app_id != "" || loc.env != "" || loc.service != "" ||
			loc.url != "" || loc.run_from_bridge_id != "" || loc.allow_plain_http {
			return invalid("invalid bridge location")
		}
		if loc.host == "" do loc.host = "127.0.0.1"
		if loc.scheme == "" do loc.scheme = "http"
		if !c.voice_field_clean(loc.host, 255) || strings.contains_any(loc.host, "/?#@\\ ") do return invalid("invalid bridge host")
		if _, err := httpc.url_from_parts(loc.scheme, loc.host, loc.port); err != .None {
			return invalid("invalid bridge address")
		}
	case "url":
		if !c.voice_token_valid(loc.run_from_bridge_id, 128) || loc.app_id != "" || loc.env != "" || loc.service != "" ||
			loc.bridge_id != "" || loc.host != "" || loc.port != 0 || loc.scheme != "" {
			return invalid("invalid custom URL location")
		}
		if !c.voice_field_clean(loc.url, 4096) || strings.contains_any(loc.url, "?#\\") ||
			!strings.has_prefix(loc.url, "https://") && !strings.has_prefix(loc.url, "http://") {
			return invalid("invalid custom URL")
		}
		url, err := httpc.parse_url(loc.url)
		if err != .None do return invalid("invalid custom URL")
		if !httpc.url_is_https(url) && !loc.allow_plain_http do return invalid("custom URL requires https or allow_plain_http")
		loc.url = httpc.url_string(url)
	case: return invalid("invalid voice location kind")
	}
	return {}
}

owned_bridge :: proc(repos: ^r.Repositories, owner, id: string) -> d.Domain_Error {
	b, found, err := r.bridge_get_bridge(&repos.bridges, id)
	if err.code != .None do return err
	defer d.bridge_destroy(&b)
	if !found || string(b.owner_user_id) != owner do return d.domain_error(.Not_Found, "voice bridge not found")
	return {}
}

validate_location_access :: proc(repos: ^r.Repositories, auth: c.Auth_Context, loc: c.Voice_Location) -> d.Domain_Error {
	switch loc.kind {
	case "app":
		_, err := apps.endpoint_env(&repos.apps, auth, d.App_ID(loc.app_id), loc.env)
		return err
	case "bridge": return owned_bridge(repos, auth.user_id, loc.bridge_id)
	case "url": return owned_bridge(repos, auth.user_id, loc.run_from_bridge_id)
	}
	return invalid("invalid voice location kind")
}

// Re-resolve from running, generation-matched rows. The public app gateway's
// single exposed process is unrelated to this explicit service selection.
resolve :: proc(repos: ^r.Repositories, auth: c.Auth_Context, loc: c.Voice_Location) -> (c.Voice_Target, d.Domain_Error) {
	if loc.kind != "app" {
		if err := validate_location_access(repos, auth, loc); err.code != .None do return {}, err
		if loc.kind == "url" do return {bridge_id = loc.run_from_bridge_id, address = loc.url}, {}
		url, err := httpc.url_from_parts(loc.scheme, loc.host, loc.port)
		if err != .None do return {}, invalid("invalid bridge address")
		return {bridge_id = loc.bridge_id, address = httpc.url_string(url), port = loc.port}, {}
	}
	target, err := apps.endpoint_resolve(&repos.apps, auth, d.App_ID(loc.app_id), loc.env, loc.service)
	if err.code != .None do return {}, err
	if target.protocol != .HTTP do return {}, invalid("speech app service must use HTTP")
	if berr := owned_bridge(repos, auth.user_id, string(target.bridge_id)); berr.code != .None do return {}, berr
	return {bridge_id = string(target.bridge_id), address = fmt.tprintf("http://127.0.0.1:%d", target.port),
		port = target.port, generation = target.generation, run_id = string(target.run_id)}, {}
}

validate_profile :: proc(repo: ^r.Voice_Repository, owner: string, p: c.Voice_Profile) -> d.Domain_Error {
	if p.language != "auto" && !language_valid(p.language) do return invalid("invalid voice profile language")
	if len(p.voice_by_language) > 100 do return invalid("too many language voices")
	for lang, name in p.voice_by_language {
		if !language_valid(lang) || name == "" || !c.voice_field_clean(name, 512) do return invalid("invalid language voice")
	}
	if p.interrupt_policy != "cancel" && p.interrupt_policy != "queue" do return invalid("invalid interrupt policy")
	if !(p.vad.threshold >= 0 && p.vad.threshold <= 1) || p.vad.min_speech_ms < 0 || p.vad.min_speech_ms > 5000 ||
		p.vad.silence_ms < 1 || p.vad.silence_ms > 10000 ||
		p.vad.barge_in_ms < 1 || p.vad.barge_in_ms > c.MAX_VOICE_BARGE_IN_MS || p.auto_hangup_min < 0 || p.auto_hangup_min > 1440 {
		return invalid("invalid voice profile timing")
	}
	if err := validate_speaker_lock(p.speaker_lock); err.code != .None do return err
	for id, i in ([2]string{p.stt_provider_id, p.tts_provider_id}) {
		if id == "" do continue
		provider, err := repo.get(repo.ctx, owner, id)
		if err.code != .None do return err
		if provider.kind != ("stt" if i == 0 else "tts") do return invalid("provider kind does not match profile role")
	}
	return {}
}

@(private)
validate_speaker_lock :: proc(lock: c.Voice_Speaker_Lock) -> d.Domain_Error {
	if !(lock.threshold > 0 && lock.threshold <= 1) do return invalid("invalid speaker lock threshold")
	if len(lock.embedding) == 0 {
		if lock.enabled || lock.dim != 0 || lock.model != "" || lock.seconds != 0 || lock.enrolled_at != "" {
			return invalid("speaker lock requires an enrollment")
		}
		return {}
	}
	if lock.model != c.VOICE_SPEAKER_MODEL || lock.dim != c.VOICE_SPEAKER_DIM || len(lock.embedding) != lock.dim {
		return invalid("invalid speaker embedding model or dimension")
	}
	if !(lock.seconds >= 25 && lock.seconds <= 60) || lock.enrolled_at == "" || !c.voice_field_clean(lock.enrolled_at, 64) {
		return invalid("invalid speaker enrollment metadata")
	}
	nonzero := false
	for v in lock.embedding {
		// Ordered bounds also reject NaN and both infinities.
		if !(v >= -1 && v <= 1) do return invalid("invalid speaker embedding value")
		nonzero = nonzero || v != 0
	}
	if !nonzero do return invalid("invalid zero speaker embedding")
	return {}
}

// Revoke the old destination's credential binding if any setting changes
// where the adapter connects or how it authenticates that connection.
connection_changed :: proc(a, b: c.Voice_Provider_Config) -> bool {
	return a.location != b.location || a.base_path != b.base_path || a.protocol != b.protocol ||
		a.auth_style != b.auth_style || a.auth_name != b.auth_name ||
		a.tls_verify != b.tls_verify || a.ca_pem != b.ca_pem
}

connection_revision :: proc(provider: c.Voice_Provider) -> string {
	// Pre-revision records use their stable unique ID until the connection changes.
	return provider.connection_revision if provider.connection_revision != "" else provider.id
}

needs_reseal :: proc(provider: c.Voice_Provider, target: c.Voice_Target) -> bool {
	return provider.secret_version != "" && (provider.secret_bridge_id == "" || provider.secret_bridge_id != target.bridge_id)
}
