package http

import "base:runtime"
import "core:fmt"
import "core:net"
import "core:strings"
import "core:testing"
import "core:thread"
import "core:time"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import platform "odin_test:hub/platform"
import sqlite "odin_test:hub/repository/sqlite"
import agent_service "odin_test:hub/service/agent"
import auth_service "odin_test:hub/service/auth"
import bridge_service "odin_test:hub/service/bridge"
import project_service "odin_test:hub/service/project"
import user_service "odin_test:hub/service/user"
import ws "odin_test:lib/ws"

// REQ-BRW-CFG-2: GET/PUT /api/v1/bridges/{id}/browser.

@(private = "file")
Browser_Config_Fixture :: struct {
	conn: sqlite.Conn,
	br_impl: sqlite.Bridge_Repo_SQLite,
	us_impl: sqlite.User_Repo_SQLite,
	ag_impl: sqlite.Agent_Repo_SQLite,
	br_repo: iface.Bridge_Repository,
	us_repo: iface.User_Repository,
	ag_repo: iface.Agent_Repository,
	clock: platform.Clock,
	ids: platform.ID_Generator,
	br_svc: bridge_service.Bridge_Service,
	us_svc: user_service.User_Service,
	ag_svc: agent_service.Agent_Service,
	auth_svc: auth_service.Auth_Service,
	registry: project_service.Bridge_Runtime_Registry,
	bh: Bridge_Handlers,
	user_headers: []contracts.HTTP_Header,
	owner_user_id: string,
	bridge_id: string,
	generation: int,
}

@(private = "file")
browser_config_fixture_sink :: proc(ctx: rawptr, cmd: project_service.Runtime_Command) -> (bool, domain.Domain_Error) {
	return false, domain.domain_error(.Conflict, "bridge is offline")
}

@(private = "file")
browser_config_fixture_setup :: proc(t: ^testing.T, user: string) -> ^Browser_Config_Fixture {
	f := new(Browser_Config_Fixture)
	conn, open_ok, _ := sqlite.open(":memory:")
	testing.expect(t, open_ok, "sqlite open ok")
	f.conn = conn
	mig_ok, _ := sqlite.run_migrations(&f.conn)
	testing.expect(t, mig_ok, "migrations ok")
	f.br_repo = sqlite.new_bridge_repository(&f.br_impl, &f.conn)
	f.us_repo = sqlite.new_user_repository(&f.us_impl, &f.conn)
	f.ag_repo = sqlite.new_agent_repository(&f.ag_impl, &f.conn)
	f.clock = platform.real_clock()
	f.ids = http_test_id_generator()
	f.br_svc = bridge_service.new_bridge_service_with_runtime(&f.br_repo, project_service.Bridge_Command_Sink{send_runtime_command = browser_config_fixture_sink}, &f.clock, &f.ids)
	f.us_svc = user_service.new_user_service_basic(&f.us_repo, &f.clock, &f.ids)
	f.ag_svc = agent_service.new_agent_service(&f.ag_repo, &f.br_repo, &f.clock, &f.ids)
	f.auth_svc = auth_service.new_auth_service(auth_service.Auth_Config{auto_provision_users = true}, &f.us_svc)
	f.auth_svc.clock = &f.clock
	f.auth_svc.ids = &f.ids
	f.auth_svc.bridges = &f.br_svc
	f.auth_svc.agents = &f.ag_svc
	f.bh = Bridge_Handlers{auth = &f.auth_svc, bridges = &f.br_svc, agents = &f.ag_svc, bridge_runtime_registry = &f.registry}
	f.user_headers = http_test_login(t, &f.auth_svc, user)
	owner, owner_ok, _ := auth_service.resolve_auth_any(&f.auth_svc, auth_service.Auth_Request{remote_addr = "127.0.0.1:4444", headers = f.user_headers})
	testing.expect(t, owner_ok, "session owner resolved")
	f.owner_user_id = strings.clone(owner.user_id)
	enrolled, enrolled_ok, _ := bridge_service.enroll_bridge_from_device_grant(&f.br_svc, bridge_service.Device_Enroll_Input{
		owner_user_id = f.owner_user_id, bridge_public_key = "04aabb", bridge_key_fingerprint = "aaaa bbbb cccc dddd", machine_hostname = "browser-box",
	})
	testing.expect(t, enrolled_ok, "bridge enrolled")
	f.bridge_id = strings.clone(enrolled.bridge.bridge_id)
	return f
}

