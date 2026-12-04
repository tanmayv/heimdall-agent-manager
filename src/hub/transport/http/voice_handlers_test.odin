#+private file
package http

import "core:encoding/json"
import "core:encoding/base64"
import "core:fmt"
import "core:net"
import "base:runtime"
import "core:thread"
import "core:time"
import "core:strings"
import "core:testing"
import c "odin_test:contracts"
import r "odin_test:hub/repository/iface"
import sqlite "odin_test:hub/repository/sqlite"
import project "odin_test:hub/service/project"
import bridge_runtime "odin_test:hub/service/bridge_runtime"
import vault "odin_test:lib/vault"
import speech "odin_test:lib/speech"
import fake "odin_test:lib/speech/testengine"
import httpc "odin_test:lib/httpc"
import ws "odin_test:lib/ws"
import voice "odin_test:hub/service/voice"

Voice_Fixture :: struct {
	wire: ^wire_fixture,
	repos: r.Repositories,
	impl: sqlite.SQLite_Unit_Of_Work_Factory,
	factory: r.Unit_Of_Work_Factory,
	h: Voice_Handlers,
	router: Router,
	other: []c.HTTP_Header,
}

voice_setup :: proc(t: ^testing.T, f: ^Voice_Fixture) {
	f.wire = wire_setup(t, "voice")
	f.repos.bridges = f.wire.br_repo
	f.repos.voice = sqlite.new_voice_repository(&f.wire.conn)
	f.factory = sqlite.new_unit_of_work_factory(&f.impl, &f.wire.conn, &f.repos)
	f.h = {auth = &f.wire.auth_svc, factory = &f.factory, ids = &f.wire.ids, clock = &f.wire.clock}
	f.router = new_router()
	router_add_voice(&f.router, &f.h)
	f.other = http_test_login(t, &f.wire.auth_svc, "voice_other")
}

voice_down :: proc(f: ^Voice_Fixture) {
	router_free(&f.router)
	wire_teardown(f.wire)
}

voice_send :: proc(f: ^Voice_Fixture, method, path, body: string, other := false) -> Response {
	return router_dispatch(&f.router, {method = method, path = fmt.tprintf("/api/v1/voice/%s", path),
		body = body, request_id = "voice-test", remote_addr = "127.0.0.1:4444",
		headers = f.other if other else f.wire.user_headers})
}

voice_call :: proc(t: ^testing.T, f: ^Voice_Fixture, method, path: string, body := "", status := 200, other := false, loc := #caller_location) -> json.Object {
	resp := voice_send(f, method, path, body, other)
	testing.expectf(t, resp.status == status, "%s %s: expected %d, got %d %s", method, path, status, resp.status, resp.body, loc = loc)
	raw, _ := json.parse_string(resp.body, allocator = context.temp_allocator)
	out, _ := raw.(json.Object)
	data, _ := out["data"].(json.Object)
	return data
}

make_provider :: proc(name, bridge: string, extra := "") -> string {
	return strings.concatenate({`{"name":"`, name, `","kind":"stt","protocol":"openai-transcriptions","location":{"kind":"bridge","bridge_id":"`, bridge, `","port":8770}`, extra, `}`})
}


