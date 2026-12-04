package main

import "core:crypto/hash"
import "core:encoding/hex"
import "core:encoding/json"
import "core:fmt"
import "core:time"
import c "odin_test:contracts"
import channelvault "odin_test:lib/channelvault"
import httpc "odin_test:lib/httpc"
import speech "odin_test:lib/speech"
import ws "odin_test:lib/ws"

bridge_speech_queue: speech.Queue

bridge_voice_test_target :: proc(command: c.Voice_Test_Command) -> (httpc.Url, string) {
	loc := command.config.location
	if loc.kind == "app" {
		app, ok := command.app.?
		if !ok || app.service != loc.service do return {}, "voice_bad_app_target"
		port, reason := app_local_service_port(app.run_id, app.service, app.generation)
		if reason != "" do return {}, reason
		url, err := httpc.url_from_parts("http", "127.0.0.1", port)
		if err != .None do return {}, "voice_bad_app_target"
		return url, ""
	}
	if _, ok := command.app.?; ok do return {}, "voice_bad_app_target"
	url: httpc.Url
	err: httpc.Error
	switch loc.kind {
	case "bridge":
		if loc.bridge_id != bridge_config.daemon_id do return {}, "voice_wrong_target"
		url, err = httpc.url_from_parts(loc.scheme, loc.host, loc.port)
	case "url":
		if loc.run_from_bridge_id != bridge_config.daemon_id do return {}, "voice_wrong_target"
		url, err = httpc.parse_url(loc.url)
		if err == .None && !httpc.url_is_https(url) && !loc.allow_plain_http do return {}, "voice_bad_target"
	case: return {}, "voice_bad_target"
	}
	if err != .None do return {}, "voice_bad_target"
	return url, ""
}

bridge_voice_verified_draft :: proc(command: c.Voice_Test_Command) -> (c.Voice_Provider_Config, string, string) {
	raw := command.draft_config_json
	if len(raw) == 0 || len(raw) > 96*1024 do return {}, "", "voice_bad_request"
	draft := c.voice_provider_defaults()
	if json.unmarshal_string(raw, &draft, allocator = context.temp_allocator) != nil do return {}, "", "voice_bad_request"
	draft = c.voice_discovery_config(draft)
	expected, ee := json.marshal(draft, allocator = context.temp_allocator)
	actual, ae := json.marshal(command.config, allocator = context.temp_allocator)
	if ee != nil || ae != nil || string(actual) != string(expected) do return {}, "", "voice_draft_config_mismatch"

	app, has_app := command.app.?
	if has_app != (draft.location.kind == "app") do return {}, "", "voice_bad_app_target"
	if has_app && (!c.voice_token_valid(app.run_id, 128) || app.generation <= 0 || app.service != draft.location.service) {
		return {}, "", "voice_bad_app_target"
	}
	// This exact framing is shared with voiceCredentials.ts. Bind the resolved
	// run and generation so an app service cannot be swapped on the same bridge.
	variant := fmt.tprintf("%s\n%d\n%s", app.run_id, app.generation, raw)
	buf: [32]byte
	hash.hash_string_to_buffer(.SHA256, variant, buf[:])
	return draft, string(hex.encode(buf[:], context.temp_allocator)), ""
}

bridge_voice_run_provider_test :: proc(command: c.Voice_Test_Command, deadline_ns: i64) -> (res: c.Voice_Test_Result) {
	res.type, res.command_id = "voice_test_result", command.command_id
	if !c.voice_token_valid(command.provider_id, 128) || !speech.bridge_test_input_valid(command) {
		res.error = "voice_bad_request"
		return
	}
	if (command.draft_sealed == "") != (command.draft_config_json == "") {
		res.error = "voice_bad_request"
		return
	}
	p := speech.Provider{config = command.config}
	if command.draft_sealed != "" {
		if command.op != "discover" || command.secret_version != "" {
			res.error = "voice_bad_request"
			return
		}
		draft, digest, mismatch := bridge_voice_verified_draft(command)
		if mismatch != "" {
			res.error = mismatch
			return
		}
		p.config = draft
		secret, err := bridge_voice_open_draft(command.draft_sealed, digest)
		if err != "" {
			res.error = err
			return
		}
		p.secrets = secret
	} else if command.secret_version != "" {
		secret, ok := bridge_voice_load_secrets(command.provider_id, command.secret_version)
		if !ok {
			res.error = "voice_credentials_unavailable"
			return
		}
		p.secrets = secret
	}

	deadline := deadline_ns if deadline_ns > 0 else time.to_unix_nanoseconds(time.now()) + i64(c.VOICE_TEST_TIMEOUT_MS*time.Millisecond)
	budget_left :: proc(deadline: i64) -> time.Duration {
		return time.Duration(deadline-time.to_unix_nanoseconds(time.now())) - 250*time.Millisecond
	}
	if err := speech.queue_acquire(&bridge_speech_queue, .Voice_Note, timeout = min(5*time.Second, budget_left(deadline))); err != "" {
		res.error = string(err)
		return
	}
	defer speech.queue_release(&bridge_speech_queue)
	// Resolve after waiting, immediately before dialing. Do not cache app ports.
	effective := command
	effective.config = p.config
	url, reason := bridge_voice_test_target(effective)
	if reason != "" {
		res.error = reason
		return
	}
	p.url = url
	left := int(budget_left(deadline)/time.Millisecond)
	if left <= 0 {
		res.error = "voice_test_deadline"
		return
	}
	p.config.request_timeout_ms = clamp(p.config.request_timeout_ms, 1, left)
	return speech.run_provider_test(p, command)
}

bridge_hub_handle_voice_test :: proc(conn: ^ws.Connection, text: string) {
	command: c.Voice_Test_Command
	if json.unmarshal_string(text, &command, allocator = context.temp_allocator) != nil || command.command_id == "" do return
	result := bridge_voice_run_provider_test(command, bridge_command_worker_deadline_ns(conn))
	defer if command.playback do channelvault.wipe(result.audio_b64)
	bytes, err := json.marshal(result, allocator = context.temp_allocator)
	defer if command.playback do channelvault.wipe(string(bytes))
	if err == nil && conn != nil do _ = bridge_hub_send(conn, string(bytes))
}