@(private = "file")
browser_config_fixture_teardown :: proc(f: ^Browser_Config_Fixture) {
	project_service.bridge_runtime_registry_destroy(&f.registry)
	sqlite.close(&f.conn)
	delete(f.owner_user_id)
	delete(f.bridge_id)
	free(f)
}

@(private = "file")
browser_config_fixture_online :: proc(t: ^testing.T, f: ^Browser_Config_Fixture) -> bool {
	bridge, ok, _ := iface.bridge_get_bridge(&f.br_repo, f.bridge_id)
	if !testing.expect(t, ok) do return false
	defer domain.bridge_destroy(&bridge)
	bridge.status = .Online
	_, saved, _ := iface.bridge_save_bridge(&f.br_repo, bridge)
	testing.expect(t, saved)
	_, generation, live := project_service.bridge_runtime_registry_accept_live(&f.registry, f.bridge_id, false, "", f.owner_user_id)
	f.generation = generation
	return testing.expect(t, live)
}

@(private = "file")
Browser_Config_Peer :: struct {
	f: ^Browser_Config_Fixture,
	socket: net.TCP_Socket,
	reply: string, // fmt template; %s is the command_id.
	command: string, // heap_allocator: the peer thread's temp allocator dies with it.
	correlated: bool,
}

@(private = "file")
browser_config_peer :: proc(data: rawptr) {
	peer := (^Browser_Config_Peer)(data)
	reader: ws.Frame_Reader
	defer ws.reader_destroy(&reader)
	_, command, ok := ws.read_frame(peer.socket, &reader, time.Second)
	if !ok do return
	defer delete(command)
	peer.command = strings.clone(command, runtime.heap_allocator())
	reply := fmt.tprintf(peer.reply, json_string(command, "command_id", context.temp_allocator))
	chunks: [dynamic]Bridge_Chunk_Reassembly
	defer bridge_chunk_reassemblies_free(&chunks)
	peer.correlated = bridge_ws_process_frame(&peer.f.bh, peer.f.bridge_id, peer.f.generation, peer.socket, &chunks, strings.clone(reply))
}

// Runs one request against a loopback "bridge" that answers with reply.
@(private = "file")
browser_config_roundtrip :: proc(t: ^testing.T, f: ^Browser_Config_Fixture, req: Request, reply: string) -> (Response, Browser_Config_Peer) {
	listener, listen_err := net.listen_tcp({address = net.IP4_Loopback, port = 0})
	if listen_err != nil do testing.fail_now(t, "loopback listen")
	defer net.close(listener)
	bound, _ := net.bound_endpoint(listener)
	socket, dial_err := net.dial_tcp(net.Endpoint{address = net.IP4_Loopback, port = bound.port})
	if dial_err != nil do testing.fail_now(t, "loopback dial")
	defer net.close(socket)
	hub, _, accept_err := net.accept_tcp(listener)
	if accept_err != nil do testing.fail_now(t, "loopback accept")
	defer net.close(hub)
	project_service.bridge_runtime_registry_set_command_socket(&f.registry, f.bridge_id, hub, f.generation)
	peer := Browser_Config_Peer{f = f, socket = socket, reply = reply}
	worker := thread.create_and_start_with_data(&peer, browser_config_peer)
	response := bridge_browser_config_handler(rawptr(&f.bh), req)
	thread.join(worker)
	thread.destroy(worker)
	command := strings.clone(peer.command, context.temp_allocator)
	delete(peer.command, runtime.heap_allocator())
	peer.command = command
	return response, peer
}