@(test)
test_voice_discovery_owns_draft_destination_and_does_not_save :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	f: Voice_Fixture
	voice_setup(t, &f)
	defer voice_down(&f)
	defer voice_handlers_destroy(&f.h)
	send :: proc(t: ^testing.T, f: ^Voice_Fixture, path: string, draft: Voice_Discovery_Input, status: int, other := false) -> json.Object {
		bytes, err := json.marshal(draft, allocator = context.temp_allocator)
		if !testing.expect(t, err == nil) do return nil
		return voice_call(t, f, "POST", path, string(bytes), status, other)
	}
	config := make_provider("", f.wire.bridge_pin, `,"model":"","voice":""`)
	target := send(t, &f, "discovery/target", {config_json = config}, 200)
	testing.expect_value(t, target["bridge_id"].(json.String), json.String(f.wire.bridge_pin))
	send(t, &f, "discovery/target", {config_json = config}, 404, true)
	send(t, &f, "discovery/target", {config_json = make_provider("", f.wire.bridge_foreign)}, 404)
	send(t, &f, "discovery/target", {config_json = make_provider("", f.wire.bridge_pin, `,"api_key":"unsealed"`)}, 400)
	send(t, &f, "discovery", {config_json = config, bridge_id = f.wire.bridge_pin, sealed = "unsealed"}, 400)
	empty := voice_call(t, &f, "GET", "providers")
	items, _ := empty["providers"].(json.Array)
	testing.expect_value(t, len(items), 0)
	row := voice_call(t, &f, "POST", "providers", make_provider("Saved", f.wire.bridge_pin), 201)
	id, ok := row["id"].(json.String)
	if !testing.expect(t, ok) do return
	send(t, &f, "discovery/target", {config_json = make_provider("", f.wire.bridge_foreign), provider_id = string(id)}, 404, true)

	// The same session can deliver a valid new draft to the owned execution bridge.
	registry: project.Bridge_Runtime_Registry
	f.h.bridges = &registry
	defer project.bridge_runtime_registry_destroy(&registry)
	bridge_id := f.wire.bridge_pin
	_, _, _ = bridge_runtime.runtime_accept_hello(&registry, bridge_id, bridge_runtime.PROTOCOL_VERSION, "")
	listener, le := net.listen_tcp({address = net.IP4_Loopback, port = 0})
	if !testing.expect(t, le == nil) do return
	defer net.close(listener)
	endpoint, _ := net.bound_endpoint(listener)
	client, de := net.dial_tcp(endpoint)
	if !testing.expect(t, de == nil) do return
	defer net.close(client)
	hub, _, ae := net.accept_tcp(listener)
	if !testing.expect(t, ae == nil) do return
	defer net.close(hub)
	gen := project.bridge_runtime_registry_generation(&registry, bridge_id)
	project.bridge_runtime_registry_set_command_socket(&registry, bridge_id, hub, gen)
	defer project.bridge_runtime_registry_mark_offline(&registry, bridge_id, gen)
	reader := bridge_ws_reader_make(client)
	defer bridge_ws_reader_destroy(&reader)

	probe :: proc(t: ^testing.T, f: ^Voice_Fixture, registry: ^project.Bridge_Runtime_Registry, reader: ^Bridge_WS_Reader,
		bridge_id, config, id, stored_version: string, gen: int, sealed := "") {
		draft := Voice_Discovery_Input{config_json = config, provider_id = id, sealed = sealed}
		if sealed != "" do draft.bridge_id = bridge_id
		body, _ := json.marshal(draft, allocator = context.temp_allocator)
		job := Voice_Relay_Job{fixture = f, path = "discovery", body = string(body)}
		worker := thread.create_and_start_with_data(&job, proc(data: rawptr) {
			context.allocator = context.temp_allocator
			j := (^Voice_Relay_Job)(data)
			resp := voice_send(j.fixture, "POST", j.path, j.body)
			j.status = resp.status
			j.response = strings.clone(resp.body, runtime.default_allocator())
		})
		frame, got, _ := bridge_ws_read_frame(reader, 5*time.Second)
		command: c.Voice_Test_Command
		replied := false
		if testing.expect(t, got && json.unmarshal_string(frame, &command, allocator = context.temp_allocator) == nil) {
			testing.expect_value(t, command.op, "discover")
			testing.expect_value(t, command.provider_id, id if id != "" else "voice_discovery")
			testing.expect_value(t, command.secret_version, stored_version)
			testing.expect_value(t, command.draft_sealed, sealed)
			testing.expect_value(t, command.draft_config_json, config if sealed != "" else "")
			testing.expect_value(t, command.config.location.port, 8770)
			res, _ := json.marshal(c.Voice_Test_Result{type = "voice_test_result", command_id = command.command_id,
				ok = true, models = {{id = "fixture-stt"}}}, allocator = context.temp_allocator)
			replied = bridge_runtime.runtime_command_result_for_connection(registry, bridge_id, gen, command.command_id, string(res))
		}
		if !testing.expect(t, replied) do project.bridge_runtime_registry_mark_offline(registry, bridge_id, gen)
		thread.join(worker)
		thread.destroy(worker)
		defer delete(job.response, runtime.default_allocator())
		testing.expect_value(t, job.status, 200)
		testing.expect(t, strings.contains(job.response, "fixture-stt"))
	}
	probe(t, &f, &registry, &reader, bridge_id, config, "", "", gen)
	// The Hub passes the exact original bytes and does not introduce a digest
	// that could disagree with the configuration actually used by the bridge.
	material: [32]byte
	vid: vault.Vault_Id
	nonce: [vault.NONCE_BYTES]byte
	vid[0] = 1
	sealed, sealed_ok := vault.seal_with_nonce(transmute([]byte)string("fixture"), material[:], vid, 1, nonce[:], context.temp_allocator)
	if !testing.expect(t, sealed_ok) do return
	probe(t, &f, &registry, &reader, bridge_id, config, "", "", gen, sealed)

	// A draft may not use a stored seal at a new address, even on the same bridge.
	{
		uow, began, _ := r.unit_of_work_begin(&f.factory)
		if !testing.expect(t, began) do return
		defer r.unit_of_work_rollback(&uow)
		repo := &uow.repos.voice
		provider, err := repo.get(repo.ctx, string(f.wire.owner), string(id))
		if !testing.expect(t, err.code == .None) do return
		provider.secret_version, provider.secret_bridge_id = "v1", f.wire.bridge_pin
		if !testing.expect(t, repo.put(repo.ctx, provider, false).code == .None) do return
		if !testing.expect(t, voice_commit(&uow).code == .None) do return
	}
	probe(t, &f, &registry, &reader, bridge_id, config, string(id), "v1", gen)
	send(t, &f, "discovery", {config_json = make_provider("", f.wire.bridge_pin, `,"base_path":"/other"`), provider_id = string(id)}, 409)
	saved := voice_call(t, &f, "GET", fmt.tprintf("providers/%s", id))
	stored, _ := saved["config"].(json.Object)
	testing.expect_value(t, stored["base_path"].(json.String), json.String("/v1"))
	testing.expect_value(t, saved["secret_version"].(json.String), json.String("v1"))
}

@(test)
test_voice_profile_barge_in_window_round_trip :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	f: Voice_Fixture
	voice_setup(t, &f)
	defer voice_down(&f)
	// A legacy profile update omits barge_in_ms but can still save and dial.
	legacy := voice_call(t, &f, "PUT", "profile", `{"vad":{"threshold":0.5,"min_speech_ms":250,"silence_ms":600}}`)
	testing.expect_value(t, legacy["vad"].(json.Object)["barge_in_ms"].(json.Float), json.Float(1500))
	voice_call(t, &f, "PUT", "profile", `{"vad":{"silence_ms":600,"barge_in_ms":2400}}`)
	for invalid in ([]string{"0", "10001", "null", "1500.5"}) {
		body := fmt.tprintf(`{"vad":{"silence_ms":600,"barge_in_ms":%s}}`, invalid)
		voice_call(t, &f, "PUT", "profile", body, 400)
	}
	saved := voice_call(t, &f, "GET", "profile")
	testing.expect_value(t, saved["vad"].(json.Object)["barge_in_ms"].(json.Float), json.Float(2400))
}

