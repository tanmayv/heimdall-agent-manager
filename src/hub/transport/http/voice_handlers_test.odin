#+private file
package http

import "core:encoding/json"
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
	body := fmt.tprintf("{{\"bridge_id\":\"%s\",\"version\":\"v1\",\"sealed\":\"%s\"}}", bridge_id, sealed)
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
	second_body := fmt.tprintf("{{\"bridge_id\":\"%s\",\"version\":\"v2\",\"sealed\":\"%s\"}}", bridge_id, sealed)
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

	voice_call(t, &f, "PUT", path, make_provider("Moved", f.wire.bridge_alt))
	voice_call(t, &f, "PUT", secret_path, body, 409)
}