@(test)
test_bridge_browser_config_authorization_and_validation :: proc(t: ^testing.T) {
	f := browser_config_fixture_setup(t, "browser_config_owner")
	defer browser_config_fixture_teardown(f)
	path := fmt.tprintf("/api/v1/bridges/%s/browser", f.bridge_id)
	req := Request{method = "GET", path = path, request_id = "browser-config", remote_addr = "192.0.2.1:1234"}
	expect_status :: proc(t: ^testing.T, f: ^Browser_Config_Fixture, req: Request) -> int {
		response := bridge_browser_config_handler(rawptr(&f.bh), req)
		delete(response.body)
		return response.status
	}
	testing.expect_value(t, expect_status(t, f, req), 401)
	req.method = "PUT"
	testing.expect_value(t, expect_status(t, f, req), 401)

	req.headers = f.user_headers
	for body in ([]string{`{"browser_binary":5}`, `{"browser_binary":null}`, `{}`, `["/usr/bin/chromium"]`, `{"browser_binary":`, ``, `{"browser_binary":"/x","sealed_op":5}`, `{"browser_binary":"/x","sealed_op":"has space"}`}) {
		req.body = body
		status := expect_status(t, f, req)
		testing.expectf(t, status == 400, "body %q: expected 400, got %d", body, status)
	}
	req.body = `{"browser_binary":"/usr/bin/chromium"}`
	testing.expect(t, expect_status(t, f, req) >= 400, "an offline bridge never reports a successful save")
	req.method = "GET"
	testing.expect(t, expect_status(t, f, req) >= 400, "an offline bridge has no status to report")

	req.headers = http_test_login(t, &f.auth_svc, "browser_config_other_owner")
	for method in ([]string{"GET", "PUT"}) {
		req.method = method
		status := expect_status(t, f, req)
		testing.expectf(t, status == 403 || status == 404, "%s by another account: got %d", method, status)
	}
}

@(test)
test_bridge_browser_config_relays_live_bridge :: proc(t: ^testing.T) {
	f := browser_config_fixture_setup(t, "browser_config_live")
	defer browser_config_fixture_teardown(f)
	if !browser_config_fixture_online(t, f) do return
	path := fmt.tprintf("/api/v1/bridges/%s/browser", f.bridge_id)

	status := `{{"type":"browser_config_result","command_id":"%s","ok":true,"error":"","configured_binary":"","resolved_binary":"/usr/bin/chromium","available":true,"source":"auto","problem":""}}`
	response, peer := browser_config_roundtrip(t, f, Request{method = "GET", path = path, request_id = "browser-get", remote_addr = "127.0.0.1:4444", headers = f.user_headers}, status)
	defer delete(response.body)
	testing.expect_value(t, response.status, 200)
	testing.expect(t, peer.correlated, "the reply reached the waiting request")
	testing.expect_value(t, json_string(peer.command, "type", context.temp_allocator), "browser_config")
	testing.expect(t, strings.contains(peer.command, `"write":false`))
	testing.expect(t, strings.contains(response.body, `"resolved_binary":"/usr/bin/chromium"`))
	testing.expect(t, strings.contains(response.body, `"source":"auto"`))

	saved := `{{"type":"browser_config_result","command_id":"%s","ok":true,"error":"","configured_binary":"C:\\Program Files\\Chrome\\chrome.exe","resolved_binary":"C:\\Program Files\\Chrome\\chrome.exe","available":true,"source":"configured","problem":""}}`
	put := Request{method = "PUT", path = path, body = `{"browser_binary":"C:\\Program Files\\Chrome\\chrome.exe","sealed_op":"vault:v2:seal"}`, request_id = "browser-put", remote_addr = "127.0.0.1:4444", headers = f.user_headers}
	response2, peer2 := browser_config_roundtrip(t, f, put, saved)
	defer delete(response2.body)
	testing.expect_value(t, response2.status, 200)
	testing.expect(t, strings.contains(peer2.command, `"write":true`))
	testing.expect_value(t, json_string(peer2.command, "sealed_op", context.temp_allocator), "vault:v2:seal")
	testing.expect_value(t, json_string(peer2.command, "browser_binary", context.temp_allocator), `C:\Program Files\Chrome\chrome.exe`)
	testing.expect(t, strings.contains(response2.body, `"source":"configured"`))

	refused := `{{"type":"browser_config_result","command_id":"%s","ok":false,"error":"browser binary path does not exist or is not a file","configured_binary":"","resolved_binary":"","available":false,"source":"none","problem":"no Chromium found"}}`
	put.body = `{"browser_binary":"/missing/chrome"}`
	response3, _ := browser_config_roundtrip(t, f, put, refused)
	defer delete(response3.body)
	testing.expect_value(t, response3.status, 400)
	testing.expect(t, strings.contains(response3.body, "browser binary path does not exist or is not a file"))

	// A failure without a reason, or a mismatched reply, is the bridge's fault.
	broken := `{{"type":"browser_config_result","command_id":"%s","ok":false,"error":""}}`
	response4, _ := browser_config_roundtrip(t, f, put, broken)
	defer delete(response4.body)
	testing.expect_value(t, response4.status, 500)
}