@(test)
test_voice_profile_speaker_lock_round_trip :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	f: Voice_Fixture
	voice_setup(t, &f)
	defer voice_down(&f)

	voice_call(t, &f, "PUT", "profile", `{"language":"en"}`)
	// Recreate a row written before the speaker_lock field existed.
	testing.expect(t, sqlite.exec(&f.wire.conn,
		"UPDATE voice_profiles SET record_json=json_remove(record_json,'$.speaker_lock');"))
	legacy := voice_call(t, &f, "GET", "profile")
	defaults := legacy["speaker_lock"].(json.Object)
	testing.expect_value(t, legacy["language"].(json.String), json.String("en"))
	testing.expect_value(t, defaults["enabled"].(json.Boolean), json.Boolean(false))
	testing.expect_value(t, defaults["threshold"].(json.Float), json.Float(0.65))

	vector := make([]f32, c.VOICE_SPEAKER_DIM)
	vector[0], vector[1] = 0.6, -0.8
	profile := voice.profile_defaults()
	profile.speaker_lock = {enabled = true, threshold = 0.71, model = c.VOICE_SPEAKER_MODEL,
		dim = c.VOICE_SPEAKER_DIM, embedding = vector, seconds = 27.5, enrolled_at = "2026-12-04T07:00:00Z"}
	body, err := json.marshal(profile, allocator = context.temp_allocator)
	if !testing.expect(t, err == nil) do return
	voice_call(t, &f, "PUT", "profile", string(body))

	for bad in ([]string{
		`{"enabled":true}`,
		`{"threshold":0}`,
		`{"threshold":null}`,
		`{"audio":[1,2]}`,
		`{"dim":1,"embedding":[1]}`,
		`{"dim":512,"embedding":[1]}`,
		`{"embedding":[null]}`,
		`{"embedding":[1e999]}`,
		`{"embedding":[NaN]}`,
		fmt.tprintf(`{"embedding":[%s0]}`, strings.repeat("0,", c.VOICE_SPEAKER_DIM, context.temp_allocator)),
	}) {
		voice_call(t, &f, "PUT", "profile", fmt.tprintf(`{"speaker_lock":%s}`, bad), 400)
	}
	for invalid_value in ([]string{"3e38", "1e39", "-1e999", "340282366920938463463374607431768211456", "null"}) {
		// Keep the size and metadata valid so only the bad component can fail.
		zeros := strings.repeat(",0", c.VOICE_SPEAKER_DIM - 2, context.temp_allocator)
		voice_call(t, &f, "PUT", "profile", fmt.tprintf(
			`{"speaker_lock":{"enabled":true,"model":"%s","dim":%d,"seconds":27.5,"enrolled_at":"2026-12-04T07:00:00Z","embedding":[0.6,%s%s]}}`,
			c.VOICE_SPEAKER_MODEL, c.VOICE_SPEAKER_DIM, invalid_value, zeros), 400)
	}

	// The decoder must reject coercion and overflow before persistence, even
	// when the rest of the enrollment (including all 512 components) is valid.
	for malformed in ([]struct{from, to: string}{
		{`"dim":512`, `"dim":"512"`},
		{`"dim":512`, `"dim":512.0`},
		{`"dim":512`, `"dim":4294967808`}, // 2^32 + 512
		{`"dim":512`, `"dim":18446744073709552128`}, // 2^64 + 512
		{`"dim":512`, `"dim":340282366920938463463374607431768211968`}, // 2^128 + 512
		{`"threshold":0.71`, `"threshold":"0.71"`},
		{`"seconds":27.5`, `"seconds":"27.5"`},
	}) {
		// Change the timestamp too so a GET catches an accidental overwrite.
		bad, replaced := strings.replace_all(string(body), malformed.from, malformed.to, context.temp_allocator)
		if !testing.expectf(t, replaced && bad != string(body), "fixture is missing %s", malformed.from) do return
		bad, _ = strings.replace_all(bad, profile.speaker_lock.enrolled_at, "2026-12-04T08:00:00Z", context.temp_allocator)
		resp := voice_send(&f, "PUT", "profile", bad)
		testing.expectf(t, resp.status == 400, "%s: expected PUT 400, got %d", malformed.to, resp.status)
	}

	saved := voice_call(t, &f, "GET", "profile")
	lock := saved["speaker_lock"].(json.Object)
	testing.expect_value(t, lock["enabled"].(json.Boolean), json.Boolean(true))
	testing.expect_value(t, lock["threshold"].(json.Float), json.Float(0.71))
	testing.expect_value(t, lock["model"].(json.String), json.String(c.VOICE_SPEAKER_MODEL))
	testing.expect_value(t, lock["dim"].(json.Float), json.Float(c.VOICE_SPEAKER_DIM))
	testing.expect_value(t, lock["seconds"].(json.Float), json.Float(27.5))
	testing.expect_value(t, lock["enrolled_at"].(json.String), json.String("2026-12-04T07:00:00Z"))
	saved_vector := lock["embedding"].(json.Array)
	if !testing.expect(t, len(saved_vector) == c.VOICE_SPEAKER_DIM) do return
	testing.expect(t, abs(f64(saved_vector[1].(json.Float)) + 0.8) < 1e-6)
	voice_call(t, &f, "GET", "profile", status = 404, other = true)

	voice_call(t, &f, "PUT", "profile", `{"speaker_lock":{"enabled":false,"dim":0,"embedding":null,"seconds":0}}`)
	cleared := voice_call(t, &f, "GET", "profile")
	cleared_lock := cleared["speaker_lock"].(json.Object)
	testing.expect_value(t, cleared_lock["enabled"].(json.Boolean), json.Boolean(false))
	testing.expect_value(t, cleared_lock["threshold"].(json.Float), json.Float(0.65))
	testing.expect_value(t, len(cleared_lock["embedding"].(json.Array)), 0)
}

@(test)
test_voice_registry_crud_and_owner_scope :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	f: Voice_Fixture
	voice_setup(t, &f)
	defer voice_down(&f)
	row := voice_call(t, &f, "POST", "providers", make_provider("Speech", f.wire.bridge_pin), 201)
	id, ok := row["id"].(json.String)
	if !testing.expect(t, ok && id != "") do return
	path := fmt.tprintf("providers/%s", id)
	config, has_config := row["config"].(json.Object)
	if testing.expect(t, has_config) {
		body, jerr := json.marshal(config, allocator = context.temp_allocator)
		if testing.expect(t, jerr == nil) do voice_call(t, &f, "PUT", path, string(body))
	}
	binding := strings.concatenate({`{"stt_provider_id":"`, string(id), `","voice_by_language":{"hi":"hindi-voice"}}`})
	voice_call(t, &f, "GET", path, status = 404, other = true)
	voice_call(t, &f, "PUT", path, make_provider("Foreign edit", f.wire.bridge_foreign), 404, true)
	voice_call(t, &f, "DELETE", path, status = 404, other = true)
	empty := voice_call(t, &f, "GET", "providers", other = true)
	items, _ := empty["providers"].(json.Array)
	testing.expect(t, len(items) == 0)
	voice_call(t, &f, "PUT", "profile", binding, 404, true)
	voice_call(t, &f, "PUT", "profile", strings.concatenate({`{"tts_provider_id":"`, string(id), `"}`}), 400)
	voice_call(t, &f, "PUT", "profile", binding)
	profile := voice_call(t, &f, "GET", "profile")
	testing.expect_value(t, profile["language"].(json.String), json.String("auto"))
	voice_call(t, &f, "GET", "profile", status = 404, other = true)
	voice_call(t, &f, "DELETE", path, status = 409)
	voice_call(t, &f, "PUT", path, make_provider("renamed", f.wire.bridge_alt))
	target := voice_call(t, &f, "GET", strings.concatenate({path, "/target"}))
	testing.expect_value(t, target["bridge_id"].(json.String), json.String(f.wire.bridge_alt))
	testing.expect(t, strings.contains(string(target["address"].(json.String)), "127.0.0.1:8770"))
	voice_call(t, &f, "DELETE", "profile")
	voice_call(t, &f, "DELETE", path)
	voice_call(t, &f, "GET", path, status = 404)
}

@(test)
test_voice_registry_validates_locations_and_seals :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	f: Voice_Fixture
	voice_setup(t, &f)
	defer voice_down(&f)
	voice_call(t, &f, "POST", "providers", make_provider("no access", f.wire.bridge_foreign), 404)
	voice_call(t, &f, "POST", "providers", make_provider("not sealed", f.wire.bridge_pin, ",\"api_key\":\"plaintext\""), 400)
	voice_call(t, &f, "POST", "providers", make_provider("not sealed", f.wire.bridge_pin, ",\"headers\":[{\"name\":\"X-Private\",\"value\":\"plaintext\",\"secret\":true}]"), 400)
	url_case :: proc(bridge, url, allow: string) -> string {
		return strings.concatenate({`{"name":"remote","kind":"tts","protocol":"openai-speech","location":{"kind":"url","run_from_bridge_id":"`, bridge, `","url":"`, url, `","allow_plain_http":`, allow, `}}`})
	}
	voice_call(t, &f, "POST", "providers", url_case(f.wire.bridge_pin, "http://speaker.test", "false"), 400)
	voice_call(t, &f, "POST", "providers", url_case(f.wire.bridge_pin, "https://key@speaker.test", "false"), 400)
	voice_call(t, &f, "POST", "providers", url_case(f.wire.bridge_pin, "http://speaker.test", "true"), 201)
	row := voice_call(t, &f, "POST", "providers", make_provider("Speech", f.wire.bridge_pin), 201)
	id, ok := row["id"].(json.String)
	if !testing.expect(t, ok && id != "") do return
	path := fmt.tprintf("providers/%s", id)
	voice_call(t, &f, "PUT", strings.concatenate({path, "/secrets"}), "{\"sealed\":\"plaintext\"}", 400)

	// Model a bridge acknowledgement without starting the actual bridge. The REST
	// resolve and write paths below must fence this version after changing bridges.
	uow, began, _ := r.unit_of_work_begin(&f.factory)
	if !testing.expect(t, began) do return
	repo := &uow.repos.voice
	p, err := repo.get(repo.ctx, string(f.wire.owner), string(id))
	testing.expect(t, err.code == .None)
	p.secret_bridge_id, p.secret_version = f.wire.bridge_pin, "v1"
	testing.expect(t, repo.put(repo.ctx, p, false).code == .None)
	testing.expect(t, voice_commit(&uow).code == .None)
	voice_call(t, &f, "PUT", path, make_provider("moved", f.wire.bridge_alt))
	target := voice_call(t, &f, "GET", strings.concatenate({path, "/target"}))
	testing.expect_value(t, target["reseal_required"].(json.Boolean), json.Boolean(true))
}

Voice_Relay_Job :: struct {
	fixture: ^Voice_Fixture,
	path, body, response: string,
	status: int,
}

voice_relay_worker :: proc(th: ^thread.Thread) {
	context.allocator = context.temp_allocator
	job := (^Voice_Relay_Job)(th.data)
	resp := voice_send(job.fixture, "PUT", job.path, job.body)
	job.status = resp.status
	job.response = strings.clone(resp.body, runtime.default_allocator())
}

@(test)
test_voice_registry_relays_only_opaque_secrets :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	f: Voice_Fixture
	voice_setup(t, &f)
	defer voice_down(&f)
	bridge_id := f.wire.bridge_pin
	row := voice_call(t, &f, "POST", "providers", make_provider("Speech", bridge_id), 201)
	id, ok := row["id"].(json.String)
	if !testing.expect(t, ok && id != "") do return

	registry: project.Bridge_Runtime_Registry
	f.h.bridges = &registry
	defer project.bridge_runtime_registry_destroy(&registry)
	_, _, _ = bridge_runtime.runtime_accept_hello(&registry, bridge_id, bridge_runtime.PROTOCOL_VERSION, "")
	listener, listen_err := net.listen_tcp(net.Endpoint{address = net.IP4_Loopback, port = 0})
	if !testing.expect(t, listen_err == nil) do return
	defer net.close(listener)
	endpoint, _ := net.bound_endpoint(listener)
	client, dial_err := net.dial_tcp(net.Endpoint{address = net.IP4_Loopback, port = endpoint.port})
	if !testing.expect(t, dial_err == nil) do return
	defer net.close(client)
	hub, _, accept_err := net.accept_tcp(listener)
	if !testing.expect(t, accept_err == nil) do return
	defer net.close(hub)
	gen := project.bridge_runtime_registry_generation(&registry, bridge_id)
	project.bridge_runtime_registry_set_command_socket(&registry, bridge_id, hub, gen)
	defer project.bridge_runtime_registry_mark_offline(&registry, bridge_id, gen)

	material: [32]byte
	vid: vault.Vault_Id
	vid[0] = 1
	nonce: [vault.NONCE_BYTES]byte
	sentinel :: "fake-browser-plaintext"
	sealed, sealed_ok := vault.seal_with_nonce(transmute([]byte)string(sentinel), material[:], vid, 1, nonce[:], context.temp_allocator)
	if !testing.expect(t, sealed_ok) do return

	path := fmt.tprintf("providers/%s", id)
	secret_path := fmt.tprintf("%s/secrets", path)
	revision := string(row["connection_revision"].(json.String))
	if !testing.expect(t, revision != "") do return
	secret_body :: proc(bridge, version, sealed, rev: string) -> string {
		body, _ := json.marshal(c.Voice_Secret_Input{bridge, version, sealed, rev}, allocator = context.temp_allocator)
		return string(body)
	}
	body := secret_body(bridge_id, "v1", sealed, revision)
	voice_call(t, &f, "PUT", secret_path, body, 404, true)
	job := Voice_Relay_Job{fixture = &f, path = secret_path, body = body}
	worker := thread.create(voice_relay_worker)
	worker.data = &job
	thread.start(worker)
	reader := bridge_ws_reader_make(client)
	defer bridge_ws_reader_destroy(&reader)
	frame, received, _ := bridge_ws_read_frame(&reader, 5*time.Second)
	if testing.expect(t, received, "Hub sent a sealed voice command") {
		testing.expect_value(t, json_string(frame, "type"), "voice_secret_put")
		testing.expect_value(t, json_string(frame, "sealed"), sealed)
		testing.expect_value(t, json_string(frame, "provider_id"), string(id))
		testing.expect_value(t, json_string(frame, "version"), "v1")
		testing.expect(t, !strings.contains(frame, sentinel))
		cmd := json_string(frame, "command_id")
		response := fmt.tprintf("{{\"type\":\"voice_secret_put_result\",\"command_id\":\"%s\",\"ok\":true}}", cmd)
		testing.expect(t, bridge_runtime.runtime_command_result_for_connection(&registry, bridge_id, gen, cmd, response))
	} else {
		project.bridge_runtime_registry_mark_offline(&registry, bridge_id, gen)
	}
	thread.join(worker)
	thread.destroy(worker)
	defer delete(job.response, runtime.default_allocator())
	testing.expectf(t, job.status == 200, "%d %s", job.status, job.response)
	testing.expect(t, !strings.contains(job.response, sealed))
	got := voice_call(t, &f, "GET", path)
	testing.expect_value(t, got["secret_version"].(json.String), json.String("v1"))
	testing.expect_value(t, got["secret_bridge_id"].(json.String), json.String(bridge_id))
	resp := voice_send(&f, "GET", path, "")
	testing.expect(t, !strings.contains(resp.body, sealed) && !strings.contains(resp.body, sentinel))
	// The bridge can persist v2 and disconnect before returning its result.
	// Do not publish that version just because the command was sent.
	renamed := voice_call(t, &f, "PUT", path, make_provider("Friendly name", bridge_id))
	testing.expect_value(t, string(renamed["connection_revision"].(json.String)), revision)
	testing.expect_value(t, renamed["secret_bridge_id"].(json.String), json.String(bridge_id))
	second_body := secret_body(bridge_id, "v2", sealed, revision)
	interrupted := Voice_Relay_Job{fixture = &f, path = secret_path, body = second_body}
	retry_worker := thread.create(voice_relay_worker)
	retry_worker.data = &interrupted
	thread.start(retry_worker)
	second_frame, second_received, _ := bridge_ws_read_frame(&reader, 5*time.Second)
	if testing.expect(t, second_received) do testing.expect_value(t, json_string(second_frame, "version"), "v2")
	project.bridge_runtime_registry_mark_offline(&registry, bridge_id, gen)
	thread.join(retry_worker)
	thread.destroy(retry_worker)
	defer delete(interrupted.response, runtime.default_allocator())
	testing.expect(t, interrupted.status >= 400 && strings.contains(interrupted.response, "bridge_offline"))
	after_disconnect := voice_call(t, &f, "GET", path)
	testing.expect_value(t, after_disconnect["secret_version"].(json.String), json.String("v1"))

	// Moving to a different endpoint on the same bridge must fence the active
	// bundle even when the next write cannot reach the bridge.
	moved, _ := strings.replace_all(make_provider("New endpoint", bridge_id), "8770", "8771", context.temp_allocator)
	voice_call(t, &f, "PUT", path, moved)
	after_move := voice_call(t, &f, "GET", path)
	testing.expect_value(t, after_move["secret_bridge_id"].(json.String), json.String(""))
	pending := voice_call(t, &f, "GET", fmt.tprintf("%s/target", path))
	testing.expect_value(t, pending["reseal_required"].(json.Boolean), json.Boolean(true))
	new_revision := string(pending["connection_revision"].(json.String))
	testing.expect(t, new_revision != "" && new_revision != revision)
	stale := voice_send(&f, "PUT", secret_path, second_body)
	testing.expect_value(t, stale.status, 409)
	testing.expect(t, strings.contains(stale.body, "voice connection changed"))
	replacement := voice_send(&f, "PUT", secret_path, secret_body(bridge_id, "v3", sealed, new_revision))
	testing.expect(t, replacement.status >= 400 && strings.contains(replacement.body, "bridge_offline"))
	test_path := fmt.tprintf("%s/test", path)
	test_after_failure := voice_send(&f, "POST", test_path, `{"op":"health"}`)
	testing.expect_value(t, test_after_failure.status, 409)
	testing.expect(t, strings.contains(test_after_failure.body, "re-enter voice credentials"))

	// Reconnect the isolated fake and acknowledge a write only after a second
	// client changes the port again. The late acknowledgement cannot rebind it.
	new_client, reconnect_err := net.dial_tcp(net.Endpoint{address = net.IP4_Loopback, port = endpoint.port})
	if !testing.expect(t, reconnect_err == nil) do return
	defer net.close(new_client)
	new_hub, _, reconnect_accept_err := net.accept_tcp(listener)
	if !testing.expect(t, reconnect_accept_err == nil) do return
	defer net.close(new_hub)
	_, accepted, hello_err := bridge_runtime.runtime_accept_hello(&registry, bridge_id, bridge_runtime.PROTOCOL_VERSION, "")
	if !testing.expect(t, accepted && hello_err.code == .None) do return
	gen = project.bridge_runtime_registry_generation(&registry, bridge_id)
	project.bridge_runtime_registry_set_command_socket(&registry, bridge_id, new_hub, gen)
	defer project.bridge_runtime_registry_mark_offline(&registry, bridge_id, gen)
	new_reader := bridge_ws_reader_make(new_client)
	defer bridge_ws_reader_destroy(&new_reader)
	pending_job := Voice_Relay_Job{fixture = &f, path = secret_path, body = secret_body(bridge_id, "v4", sealed, new_revision)}
	late_worker := thread.create(voice_relay_worker)
	late_worker.data = &pending_job
	thread.start(late_worker)
	late_frame, late_received, _ := bridge_ws_read_frame(&new_reader, 5*time.Second)
	if testing.expect(t, late_received) {
		testing.expect_value(t, json_string(late_frame, "version"), "v4")
		moved_again, _ := strings.replace_all(moved, "8771", "8772", context.temp_allocator)
		voice_call(t, &f, "PUT", path, moved_again)
		cmd := json_string(late_frame, "command_id")
		response := fmt.tprintf("{{\"type\":\"voice_secret_put_result\",\"command_id\":\"%s\",\"ok\":true}}", cmd)
		if !testing.expect(t, bridge_runtime.runtime_command_result_for_connection(&registry, bridge_id, gen, cmd, response)) {
			project.bridge_runtime_registry_mark_offline(&registry, bridge_id, gen)
		}
	} else {
		project.bridge_runtime_registry_mark_offline(&registry, bridge_id, gen)
	}
	thread.join(late_worker)
	thread.destroy(late_worker)
	defer delete(pending_job.response, runtime.default_allocator())
	testing.expect_value(t, pending_job.status, 409)
	testing.expect(t, strings.contains(pending_job.response, "voice connection changed"))
	still_fenced := voice_call(t, &f, "GET", path)
	testing.expect_value(t, still_fenced["secret_version"].(json.String), json.String("v1"))
	testing.expect_value(t, still_fenced["secret_bridge_id"].(json.String), json.String(""))
	still_unsafe := voice_send(&f, "POST", test_path, `{"op":"health"}`)
	testing.expect_value(t, still_unsafe.status, 409)
	testing.expect(t, strings.contains(still_unsafe.body, "re-enter voice credentials"))

	voice_call(t, &f, "PUT", path, make_provider("Moved", f.wire.bridge_alt))
	voice_call(t, &f, "PUT", secret_path, body, 409)
}

@(test)
test_voice_provider_test_routes_audio_through_execution_bridge :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	f: Voice_Fixture
	voice_setup(t, &f)
	defer voice_down(&f)

	engine: fake.Engine
	if !testing.expect(t, fake.start(&engine, `{"text":"Fixture transcript","language":"en"}`)) do return
	defer fake.destroy(&engine)
	bridge_id := f.wire.bridge_pin
	config := strings.concatenate({`{"name":"Fake","kind":"stt","protocol":"openai-transcriptions","model":"fixture","location":{"kind":"bridge","bridge_id":"`, bridge_id,
		`","port":`, fmt.tprintf("%d", engine.port), `}}`})
	row := voice_call(t, &f, "POST", "providers", config, 201)
	id, ok := row["id"].(json.String)
	if !testing.expect(t, ok && id != "") do return
	path := fmt.tprintf("providers/%s/test", id)
	bad_clip, _ := base64.encode(fake.wav(11), allocator = context.temp_allocator)
	bad, _ := json.marshal(c.Voice_Test_Input{op = "stt", audio_b64 = bad_clip}, allocator = context.temp_allocator)
	voice_call(t, &f, "POST", path, string(bad), 400)
	voice_call(t, &f, "POST", path, `{"op":"tts","text":"wrong provider"}`, 400)
	voice_call(t, &f, "POST", path, `{"op":"health","address":"injected"}`, 400)
	good_clip, _ := base64.encode(fake.wav(1), allocator = context.temp_allocator)
	req, _ := json.marshal(c.Voice_Test_Input{op = "stt", audio_b64 = good_clip}, allocator = context.temp_allocator)
	voice_call(t, &f, "POST", path, string(req), 404, true)

	registry: project.Bridge_Runtime_Registry
	f.h.bridges = &registry
	defer project.bridge_runtime_registry_destroy(&registry)
	_, _, _ = bridge_runtime.runtime_accept_hello(&registry, bridge_id, bridge_runtime.PROTOCOL_VERSION, "")
	listener, listen_err := net.listen_tcp(net.Endpoint{address = net.IP4_Loopback, port = 0})
	if !testing.expect(t, listen_err == nil) do return
	defer net.close(listener)
	endpoint, _ := net.bound_endpoint(listener)
	client, dial_err := net.dial_tcp(endpoint)
	if !testing.expect(t, dial_err == nil) do return
	defer net.close(client)
	hub, _, accept_err := net.accept_tcp(listener)
	if !testing.expect(t, accept_err == nil) do return
	defer net.close(hub)
	gen := project.bridge_runtime_registry_generation(&registry, bridge_id)
	project.bridge_runtime_registry_set_command_socket(&registry, bridge_id, hub, gen)
	defer project.bridge_runtime_registry_mark_offline(&registry, bridge_id, gen)

	job := Voice_Relay_Job{fixture = &f, path = path, body = string(req)}
	worker := thread.create_and_start_with_data(&job, proc(data: rawptr) {
		context.allocator = context.temp_allocator
		j := (^Voice_Relay_Job)(data)
		resp := voice_send(j.fixture, "POST", j.path, j.body)
		j.status = resp.status
		j.response = strings.clone(resp.body, runtime.default_allocator())
	})
	reader := bridge_ws_reader_make(client)
	defer bridge_ws_reader_destroy(&reader)
	chunks := make([dynamic]ws.Chunk_Reassembly, context.temp_allocator)
	defer ws.chunk_reassemblies_free(&chunks)
	frame := ""
	for frame == "" {
		wire, received, _ := bridge_ws_read_frame(&reader, 5*time.Second)
		if !received do break
		if !ws.frame_is_chunk(wire) {
			frame = wire
			break
		}
		assembled, complete, valid := ws.reassemble_chunk(&chunks, wire)
		if !testing.expect(t, valid) do break
		if complete do frame = assembled
	}
	got := frame != ""
	replied := false
	if testing.expect(t, got, "provider test reached its execution bridge") {
		command: c.Voice_Test_Command
		if testing.expect(t, json.unmarshal_string(frame, &command, allocator = context.temp_allocator) == nil) {
			testing.expect_value(t, command.type, "voice_test")
			testing.expect_value(t, command.provider_id, string(id))
			testing.expect_value(t, command.config.location.port, engine.port)
			testing.expect_value(t, command.config.location.bridge_id, bridge_id)
			url, _ := httpc.url_from_parts("http", "127.0.0.1", command.config.location.port)
			result := speech.run_provider_test({config = command.config, url = url}, command)
			result_bytes, _ := json.marshal(result, allocator = context.temp_allocator)
			replied = bridge_runtime.runtime_command_result_for_connection(&registry, bridge_id, gen, command.command_id, string(result_bytes))
		}
	}
	if !testing.expect(t, replied) do project.bridge_runtime_registry_mark_offline(&registry, bridge_id, gen)
	thread.join(worker)
	thread.destroy(worker)
	defer delete(job.response, runtime.default_allocator())
	testing.expectf(t, job.status == 200, "%d %s", job.status, job.response)
	testing.expect(t, strings.contains(job.response, "Fixture transcript") && strings.contains(job.response, "stt_seconds"))
	fake.stop(&engine)
	testing.expect(t, strings.has_prefix(engine.request, "POST /v1/audio/transcriptions "))
	saved := voice_send(&f, "GET", fmt.tprintf("providers/%s", id), "")
	testing.expect(t, strings.contains(saved.body, "last_test") && strings.contains(saved.body, "stt_seconds"))
	testing.expect(t, !strings.contains(saved.body, "Fixture transcript") && !strings.contains(saved.body, "audio_b64"))
}

@(test)
voice_http_playback_uses_configured_provider :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	f: Voice_Fixture
	voice_setup(t, &f)
	defer voice_down(&f)

	// A short sentence does not bound synthesis duration: numbered prose
	// can return more than one browser queue's worth of valid PCM.
	long_pcm := fake.wav(23, 24_000)[44:]
	for &b, i in long_pcm do b = byte(i % 251)
	engine: fake.Engine
	if !testing.expect(t, fake.start(&engine, string(long_pcm))) do return
	defer fake.destroy(&engine)
	bridge_id := f.wire.bridge_pin
	config := voice.provider_defaults()
	config.name, config.kind, config.protocol, config.model = "Read aloud", "tts", "openai-speech", "fixture"
	config.location = {kind = "bridge", bridge_id = bridge_id, port = engine.port}
	config_wire, _ := json.marshal(config, allocator = context.temp_allocator)
	row := voice_call(t, &f, "POST", "providers", string(config_wire), 201)
	id, ok := row["id"].(json.String)
	if !testing.expect(t, ok && id != "") do return
	request := Voice_Playback_Input{provider_id = string(id), text = "नमस्ते!\n> ```sh\n> hidden-code\n> ```\nThen **continue** with `private-command`."}
	body, _ := json.marshal(request, allocator = context.temp_allocator)
	voice_call(t, &f, "POST", "playback", string(body), 404)
	profile := voice.profile_defaults()
	profile.tts_provider_id = string(id)
	profile_wire, _ := json.marshal(profile, allocator = context.temp_allocator)
	voice_call(t, &f, "PUT", "profile", string(profile_wire))
	voice_call(t, &f, "POST", "playback", string(body), 409)
	profile.enabled, profile.language = true, "hi"
	profile.voice_by_language = make(map[string]string, context.temp_allocator)
	profile.voice_by_language["hi"] = "profile-voice"
	profile_wire, _ = json.marshal(profile, allocator = context.temp_allocator)
	voice_call(t, &f, "PUT", "profile", string(profile_wire))
	voice_call(t, &f, "POST", "playback", string(body), 404, true)
	voice_call(t, &f, "POST", "playback", `{"provider_id":"vp_not_selected","text":"No"}`, 409)
	code_only, _ := json.marshal(Voice_Playback_Input{provider_id = string(id), text = "```sh\nnever-send\n```"}, allocator = context.temp_allocator)
	empty := voice_call(t, &f, "POST", "playback", string(code_only))
	testing.expect_value(t, empty["audio_b64"].(json.String), json.String(""))
	bad_offset, _ := json.marshal(Voice_Playback_Input{provider_id = string(id), text = "नमस्ते", offset = 1}, allocator = context.temp_allocator)
	voice_call(t, &f, "POST", "playback", string(bad_offset), 400)

	registry: project.Bridge_Runtime_Registry
	f.h.bridges = &registry
	defer project.bridge_runtime_registry_destroy(&registry)
	_, _, _ = bridge_runtime.runtime_accept_hello(&registry, bridge_id, bridge_runtime.PROTOCOL_VERSION, "")
	listener, listen_err := net.listen_tcp(net.Endpoint{address = net.IP4_Loopback, port = 0})
	if !testing.expect(t, listen_err == nil) do return
	defer net.close(listener)
	endpoint, _ := net.bound_endpoint(listener)
	client, dial_err := net.dial_tcp(endpoint)
	if !testing.expect(t, dial_err == nil) do return
	defer net.close(client)
	hub, _, accept_err := net.accept_tcp(listener)
	if !testing.expect(t, accept_err == nil) do return
	defer net.close(hub)
	gen := project.bridge_runtime_registry_generation(&registry, bridge_id)
	project.bridge_runtime_registry_set_command_socket(&registry, bridge_id, hub, gen)
	defer project.bridge_runtime_registry_mark_offline(&registry, bridge_id, gen)
	reader := bridge_ws_reader_make(client)
	defer bridge_ws_reader_destroy(&reader)
	for spoken, i in ([3]string{"नमस्ते!", "Then continue with .", "Then continue with ."}) {
		// Offset is a UTF-8 byte offset, not a character count.
		request.offset = len("नमस्ते!") if i > 0 else 0
		wire, _ := json.marshal(request, allocator = context.temp_allocator)
		job := Voice_Relay_Job{fixture = &f, path = "playback", body = string(wire)}
		worker := thread.create_and_start_with_data(&job, proc(data: rawptr) {
			context.allocator = context.temp_allocator
			j := (^Voice_Relay_Job)(data)
			resp := voice_send(j.fixture, "POST", j.path, j.body)
			j.status = resp.status
			j.response = strings.clone(resp.body, runtime.default_allocator())
		})
		frame, received, _ := bridge_ws_read_frame(&reader, 5*time.Second)
		command: c.Voice_Test_Command
		replied := false
		if testing.expect(t, received && json.unmarshal_string(frame, &command, allocator = context.temp_allocator) == nil) {
			testing.expect_value(t, command.type, "voice_test")
			testing.expect_value(t, command.provider_id, string(id))
			testing.expect_value(t, command.text, spoken)
			testing.expect_value(t, command.playback_voice, "profile-voice")
			testing.expect(t, command.playback)
			result := c.Voice_Test_Result{type = "voice_test_result", command_id = command.command_id,
				ok = true, audio_b64 = "QUJDRA==", audio_format = "pcm", sample_rate = 24000}
			if i == 0 {
				url, _ := httpc.url_from_parts("http", "127.0.0.1", command.config.location.port)
				result = speech.run_provider_test({config = command.config, url = url}, command)
			}
		if i == 2 {
				result = {type = "voice_test_result", command_id = command.command_id,
					error = "voice_elevenlabs_provider_error: voice_not_found - Choose another voice."}
			}
			result_wire, _ := json.marshal(result, allocator = context.temp_allocator)
			replied = bridge_runtime.runtime_command_result_for_connection(&registry, bridge_id, gen, command.command_id, string(result_wire))
		}
		if !testing.expect(t, replied) do project.bridge_runtime_registry_mark_offline(&registry, bridge_id, gen)
		thread.join(worker)
		thread.destroy(worker)
		defer delete(job.response, runtime.default_allocator())
		if i == 2 {
			testing.expect_value(t, job.status, 409)
			testing.expect(t, strings.contains(job.response, "voice_elevenlabs_provider_error: voice_not_found - Choose another voice."))
			continue
		}
		testing.expectf(t, job.status == 200, "%d %s", job.status, job.response)
		reply: struct {data: Voice_Playback_Clip}
		testing.expect(t, json.unmarshal_string(job.response, &reply, allocator = context.temp_allocator) == nil)
		if i == 0 {
			audio, decode_err := base64.decode(reply.data.audio_b64, allocator = context.temp_allocator)
			testing.expect(t, decode_err == nil && string(audio) == string(long_pcm), "all 23 seconds must reach the browser byte-for-byte")
		} else {
			testing.expect_value(t, reply.data.audio_b64, "QUJDRA==")
		}
		testing.expect_value(t, reply.data.next_offset, len("नमस्ते!") if i == 0 else 0)
	}
	fake.stop(&engine)
	testing.expect(t, strings.has_prefix(engine.request, "POST /v1/audio/speech "))
	testing.expect(t, strings.contains(engine.request, `"voice":"profile-voice"`))
	testing.expect(t, !strings.contains(engine.request, "hidden-code") && !strings.contains(engine.request, "private-command"))
	saved := voice_send(&f, "GET", fmt.tprintf("providers/%s", id), "")
	testing.expect(t, !strings.contains(saved.body, "last_test"), "playback must not update provider diagnostics")
}

@(test)
voice_http_release_ends_unattached_and_paused_focus :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	f: Voice_Fixture
	voice_setup(t, &f)
	defer voice_down(&f)
	defer voice_handlers_destroy(&f.h)
	now := time.now()
	r := &f.h.live.calls
	desired := voice.Call{id = "call", owner = string(f.wire.owner), agent_instance_id = "atlas", device_id = "desktop"}
	scout := voice.Call{id = "new", owner = desired.owner, agent_instance_id = "scout", device_id = desired.device_id}
	release := `{"session_id":"call","device_id":"desktop","epoch":1}`
	for paused in ([2]bool{false, true}) {
		first, result := voice.call_select(r, desired, {}, now)
		if !testing.expect_value(t, result, voice.Call_Result.OK) do return
		if paused {
			attached, ok := voice.call_attach(r, desired.owner, first.id, first.device_id, first.epoch, now)
			if !testing.expect(t, ok) do return
			voice.call_socket_closed(r, attached, now)
		}
		_, busy := voice.call_select(r, scout, {}, now)
		testing.expect(t, busy == .Busy, "passive loss or no attachment retains focus")
		testing.expect_value(t, voice_send(&f, "POST", "sessions/release", release, true).status, 204)
		_, still_busy := voice.call_select(r, scout, {}, now)
		testing.expect(t, still_busy == .Busy, "other user cannot release this call")
		testing.expect_value(t, voice_send(&f, "POST", "sessions/release", release).status, 204)
		next, selected := voice.call_select(r, scout, {}, time.now())
		if !testing.expect(t, selected == .OK, "another agent can be called immediately") do return
		testing.expect_value(t, next.agent_instance_id, "scout")
		testing.expect_value(t, voice_send(&f, "POST", "sessions/release", release).status, 204)
		replacement, still_selected := voice.call_snapshot(r, desired.owner, next.id, time.now())
		testing.expect(t, still_selected && replacement.state == .Active, "old session cannot end its replacement")
		voice.call_release(r, next.owner, next.id, next.device_id, next.epoch, time.now())
	}
}

@(test)
voice_http_release_is_fenced_across_device_move :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	f: Voice_Fixture
	voice_setup(t, &f)
	defer voice_down(&f)
	defer voice_handlers_destroy(&f.h)
	now := time.now()
	r := &f.h.live.calls
	desired := voice.Call{id = "call", owner = string(f.wire.owner), agent_instance_id = "atlas", device_id = "desktop"}
	first, result := voice.call_select(r, desired, {}, now)
	if !testing.expect_value(t, result, voice.Call_Result.OK) do return
	old, attached := voice.call_attach(r, desired.owner, first.id, first.device_id, first.epoch, now)
	if !testing.expect(t, attached) do return

	desired.device_id = "laptop"
	moved, move_result := voice.call_select(r, desired, {.Move, first.id, first.epoch, ""}, now)
	if !testing.expect_value(t, move_result, voice.Call_Result.OK) do return
	testing.expect_value(t, voice_send(&f, "POST", "sessions/release", `{"session_id":"call","device_id":"desktop","epoch":1}`).status, 204)
	_, early := voice.call_attach(r, desired.owner, moved.id, moved.device_id, moved.epoch, time.now())
	testing.expect(t, !early, "stale release does not bypass the retiring socket")
	voice.call_socket_closed(r, old, time.now())
	current, arrived := voice.call_attach(r, desired.owner, moved.id, moved.device_id, moved.epoch, time.now())
	if !testing.expect(t, arrived, "moved device can attach despite the stale release") do return

	for body in ([3]string{
		`{"session_id":"call","device_id":"desktop","epoch":1}`,
		`{"session_id":"call","device_id":"desktop","epoch":2}`,
		`{"session_id":"call","device_id":"laptop","epoch":1}`,
	}) {
		testing.expect_value(t, voice_send(&f, "POST", "sessions/release", body).status, 204)
	}
	testing.expect(t, voice.call_event(r, current, .Heartbeat, time.now()), "neither stale device nor stale epoch can end the new attachment")
	testing.expect_value(t, voice_send(&f, "POST", "sessions/release", `{"session_id":"call","device_id":"laptop","epoch":0}`).status, 400)
	testing.expect_value(t, voice_send(&f, "POST", "sessions/release", `{"session_id":"call","device_id":"laptop","epoch":2}`).status, 204)
	testing.expect(t, !voice.call_event(r, current, .Heartbeat, time.now()))
	desired.id, desired.agent_instance_id = "new", "scout"
	next, next_result := voice.call_select(r, desired, {}, time.now())
	if !testing.expect_value(t, next_result, voice.Call_Result.OK) do return
	_, too_soon := voice.call_attach(r, next.owner, next.id, next.device_id, next.epoch, time.now())
	testing.expect(t, !too_soon, "hang-up allows selection but waits for retiring audio before attachment")
	voice.call_socket_closed(r, current, time.now())
	replacement, ready := voice.call_attach(r, next.owner, next.id, next.device_id, next.epoch, time.now())
	testing.expect(t, ready)
	voice.call_socket_closed(r, replacement, time.now())
}
