package http

import "core:fmt"
import "core:mem"
import "core:mem/virtual"
import "core:os"
import "core:net"
import "core:thread"
import ws "odin_test:lib/ws"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import platform "odin_test:hub/platform"
import sqlite "odin_test:hub/repository/sqlite"
import agent_service "odin_test:hub/service/agent"
import auth_service "odin_test:hub/service/auth"
import bridge_runtime_service "odin_test:hub/service/bridge_runtime"
import bridge_service "odin_test:hub/service/bridge"
import project_service "odin_test:hub/service/project"
import user_service "odin_test:hub/service/user"
import httpc "odin_test:lib/httpc"

update_choices_wire_get :: proc(req: httpc.Request) -> (string, bool, string) {
    if req.path[len(req.path)-1] == "SHA256SUMS" {
        return "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef  heimdall-local-linux-amd64-v0.5.70.tar.gz\n0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef  heimdall-local-linux-amd64-v0.5.60.tar.gz\n", true, ""
    }
    return `[{"tag_name":"v0.5.70","prerelease":true,"assets":[{"name":"SHA256SUMS"},{"name":"heimdall-local-linux-amd64-v0.5.70.tar.gz"}]},{"tag_name":"v0.5.60","prerelease":false,"assets":[{"name":"SHA256SUMS"},{"name":"heimdall-local-linux-amd64-v0.5.60.tar.gz"}]}]`, true, ""
}

@(test)
test_bridge_update_choices_wire_passthrough_and_explicit_downgrade :: proc(t: ^testing.T) {
    f := setup_update_test_fixture(t, "choices")
    defer teardown_update_test_fixture(f)
    br, _, _ := iface.bridge_get_bridge(&f.br_repo, f.bridge_id)
    br.status, br.version, br.machine_os, br.machine_arch = .Online, "0.5.67", "linux", "amd64"
    _, _, _ = iface.bridge_save_bridge(&f.br_repo, br)
    _, _, _ = bridge_runtime_service.runtime_accept_hello(&f.registry, f.bridge_id, bridge_runtime_service.PROTOCOL_VERSION, "")
    catalog := bridge_service.Bridge_Update_Catalog{release_get = update_choices_wire_get}
    defer bridge_service.bridge_update_catalog_destroy(&catalog)
    _, _ = bridge_service.bridge_catalog_refresh(&catalog)
    f.br_svc.catalog = &catalog
    b := strings.builder_make(context.temp_allocator)
    write_bridge_json(&b, br, &f.ag_svc, &catalog)
    wire := strings.to_string(b)
    testing.expect(t, strings.contains(wire, `"update_choices":[`))
    testing.expect(t, strings.contains(wire, `"version":"v0.5.70","prerelease":true,"downgrade":false`))
    testing.expect(t, strings.contains(wire, `"version":"v0.5.60","prerelease":false,"downgrade":true`))
    req := Request{method = "POST", path = fmt.tprintf("/api/v1/bridges/%s/update", f.bridge_id),
        headers = f.user_headers, remote_addr = "127.0.0.1:4444", request_id = "choice-update"}
    for body in ([]string{
        `{"target_version":"v0.5.60","force":true}`,
        `{"target_version":"v0.5.60","allow_downgrade":false}`,
        `{"target_version":"v0.5.60","allow_downgrade":"true"}`,
        `{"target_version":"v0.5.60","allow_downgrade":null}`,
        `{"target_version":"v0.5.59","allow_downgrade":true}`,
        // R1: a downgrade must carry the user's device seal; the bridge checks it.
        `{"target_version":"v0.5.60","allow_downgrade":true}`,
        `{"target_version":"v0.5.60","allow_downgrade":true,"sealed_op":"not a token"}`,
    }) {
        req.body = body
        resp := bridge_update_handler(&f.bh, req)
        testing.expect_value(t, resp.status, 400)
        testing.expect(t, !f.sink_rec.sent, "unconfirmed downgrade/unknown target never dispatches")
    }
    req.body = `{"target_version":"v0.5.70"}`
    resp := bridge_update_handler(&f.bh, req)
    testing.expect_value(t, resp.status, 202)
    testing.expect(t, f.sink_rec.sent)
    testing.expect(t, !strings.contains(f.sink_rec.last_cmd.body_json, `"sealed_op"`), "an upgrade needs no seal")
    testing.expect(t, strings.contains(f.sink_rec.last_cmd.body_json, `"target_version":"v0.5.70"`))
    testing.expect(t, strings.contains(f.sink_rec.last_cmd.body_json, "/v0.5.70/heimdall-local-linux-amd64-v0.5.70.tar.gz"))
    testing.expect(t, strings.contains(f.sink_rec.last_cmd.body_json, `"sha256":"0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"`))
    delete(f.sink_rec.last_cmd.bridge_id)
    delete(f.sink_rec.last_cmd.command_id)
    delete(f.sink_rec.last_cmd.body_json)
    f.sink_rec = {}
    req.body = `{"target_version":"v0.5.60","allow_downgrade":true,"sealed_op":"vault:v2:00aa:e1:c2VhbGVk"}`
    resp = bridge_update_handler(&f.bh, req)
    testing.expect_value(t, resp.status, 202)
    testing.expect(t, f.sink_rec.sent)
    testing.expect(t, strings.contains(f.sink_rec.last_cmd.body_json, `"allow_downgrade":true`))
    testing.expect(t, strings.contains(f.sink_rec.last_cmd.body_json, `"sealed_op":"vault:v2:00aa:e1:c2VhbGVk"`), "the seal is relayed unchanged")
    testing.expect(t, strings.contains(f.sink_rec.last_cmd.body_json, "/v0.5.60/heimdall-local-linux-amd64-v0.5.60.tar.gz"))
}

@(private = "file")
update_test_counter: int = 0

// REQ-BUPD-2: Catalog resolution, semver comparison, and version metadata
@(test)
test_bridge_update_catalog_helpers :: proc(t: ^testing.T) {
	testing.expect_value(t, bridge_service.normalize_bridge_target("linux", "amd64"), "linux-amd64")
	testing.expect_value(t, bridge_service.normalize_bridge_target("Linux", "x86_64"), "linux-amd64")
	testing.expect_value(t, bridge_service.normalize_bridge_target("Darwin", "arm64"), "darwin-arm64")
	testing.expect_value(t, bridge_service.normalize_bridge_target("darwin", "aarch64"), "darwin-arm64")

	// Released v0.3.17 Bridges send canonical `target` but no separate os/arch
	// fields. The target repairs the combined enrollment display string stored in
	// machine_os and is authoritative when both forms are present.
	os_name, arch_name, target_ok := bridge_service.canonical_bridge_platform("", "", "linux-amd64")
	testing.expect(t, target_ok, "v0.3.17 target accepted")
	testing.expect_value(t, os_name, "linux")
	testing.expect_value(t, arch_name, "amd64")
	os_name, arch_name, target_ok = bridge_service.canonical_bridge_platform("Linux 6.18.49 amd64", "", "linux-amd64")
	testing.expect(t, target_ok, "canonical target overrides enrollment display string")
	testing.expect_value(t, os_name, "linux")
	testing.expect_value(t, arch_name, "amd64")
	_, _, target_ok = bridge_service.canonical_bridge_platform("", "", "plan9-mips")
	testing.expect(t, !target_ok, "unsupported target rejected")

	testing.expect_value(t, bridge_service.compare_semver("0.1.0", "0.2.0"), -1)
	testing.expect_value(t, bridge_service.compare_semver("0.2.0", "0.1.0"), 1)
	testing.expect_value(t, bridge_service.compare_semver("0.2.0", "0.2.0"), 0)
	testing.expect_value(t, bridge_service.compare_semver("v1.0.0", "1.0.0"), 0)
	testing.expect_value(t, bridge_service.compare_semver("0.1.9", "0.2.0"), -1)

	// Available when bridge version is older
	testing.expect(t, bridge_service.is_bridge_update_available("0.1.0", "c1", "0.2.0", "c2"), "older semver must report update available")
	// Not available when version and commit match
	testing.expect(t, !bridge_service.is_bridge_update_available("0.2.0", "c1", "0.2.0", "c1"), "identical version and commit must not report update available")
	// Available when version matches but commit differs
	testing.expect(t, bridge_service.is_bridge_update_available("0.2.0", "c1", "0.2.0", "c2"), "different commit with same version must report update available")
	// Available when bridge has no reported version
	testing.expect(t, bridge_service.is_bridge_update_available("", "", "0.2.0", "c2"), "empty bridge version must report update available")

	// Catalog resolution with overrides
	cat := bridge_service.Bridge_Update_Catalog{
		override_version = "0.2.5",
		override_commit_sha = "abcdef12",
		override_download_url = "/test/bundle.tar.gz",
		override_sha256 = "1234567890abcdef",
	}
	br := domain.Bridge{
		machine_os = "linux",
		machine_arch = "amd64",
		version = "0.1.0",
		commit_sha = "old_commit",
	}
	info := bridge_service.resolve_bridge_update_info(&cat, br)
	testing.expect(t, info.update_available, "catalog update available")
	testing.expect_value(t, info.latest_version, "0.2.5")
	testing.expect_value(t, info.latest_commit_sha, "abcdef12")
	testing.expect_value(t, info.download_url, "/test/bundle.tar.gz")
	testing.expect_value(t, info.sha256, "1234567890abcdef")
}

// REQ-BUPD-2: Manifest file reading from disk without use-after-free
@(test)
test_bridge_update_catalog_manifest_file_reading :: proc(t: ^testing.T) {
	manifest_path := fmt.tprintf("/tmp/test_manifest_%d_%d.json", os.get_pid(), time.now()._nsec)
	manifest_content := `{"version":"0.3.0","commit_sha":"manifest_sha_789","targets":{"linux-amd64":{"tarball_url":"/api/v1/updates/bundle/heimdall-local-linux-amd64.tar.gz","sha256":"hash789"}}}`
	write_err := os.write_entire_file(manifest_path, transmute([]byte)manifest_content)
	testing.expect(t, write_err == nil, "wrote test manifest")
	defer os.remove(manifest_path)

	cat := bridge_service.Bridge_Update_Catalog{
		manifest_path = manifest_path,
	}
	br := domain.Bridge{
		machine_os = "linux",
		machine_arch = "amd64",
		version = "0.1.0",
		commit_sha = "old_commit",
	}

	info := bridge_service.resolve_bridge_update_info(&cat, br)
	testing.expect(t, info.update_available, "update available from manifest")
	testing.expect_value(t, info.latest_version, "0.3.0")
	testing.expect_value(t, info.latest_commit_sha, "manifest_sha_789")
	testing.expect_value(t, info.sha256, "hash789")
	testing.expect_value(t, info.download_url, "/api/v1/updates/bundle/heimdall-local-linux-amd64.tar.gz")
}

// REQ-BUPD-2: write_bridge_json serializes update_available and latest_version
@(test)
test_write_bridge_json_update_available_output :: proc(t: ^testing.T) {
	cat := bridge_service.Bridge_Update_Catalog{
		override_version = "0.2.0",
		override_commit_sha = "796bfb57",
	}
	bridge := domain.Bridge{
		bridge_id = "brg_catalog_test",
		label = "Worker Beta",
		machine_hostname = "worker-02",
		machine_os = "linux",
		machine_arch = "amd64",
		hub_url = "http://127.0.0.1:8080",
		status = .Online,
		version = "0.1.0",
		commit_sha = "a57c83d9",
	}

	b := strings.builder_make()
	defer strings.builder_destroy(&b)

	write_bridge_json(&b, bridge, nil, &cat)
	out := strings.to_string(b)

	testing.expect(t, strings.contains(out, "\"target\":\"linux-amd64\""), "target serialized")
	testing.expect(t, strings.contains(out, "\"update_available\":true"), "update_available:true serialized")
	testing.expect(t, strings.contains(out, "\"update_message\":\"\""), "update_message serialized")
	testing.expect(t, strings.contains(out, "\"update_progress\":0"), "update_progress serialized")
	testing.expect(t, strings.contains(out, "\"latest_version\":\"0.2.0\""), "latest_version serialized")
	testing.expect(t, strings.contains(out, "\"latest_source\":\"override\""), "catalog source serialized")
	testing.expect(t, strings.contains(out, "\"update_warning\":\"\""), "catalog warning serialized")
	testing.expect(t, strings.contains(out, "\"update_fallback_reason\":\"release source is not configured\""), "fallback reason serialized")
	testing.expect(t, strings.contains(out, "\"latest_commit_sha\":\"796bfb57\""), "latest_commit_sha serialized")
}

// REQ-BUPD-4: Bridge update dispatch over WebSocket command sink
@(private = "file")
Update_Sink_Recorder :: struct {
	sent: bool,
	last_cmd: project_service.Runtime_Command,
}

@(private = "file")
_test_update_sink_proc :: proc(ctx: rawptr, cmd: project_service.Runtime_Command) -> (bool, domain.Domain_Error) {
	rec := (^Update_Sink_Recorder)(ctx)
	rec.sent = true
	rec.last_cmd = project_service.Runtime_Command{
		bridge_id = strings.clone(cmd.bridge_id),
		command_id = strings.clone(cmd.command_id),
		body_json = strings.clone(cmd.body_json),
	}
	return true, domain.Domain_Error{}
}

// Wire fixture for HTTP handler tests
@(private = "file")
update_handler_wire_fixture :: struct {
	db_path: string,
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
	user_headers: []contracts.HTTP_Header, // session cookie for the fixture owner
	bh: Bridge_Handlers,
	registry: project_service.Bridge_Runtime_Registry,
	sink_rec: Update_Sink_Recorder,
	owner_user_id: string,
	bridge_id: string,
	bridge_token: string,
}


@(private = "file")
setup_update_test_fixture :: proc(t: ^testing.T, tag: string) -> ^update_handler_wire_fixture {
	f := new(update_handler_wire_fixture)
	seq := sync.atomic_add(&update_test_counter, 1)
	f.db_path = ":memory:"
	

	conn, open_ok, open_err := sqlite.open(f.db_path)
	testing.expect(t, open_ok, "sqlite open ok")
	testing.expect_value(t, open_err.code, domain.Error_Code.None)
	f.conn = conn

	mig_ok, mig_err := sqlite.run_migrations(&f.conn)
	testing.expect(t, mig_ok, "migrations ok")
	testing.expect_value(t, mig_err.code, domain.Error_Code.None)

	f.br_repo = sqlite.new_bridge_repository(&f.br_impl, &f.conn)
	f.us_repo = sqlite.new_user_repository(&f.us_impl, &f.conn)
	f.ag_repo = sqlite.new_agent_repository(&f.ag_impl, &f.conn)

	f.clock = platform.real_clock()
	f.ids = http_test_id_generator()

	f.sink_rec = Update_Sink_Recorder{}
	sink := project_service.Bridge_Command_Sink{
		ctx = rawptr(&f.sink_rec),
		send_runtime_command = _test_update_sink_proc,
	}

	f.br_svc = bridge_service.new_bridge_service_with_runtime(&f.br_repo, sink, &f.clock, &f.ids)
	f.us_svc = user_service.new_user_service_basic(&f.us_repo, &f.clock, &f.ids)
	f.ag_svc = agent_service.new_agent_service(&f.ag_repo, &f.br_repo, &f.clock, &f.ids)

	f.auth_svc = auth_service.new_auth_service(auth_service.Auth_Config{auto_provision_users = true}, &f.us_svc)
	f.auth_svc.clock = &f.clock
	f.auth_svc.ids = &f.ids
	f.auth_svc.bridges = &f.br_svc
	f.auth_svc.agents = &f.ag_svc

	f.bh = Bridge_Handlers{
		auth = &f.auth_svc,
		bridges = &f.br_svc,
		agents = &f.ag_svc,
		bridge_runtime_registry = &f.registry,
	}

	f.user_headers = http_test_login(t, &f.auth_svc, "update_test_user")
	owner_ctx, owner_ok, _ := auth_service.resolve_auth_any(&f.auth_svc, auth_service.Auth_Request{
		remote_addr = "127.0.0.1:4444",
		headers = f.user_headers,
	})
	testing.expect(t, owner_ok, "session owner resolved")
	f.owner_user_id = strings.clone(owner_ctx.user_id)

	owner_auth := contracts.Auth_Context{kind = .Session, user_id = f.owner_user_id}
	// Provisioned through the DEVICE-GRANT path, the only enrollment there is
	// (REQ-ENROLL-9). This replaced a create_enrollment + enroll_bridge pair; the
	// bridge and its credential are what this fixture needs, and how the credential
	// was approved is not what these tests are about.
	enrolled, e_ok, _ := bridge_service.enroll_bridge_from_device_grant(&f.br_svc, bridge_service.Device_Enroll_Input{
		owner_user_id = f.owner_user_id,
		bridge_public_key = "04aabb",
		bridge_key_fingerprint = "aaaa bbbb cccc dddd",
		machine_hostname = "test-box",
	})
	testing.expect(t, e_ok, "bridge enrolled")
	f.bridge_id = strings.clone(enrolled.bridge.bridge_id)
	f.bridge_token = strings.clone(enrolled.bridge_token)

	return f
}

@(private = "file")
teardown_update_test_fixture :: proc(f: ^update_handler_wire_fixture) {
	if f == nil do return
	sqlite.close(&f.conn)
	
	delete(f.owner_user_id)
	delete(f.bridge_id)
	delete(f.bridge_token)
	if f.sink_rec.sent {
		delete(f.sink_rec.last_cmd.bridge_id)
		delete(f.sink_rec.last_cmd.command_id)
		delete(f.sink_rec.last_cmd.body_json)
	}
	free(f)
}

// REQ-BUPD-4: POST /api/v1/bridges/{id}/update unauthenticated returns 401
@(test)
test_bridge_update_handler_unauthenticated :: proc(t: ^testing.T) {
	f := setup_update_test_fixture(t, "unauth")
	defer teardown_update_test_fixture(f)

	req := Request{
		method = "POST",
		path = fmt.tprintf("/api/v1/bridges/%s/update", f.bridge_id),
		body = `{"target_version":"0.2.0"}`,
		request_id = "req_unauth_upd",
		remote_addr = "192.168.1.1:1234", // Untrusted IP
	}
	resp := bridge_update_handler(rawptr(&f.bh), req)
	testing.expect_value(t, resp.status, 401)
}

// REQ-BUPD-4: POST /api/v1/bridges/{id}/update on offline bridge returns 422 Unprocessable Entity
@(test)
test_bridge_update_handler_offline_bridge_returns_422 :: proc(t: ^testing.T) {
	f := setup_update_test_fixture(t, "offline")
	defer teardown_update_test_fixture(f)

	req := Request{
		method = "POST",
		path = fmt.tprintf("/api/v1/bridges/%s/update", f.bridge_id),
		body = `{"target_version":"0.2.0","force":false}`,
		request_id = "req_offline_upd",
		remote_addr = "127.0.0.1:4444",
		headers = f.user_headers,
	}
	resp := bridge_update_handler(rawptr(&f.bh), req)
	testing.expectf(t, resp.status == 422, "expected status 422 for offline bridge, got %d (body: %s)", resp.status, resp.body)
	testing.expect(t, strings.contains(resp.body, "unprocessable_entity"), "body reports unprocessable_entity error code")
}

// REQ-BUPD-4: POST /api/v1/bridges/{id}/update on online bridge dispatches WebSocket command and returns 202
@(test)
test_bridge_update_handler_online_dispatches_ws_command_and_returns_202 :: proc(t: ^testing.T) {
	f := setup_update_test_fixture(t, "online")
	defer teardown_update_test_fixture(f)

	// Set bridge status to Online in database
	bridge, ok, _ := iface.bridge_get_bridge(&f.br_repo, f.bridge_id)
	testing.expect(t, ok, "got bridge")
	bridge.status = .Online
	bridge.version = "0.1.0"
	bridge.commit_sha = "old_commit"
	_, save_ok, _ := iface.bridge_save_bridge(&f.br_repo, bridge)
	testing.expect(t, save_ok, "saved online bridge")
	catalog := bridge_service.Bridge_Update_Catalog{
		override_version = "0.2.0",
		override_commit_sha = "new_commit",
		override_download_url = "https://example.com/heimdall-local-linux-amd64.tar.gz",
		override_sha256 = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855",
	}
	f.br_svc.catalog = &catalog

	// Register bridge in live runtime registry
	_, accept_ok, _ := bridge_runtime_service.runtime_accept_hello(&f.registry, f.bridge_id, bridge_runtime_service.PROTOCOL_VERSION, "")
	testing.expect(t, accept_ok, "accepted bridge in registry")

	req := Request{
		method = "POST",
		path = fmt.tprintf("/api/v1/bridges/%s/update", f.bridge_id),
		body = `{"target_version":"0.2.0","force":true,"drain_timeout_seconds":45}`,
		request_id = "req_online_upd",
		remote_addr = "127.0.0.1:4444",
		headers = f.user_headers,
	}

	stale_req := req
	stale_req.body = `{"target_version":"0.1.9","force":true}`
	stale_resp := bridge_update_handler(rawptr(&f.bh), stale_req)
	testing.expect_value(t, stale_resp.status, 400)
	testing.expect(t, strings.contains(stale_resp.body, "update catalog changed"))
	testing.expect(t, !f.sink_rec.sent, "stale version must not dispatch the current artifact")

	resp := bridge_update_handler(rawptr(&f.bh), req)
	testing.expectf(t, resp.status == 202, "expected status 202 Accepted, got %d (body: %s)", resp.status, resp.body)
	testing.expect(t, strings.contains(resp.body, "\"status\":\"dispatched\""), "status dispatched in response")
	testing.expect(t, strings.contains(resp.body, "\"command_id\":\"cmd_upd_"), "command_id in response")
	testing.expect(t, strings.contains(resp.body, "\"target_version\":\"0.2.0\""), "target_version in response")

	// Verify WebSocket command dispatch
	testing.expect(t, f.sink_rec.sent, "bridge_update command was dispatched to sink")
	testing.expect_value(t, f.sink_rec.last_cmd.bridge_id, f.bridge_id)
	testing.expect(t, strings.contains(f.sink_rec.last_cmd.body_json, "\"type\":\"bridge_update\""), "type bridge_update in frame")
	testing.expect(t, strings.contains(f.sink_rec.last_cmd.body_json, "\"target_version\":\"0.2.0\""), "target_version in frame")
	testing.expect(t, strings.contains(f.sink_rec.last_cmd.body_json, "\"force\":true"), "force true in frame")
	testing.expect(t, strings.contains(f.sink_rec.last_cmd.body_json, "\"drain_timeout_seconds\":45"), "drain_timeout_seconds 45 in frame")

	// Verify bridge status was updated to 'updating' in database
	updated_bridge, u_ok, _ := iface.bridge_get_bridge(&f.br_repo, f.bridge_id)
	testing.expect(t, u_ok, "got updated bridge")
	testing.expect_value(t, updated_bridge.update_status, "updating")
}

// A target/catalog mismatch is rejected by the Hub before a command can send a
// Bridge to an endpoint that does not exist.
@(test)
test_bridge_update_handler_missing_artifact_fails_before_dispatch :: proc(t: ^testing.T) {
	f := setup_update_test_fixture(t, "missing_artifact")
	defer teardown_update_test_fixture(f)

	bridge, ok, _ := iface.bridge_get_bridge(&f.br_repo, f.bridge_id)
	testing.expect(t, ok, "got bridge")
	bridge.status = .Online
	bridge.machine_os = "linux"
	bridge.machine_arch = "amd64"
	_, save_ok, _ := iface.bridge_save_bridge(&f.br_repo, bridge)
	testing.expect(t, save_ok, "saved online bridge")
	_, accept_ok, _ := bridge_runtime_service.runtime_accept_hello(&f.registry, f.bridge_id, bridge_runtime_service.PROTOCOL_VERSION, "")
	testing.expect(t, accept_ok, "accepted bridge in registry")

	catalog := bridge_service.Bridge_Update_Catalog{
		override_version = "0.2.0",
		override_commit_sha = "new_commit",
	}
	f.br_svc.catalog = &catalog
	req := Request{
		method = "POST",
		path = fmt.tprintf("/api/v1/bridges/%s/update", f.bridge_id),
		body = `{"target_version":"latest","force":true}`,
		request_id = "req_missing_artifact",
		remote_addr = "127.0.0.1:4444",
		headers = f.user_headers,
	}
	resp := bridge_update_handler(rawptr(&f.bh), req)
	testing.expect_value(t, resp.status, 400)
	testing.expect(t, strings.contains(resp.body, "no verified update artifact"), "explicit artifact error returned")
	testing.expect(t, !f.sink_rec.sent, "no update command dispatched")
}

// REQ-T13-2: a termux-arm64 Bridge on a release that only ships linux-arm64 is
// told the update is not available for its target; nothing is dispatched and
// the listing carries the target plus update_artifact_available:false.
@(test)
test_bridge_update_termux_target_without_artifact_not_available :: proc(t: ^testing.T) {
	f := setup_update_test_fixture(t, "termux_no_artifact")
	defer teardown_update_test_fixture(f)

	manifest_path := fmt.tprintf("/tmp/test_termux_manifest_%d_%d.json", os.get_pid(), time.now()._nsec)
	manifest := `{"version":"0.3.30","commit_sha":"c30","targets":{"linux-arm64":{"tarball_url":"https://example.com/heimdall-local-linux-arm64-v0.3.30.tar.gz","sha256":"hash_linux_arm64"}}}`
	testing.expect(t, os.write_entire_file(manifest_path, transmute([]byte)manifest) == nil, "wrote manifest")
	defer os.remove(manifest_path)

	bridge, ok, _ := iface.bridge_get_bridge(&f.br_repo, f.bridge_id)
	testing.expect(t, ok, "got bridge")
	bridge.status = .Online
	bridge.machine_os = "termux"
	bridge.machine_arch = "arm64"
	bridge.version = "0.3.29"
	_, save_ok, _ := iface.bridge_save_bridge(&f.br_repo, bridge)
	testing.expect(t, save_ok, "saved online termux bridge")
	_, accept_ok, _ := bridge_runtime_service.runtime_accept_hello(&f.registry, f.bridge_id, bridge_runtime_service.PROTOCOL_VERSION, "")
	testing.expect(t, accept_ok, "accepted bridge in registry")

	catalog := bridge_service.Bridge_Update_Catalog{manifest_path = manifest_path}
	f.br_svc.catalog = &catalog

	b := strings.builder_make()
	defer strings.builder_destroy(&b)
	write_bridge_json(&b, bridge, nil, &catalog)
	out := strings.to_string(b)
	testing.expect(t, strings.contains(out, "\"target\":\"termux-arm64\""), "termux target serialized")
	testing.expect(t, strings.contains(out, "\"update_available\":true"), "newer release reported")
	testing.expect(t, strings.contains(out, "\"update_artifact_available\":false"), "not available for this target")

	req := Request{
		method = "POST",
		path = fmt.tprintf("/api/v1/bridges/%s/update", f.bridge_id),
		body = `{"target_version":"latest","force":true}`,
		request_id = "req_termux_no_artifact",
		remote_addr = "127.0.0.1:4444",
		headers = f.user_headers,
	}
	resp := bridge_update_handler(rawptr(&f.bh), req)
	testing.expect_value(t, resp.status, 400)
	testing.expect(t, strings.contains(resp.body, "not available for this target (termux-arm64)"), "target named in error")
	testing.expect(t, !strings.contains(resp.body, "linux-arm64"), "never offers the linux bundle")
	testing.expect(t, !f.sink_rec.sent, "no update command dispatched")
}

@(test)
test_bridge_update_failure_progress_is_persisted :: proc(t: ^testing.T) {
	f := setup_update_test_fixture(t, "failed_progress")
	defer teardown_update_test_fixture(f)

	saved, save_err := bridge_service.record_bridge_update_progress(
		&f.br_svc,
		f.bridge_id,
		"failed",
		"tarball download failed (HTTP 404)",
		20,
	)
	testing.expect(t, saved, "failure progress persisted")
	testing.expect_value(t, save_err.code, domain.Error_Code.None)
	bridge, found, _ := iface.bridge_get_bridge(&f.br_repo, f.bridge_id)
	testing.expect(t, found, "bridge reloaded")
	defer if found do domain.bridge_destroy(&bridge)
	testing.expect_value(t, bridge.update_status, "failed")
	testing.expect_value(t, bridge.update_message, "tarball download failed (HTTP 404)")
	testing.expect_value(t, bridge.update_progress, 20)
	testing.expect_value(t, bridge.update_error, "tarball download failed (HTTP 404)")
}

// Remote uninstall audit capture. One test drives every case so the process-wide
// hook is never shared between parallel tests.
@(private = "file")
g_uninstall_audit: [dynamic]string

@(private = "file")
_test_uninstall_audit_hook :: proc(outcome, bridge_id, user_id, command_id, request_id, detail: string) {
	append(&g_uninstall_audit, fmt.aprintf("%s %s %s", outcome, bridge_id, request_id))
}

// F20 / REQ-ENR-10: POST /api/v1/bridges/{id}/uninstall. Another account is refused
// (owner check) and nothing is sent; the owner's request reaches an ONLINE bridge as
// a bridge_uninstall frame; an offline bridge is 422; every request is audited.
@(test)
test_bridge_uninstall_owner_only_online_and_audited :: proc(t: ^testing.T) {
	f := setup_update_test_fixture(t, "uninstall")
	defer teardown_update_test_fixture(f)
	bridge_service.bridge_uninstall_audit_hook = _test_uninstall_audit_hook
	defer {
		bridge_service.bridge_uninstall_audit_hook = nil
		for line in g_uninstall_audit do delete(line)
		delete(g_uninstall_audit)
		g_uninstall_audit = nil
	}
	path := fmt.tprintf("/api/v1/bridges/%s/uninstall", f.bridge_id)

	// Offline: the bridge cannot be told; nothing is sent.
	resp := bridge_uninstall_handler(rawptr(&f.bh), Request{method = "POST", path = path, body = `{}`, request_id = "req_uninst_offline", remote_addr = "127.0.0.1:4444", headers = f.user_headers})
	testing.expectf(t, resp.status == 422, "offline bridge: expected 422, got %d (%s)", resp.status, resp.body)
	testing.expect(t, !f.sink_rec.sent, "nothing sent to an offline bridge")

	bridge, ok, _ := iface.bridge_get_bridge(&f.br_repo, f.bridge_id)
	testing.expect(t, ok, "got bridge")
	bridge.status = .Online
	_, save_ok, _ := iface.bridge_save_bridge(&f.br_repo, bridge)
	testing.expect(t, save_ok, "saved online bridge")
	_, accept_ok, _ := bridge_runtime_service.runtime_accept_hello(&f.registry, f.bridge_id, bridge_runtime_service.PROTOCOL_VERSION, "")
	testing.expect(t, accept_ok, "bridge is live")

	// Another account: refused, no frame.
	other := http_test_login(t, &f.auth_svc, "uninstall_other_account")
	resp = bridge_uninstall_handler(rawptr(&f.bh), Request{method = "POST", path = path, body = `{}`, request_id = "req_uninst_other", remote_addr = "127.0.0.1:4444", headers = other})
	testing.expectf(t, resp.status == 403 || resp.status == 404, "non-owner: expected 403/404, got %d (%s)", resp.status, resp.body)
	testing.expect(t, !f.sink_rec.sent, "a non-owner's request sends nothing")

	// Unauthenticated: 401.
	resp = bridge_uninstall_handler(rawptr(&f.bh), Request{method = "POST", path = path, body = `{}`, request_id = "req_uninst_anon", remote_addr = "192.168.1.1:1234"})
	testing.expect_value(t, resp.status, 401)

	// Owner, online: the frame goes to that bridge.
	resp = bridge_uninstall_handler(rawptr(&f.bh), Request{method = "POST", path = path, body = `{"purge":true,"sealed_op":"vault:v2:uninstall"}`, request_id = "req_uninst_owner", remote_addr = "127.0.0.1:4444", headers = f.user_headers})
	testing.expectf(t, resp.status == 202, "owner: expected 202, got %d (%s)", resp.status, resp.body)
	testing.expect(t, f.sink_rec.sent, "frame sent")
	testing.expect_value(t, f.sink_rec.last_cmd.bridge_id, f.bridge_id)
	testing.expect(t, strings.contains(f.sink_rec.last_cmd.body_json, `"type":"bridge_uninstall"`), "bridge_uninstall frame")
	testing.expect(t, strings.contains(f.sink_rec.last_cmd.body_json, `"mode":"purge"`), "purge mode")
	testing.expect(t, strings.contains(f.sink_rec.last_cmd.body_json, `"sealed_op":"vault:v2:uninstall"`), "the user's seal is relayed")
	testing.expect(t, strings.contains(resp.body, f.sink_rec.last_cmd.command_id), "response carries the command id")

	testing.expect_value(t, len(g_uninstall_audit), 3)
	if len(g_uninstall_audit) == 3 {
		testing.expect_value(t, g_uninstall_audit[0], fmt.tprintf("offline %s req_uninst_offline", f.bridge_id))
		testing.expect_value(t, g_uninstall_audit[1], fmt.tprintf("denied %s req_uninst_other", f.bridge_id))
		testing.expect_value(t, g_uninstall_audit[2], fmt.tprintf("dispatched %s req_uninst_owner", f.bridge_id))
	}
}

// Restart audit capture; like the uninstall hook it is process-wide, so one test
// drives every case.
@(private = "file")
g_restart_audit: [dynamic]string

@(private = "file")
_test_restart_audit_hook :: proc(outcome, bridge_id, user_id, command_id, request_id, detail: string) {
	append(&g_restart_audit, fmt.aprintf("%s %s", outcome, request_id))
}

@(private = "file")
_test_restart_clock_now :: proc(ctx: rawptr) -> string { return (^string)(ctx)^ }

@(private = "file")
_test_restart_reset_sink :: proc(f: ^update_handler_wire_fixture) {
	if f.sink_rec.sent {
		delete(f.sink_rec.last_cmd.bridge_id)
		delete(f.sink_rec.last_cmd.command_id)
		delete(f.sink_rec.last_cmd.body_json)
	}
	f.sink_rec = {}
}

@(private = "file")
_test_restart_set_bridge :: proc(t: ^testing.T, f: ^update_handler_wire_fixture, features, update_status: string) {
	bridge, ok, _ := iface.bridge_get_bridge(&f.br_repo, f.bridge_id)
	testing.expect(t, ok, "got bridge")
	bridge.status = .Online
	delete(bridge.capabilities_json)
	bridge.capabilities_json = strings.concatenate({`{"capabilities":[],"features":[`, features, `]}`})
	delete(bridge.update_status)
	bridge.update_status = strings.clone(update_status)
	saved, save_ok, _ := iface.bridge_save_bridge(&f.br_repo, bridge)
	testing.expect(t, save_ok, "saved bridge")
	if save_ok do domain.bridge_destroy(&saved)
}

// REQ-BRR-1/4/5/6: POST /api/v1/bridges/{id}/restart. Owner only and sealed;
// offline, outdated, non-service and updating bridges get specific messages and
// no frame; the owner's request sends one bridge_restart frame; a repeat while it
// is in flight joins it; past the join window, or after a failure, a new one is
// sent; the next hello ends it. Every request is audited.
@(test)
test_bridge_restart_owner_only_idempotent_and_audited :: proc(t: ^testing.T) {
	f := setup_update_test_fixture(t, "restart")
	defer teardown_update_test_fixture(f)
	now := "2026-12-27T10:00:00Z"
	f.clock = platform.Clock{ctx = rawptr(&now), now = _test_restart_clock_now}
	bridge_service.bridge_restart_audit_hook = _test_restart_audit_hook
	// The in-flight map is process-lifetime heap state that the test runner's own
	// tracker does not see; track it here so an overwritten key or a forgotten
	// command id shows up as a leak.
	bridge_service.bridge_restart_forget_all()
	inflight_track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&inflight_track, context.allocator)
	bridge_service.bridge_restart_allocator = mem.tracking_allocator(&inflight_track)
	defer {
		bridge_service.bridge_restart_audit_hook = nil
		for line in g_restart_audit do delete(line)
		delete(g_restart_audit)
		g_restart_audit = nil
		bridge_service.bridge_restart_forget_all()
		testing.expectf(t, len(inflight_track.allocation_map) == 0, "in-flight map leaked %d allocation(s)", len(inflight_track.allocation_map))
		testing.expectf(t, len(inflight_track.bad_free_array) == 0, "in-flight map bad frees: %d", len(inflight_track.bad_free_array))
		bridge_service.bridge_restart_allocator = {}
		mem.tracking_allocator_destroy(&inflight_track)
	}
	path := fmt.tprintf("/api/v1/bridges/%s/restart", f.bridge_id)
	sealed := `{"sealed_op":"vault:v2:00aa:e1:cmVzdGFydA"}`
	post :: proc(f: ^update_handler_wire_fixture, path, body, request_id: string, headers: []contracts.HTTP_Header) -> Response {
		return bridge_restart_handler(rawptr(&f.bh), Request{method = "POST", path = path, body = body, request_id = request_id, remote_addr = "127.0.0.1:4444", headers = headers})
	}

	// Offline: 422 with the offline copy; nothing sent.
	resp := post(f, path, sealed, "rst_offline", f.user_headers)
	testing.expectf(t, resp.status == 422, "offline: expected 422, got %d (%s)", resp.status, resp.body)
	testing.expect(t, strings.contains(resp.body, "offline"), "offline copy")
	testing.expect(t, !f.sink_rec.sent, "nothing sent to an offline bridge")

	_, accept_ok, _ := bridge_runtime_service.runtime_accept_hello(&f.registry, f.bridge_id, bridge_runtime_service.PROTOCOL_VERSION, "")
	testing.expect(t, accept_ok, "bridge is live")

	// An older bridge (no restart feature): update first.
	_test_restart_set_bridge(t, f, "", "idle")
	resp = post(f, path, sealed, "rst_old", f.user_headers)
	testing.expect_value(t, resp.status, 422)
	testing.expect(t, strings.contains(resp.body, "Update the bridge"), "update-required copy")
	// A bridge that is not a registered service (REQ-BRR-5).
	_test_restart_set_bridge(t, f, `"bridge_restart_unavailable_v1"`, "idle")
	resp = post(f, path, sealed, "rst_noservice", f.user_headers)
	testing.expect_value(t, resp.status, 422)
	testing.expect(t, strings.contains(resp.body, "background service"), "not-service copy")
	{
		br, _, _ := iface.bridge_get_bridge(&f.br_repo, f.bridge_id)
		defer domain.bridge_destroy(&br)
		b := strings.builder_make(context.temp_allocator)
		write_bridge_json(&b, br, &f.ag_svc)
		testing.expect(t, strings.contains(strings.to_string(b), `"restart_support":"not_service"`), "restart_support in the bridge JSON")
	}
	testing.expect(t, !f.sink_rec.sent, "unsupported bridges get no frame")

	_test_restart_set_bridge(t, f, `"bridge_restart_v1"`, "idle")
	// Another account: refused; anonymous: 401; no seal: 400.
	other := http_test_login(t, &f.auth_svc, "restart_other_account")
	resp = post(f, path, sealed, "rst_other", other)
	testing.expectf(t, resp.status == 403 || resp.status == 404, "non-owner: expected 403/404, got %d", resp.status)
	resp = bridge_restart_handler(rawptr(&f.bh), Request{method = "POST", path = path, body = sealed, request_id = "rst_anon", remote_addr = "192.168.1.1:1234"})
	testing.expect_value(t, resp.status, 401)
	resp = post(f, path, `{}`, "rst_unsealed", f.user_headers)
	testing.expect_value(t, resp.status, 400)
	testing.expect(t, !f.sink_rec.sent, "refused requests send nothing")

	// An update in progress: 409, no frame.
	_test_restart_set_bridge(t, f, `"bridge_restart_v1"`, "downloading")
	resp = post(f, path, sealed, "rst_updating", f.user_headers)
	testing.expect_value(t, resp.status, 409)
	testing.expect(t, !f.sink_rec.sent, "no restart during an update")

	// Owner, supported, idle: one sealed bridge_restart frame; the row says restarting.
	_test_restart_set_bridge(t, f, `"bridge_restart_v1"`, "idle")
	resp = post(f, path, sealed, "rst_owner", f.user_headers)
	testing.expectf(t, resp.status == 202, "owner: expected 202, got %d (%s)", resp.status, resp.body)
	testing.expect(t, f.sink_rec.sent, "frame sent")
	testing.expect_value(t, f.sink_rec.last_cmd.bridge_id, f.bridge_id)
	testing.expect(t, strings.contains(f.sink_rec.last_cmd.body_json, `"type":"bridge_restart"`), "bridge_restart frame")
	testing.expect(t, strings.contains(f.sink_rec.last_cmd.body_json, `"sealed_op":"vault:v2:00aa:e1:cmVzdGFydA"`), "the seal is relayed unchanged")
	first_cmd := strings.clone(f.sink_rec.last_cmd.command_id, context.temp_allocator)
	testing.expect(t, strings.has_prefix(first_cmd, "cmd_rst_"), "restart command id")
	testing.expect(t, strings.contains(resp.body, first_cmd), "response carries the command id")
	{
		br, _, _ := iface.bridge_get_bridge(&f.br_repo, f.bridge_id)
		defer domain.bridge_destroy(&br)
		testing.expect_value(t, br.update_status, contracts.BRIDGE_RESTART_STATUS_RESTARTING)
	}

	// A second click while it is in flight joins it: same id, no second frame.
	_test_restart_reset_sink(f)
	now = "2026-12-27T10:02:00Z"
	resp = post(f, path, sealed, "rst_repeat", f.user_headers)
	testing.expect_value(t, resp.status, 200)
	testing.expect(t, strings.contains(resp.body, `"joined":true`), "joined")
	testing.expect(t, strings.contains(resp.body, first_cmd), "joined the same command")
	testing.expect(t, !f.sink_rec.sent, "a repeat click does not stack restarts")

	// Two requests in a row where the second read the row before the first saved it
	// (two tabs, a double POST): the in-flight entry, checked under the lock, still
	// joins it. Simulated by putting the row back to idle while the entry is live.
	_test_restart_set_bridge(t, f, `"bridge_restart_v1"`, "idle")
	resp = post(f, path, sealed, "rst_race", f.user_headers)
	testing.expect_value(t, resp.status, 200)
	testing.expect(t, strings.contains(resp.body, first_cmd), "the racing request joined the same command")
	testing.expect(t, !f.sink_rec.sent, "a racing request does not send a second frame")
	testing.expect_value(t, bridge_service.bridge_restart_inflight_count(), 1)

	// Past the join window a bridge that never came back may be asked again.
	now = "2026-12-27T10:06:00Z"
	resp = post(f, path, sealed, "rst_stale", f.user_headers)
	testing.expect_value(t, resp.status, 202)
	testing.expect(t, f.sink_rec.sent, "a stale restart is sent again")

	// The bridge's failure report is terminal and shown as is; a retry dispatches.
	persisted, _ := bridge_service.record_bridge_update_progress(&f.br_svc, f.bridge_id, contracts.BRIDGE_RESTART_STATUS_FAILED, "Couldn't stop the terminal host.", 0)
	testing.expect(t, persisted, "restart_failed accepted")
	{
		br, _, _ := iface.bridge_get_bridge(&f.br_repo, f.bridge_id)
		defer domain.bridge_destroy(&br)
		testing.expect_value(t, br.update_status, contracts.BRIDGE_RESTART_STATUS_FAILED)
		testing.expect_value(t, br.update_error, "Couldn't stop the terminal host.")
	}
	testing.expect_value(t, bridge_service.bridge_restart_inflight_count(), 0) // the failure ends the in-flight record
	// Retry within the join window of the failed one: a new frame, no join.
	now = "2026-12-27T10:07:00Z"
	_test_restart_reset_sink(f)
	resp = post(f, path, sealed, "rst_retry", f.user_headers)
	testing.expect_value(t, resp.status, 202)
	testing.expect(t, f.sink_rec.sent, "a retry after a failure is a new restart")
	testing.expect(t, f.sink_rec.sent && f.sink_rec.last_cmd.command_id != first_cmd, "the retry has its own command id")
	testing.expect_value(t, bridge_service.bridge_restart_inflight_count(), 1)

	// The restarted bridge's hello ends the restart (REQ-BRR-2).
	connected, connect_ok, _ := bridge_service.bridge_runtime_connect(&f.br_svc, f.bridge_token, "test-box", "linux", "amd64", "")
	testing.expect(t, connect_ok, "bridge reconnected")
	if connect_ok do domain.bridge_destroy(&connected)
	{
		br, _, _ := iface.bridge_get_bridge(&f.br_repo, f.bridge_id)
		defer domain.bridge_destroy(&br)
		testing.expect_value(t, br.update_status, "idle")
	}
	testing.expect_value(t, bridge_service.bridge_restart_inflight_count(), 0) // the hello ends the in-flight record

	want := []string{"offline rst_offline", "unsupported rst_old", "unsupported rst_noservice", "denied rst_other", "failed rst_unsealed",
		"busy rst_updating", "dispatched rst_owner", "joined rst_repeat", "joined rst_race", "dispatched rst_stale", "dispatched rst_retry"}
	testing.expect_value(t, len(g_restart_audit), len(want))
	for line, i in g_restart_audit {
		if i < len(want) do testing.expect_value(t, line, want[i])
	}
}

@(test)
test_bridge_auto_update_catalog_auth :: proc(t: ^testing.T) {
    f := setup_update_test_fixture(t, "auto-catalog")
    defer teardown_update_test_fixture(f)
    req := Request{method = "GET", path = "/api/v1/bridge/update-catalog", request_id = "auto-catalog", remote_addr = "192.0.2.1:1234"}
    testing.expect_value(t, bridge_auto_update_catalog_handler(rawptr(&f.bh), req).status, 401)
    req.headers = {{name = "Authorization", value = fmt.tprintf("Bearer %s", f.bridge_token)}}
    cat := bridge_service.Bridge_Update_Catalog{override_version = "9.0.0", override_download_url = "https://example.test/bundle.tar.gz", override_sha256 = "a"}
    f.br_svc.catalog = &cat
    response := bridge_auto_update_catalog_handler(rawptr(&f.bh), req)
    testing.expect_value(t, response.status, 200)
    testing.expect(t, strings.contains(response.body, "9.0.0"))
}

@(test)
test_bridge_auto_update_config_authorization :: proc(t: ^testing.T) {
    f := setup_update_test_fixture(t, "auto-config")
    defer teardown_update_test_fixture(f)
    req := Request{method = "GET", path = fmt.tprintf("/api/v1/bridges/%s/auto-update", f.bridge_id), request_id = "auto-config", remote_addr = "192.0.2.1:1234"}
    testing.expect_value(t, bridge_auto_update_config_handler(rawptr(&f.bh), req).status, 401)
    req.headers = f.user_headers
    req.method = "PUT"
    req.body = "{\"enabled\":\"false\"}"
    testing.expect_value(t, bridge_auto_update_config_handler(rawptr(&f.bh), req).status, 400)
    req.body = "{\"enabled\":false}"
    response := bridge_auto_update_config_handler(rawptr(&f.bh), req)
    testing.expect(t, response.status >= 400, "offline settings never report a successful save")
    other := http_test_login(t, &f.auth_svc, "auto_update_other_owner")
    req.headers = other
    response = bridge_auto_update_config_handler(rawptr(&f.bh), req)
    testing.expect(t, response.status == 403 || response.status == 404, "another account cannot edit the profile")
}

// Discovery reuses the owner-only live filesystem relay; history must never be
// available through an unauthenticated or cross-owner request.
@(test)
test_session_projects_owner_authorization :: proc(t: ^testing.T) {
	f := setup_update_test_fixture(t, "session-projects")
	defer teardown_update_test_fixture(f)
	path := fmt.tprintf("/api/v1/bridges/%s/session-projects", f.bridge_id)
	resp := list_bridge_session_projects_handler(rawptr(&f.bh), Request{method = "GET", path = path, request_id = "history-anon", remote_addr = "192.168.1.1:1234"})
	testing.expect_value(t, resp.status, 401)
	other := http_test_login(t, &f.auth_svc, "session-history-other")
	resp = list_bridge_session_projects_handler(rawptr(&f.bh), Request{method = "GET", path = path, request_id = "history-other", remote_addr = "127.0.0.1:4444", headers = other})
	testing.expect(t, resp.status == 403 || resp.status == 404)
	resp = list_bridge_session_projects_handler(rawptr(&f.bh), Request{method = "GET", path = path, request_id = "history-owner", remote_addr = "127.0.0.1:4444", headers = f.user_headers})
	testing.expect_value(t, resp.status, 409)
	testing.expect(t, !f.sink_rec.sent, "no discovery sent when unauthorized or offline")
}


@(private = "file")
Session_Discovery_Peer :: struct {
	f: ^update_handler_wire_fixture,
	socket: net.TCP_Socket,
	generation: int,
	received: bool,
	correlated: bool,
}

@(private = "file")
session_discovery_peer :: proc(data: rawptr) {
	peer := (^Session_Discovery_Peer)(data)
	reader: ws.Frame_Reader
	defer ws.reader_destroy(&reader)
	_, command, ok := ws.read_frame(peer.socket, &reader, time.Second)
	if !ok do return
	defer delete(command)
	peer.received = json_string(command, "type", context.temp_allocator) == "session_projects"
	id := json_string(command, "command_id", context.temp_allocator)
	reply := fmt.tprintf(`{{"type":"session_projects_result","command_id":"%s","ok":true,"projects":[{{"source":"Codex","path":"/fixture/app","canonical_path":"/fixture/app","description":"App is a calendar service.","sessions":2,"last_session_at":"2026-10-31T10:00:00Z"}}],"truncated":false}}`, id)
	chunks: [dynamic]Bridge_Chunk_Reassembly
	defer bridge_chunk_reassemblies_free(&chunks)
	peer.correlated = bridge_ws_process_frame(&peer.f.bh, peer.f.bridge_id, peer.generation, peer.socket, &chunks, strings.clone(reply))
}

@(test)
test_session_projects_authorized_roundtrip :: proc(t: ^testing.T) {
	f := setup_update_test_fixture(t, "session-projects-roundtrip")
	defer teardown_update_test_fixture(f)
	bridge, ok, _ := iface.bridge_get_bridge(&f.br_repo, f.bridge_id)
	if !testing.expect(t, ok) do return
	defer domain.bridge_destroy(&bridge)
	bridge.status = .Online
	_, saved, _ := iface.bridge_save_bridge(&f.br_repo, bridge)
	testing.expect(t, saved)
	_, generation, live := project_service.bridge_runtime_registry_accept_live(&f.registry, f.bridge_id, false, "", f.owner_user_id)
	if !testing.expect(t, live) do return
	defer project_service.bridge_runtime_registry_destroy(&f.registry)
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
	project_service.bridge_runtime_registry_set_command_socket(&f.registry, f.bridge_id, hub, generation)
	peer := Session_Discovery_Peer{f = f, socket = socket, generation = generation}
	worker := thread.create_and_start_with_data(&peer, session_discovery_peer)
	response := list_bridge_session_projects_handler(rawptr(&f.bh), Request{method = "GET", path = fmt.tprintf("/api/v1/bridges/%s/session-projects", f.bridge_id), request_id = "history-roundtrip", remote_addr = "127.0.0.1:4444", headers = f.user_headers})
	thread.join(worker)
	thread.destroy(worker)
	defer delete(response.body)
	testing.expect_value(t, response.status, 200)
	testing.expect(t, peer.received && peer.correlated)
	testing.expect(t, strings.contains(response.body, `"path":"/fixture/app"`))
	testing.expect(t, strings.contains(response.body, `"sessions":2`))
	testing.expect(t, strings.contains(response.body, `"description":"App is a calendar service."`))
}


// --- Context-window settings relay (T9) -------------------------------------

@(test)
test_context_window_request_parse_rules :: proc(t: ^testing.T) {
	r, _, ok := context_window_request_parse("GET", "", "")
	testing.expect(t, ok)
	testing.expect_value(t, r.op, "list")

	r, _, ok = context_window_request_parse("PUT", "", `{"provider":"claude","model":"opus","context_window":500000}`)
	testing.expect(t, ok)
	testing.expect_value(t, r.op, "set")
	testing.expect_value(t, r.provider, "claude")
	testing.expect_value(t, r.model, "opus")
	testing.expect_value(t, r.context_window, i64(500000))

	r, _, ok = context_window_request_parse("PUT", "", `{"provider":"claude","model":"opus","context_window":100000}`)
	testing.expect(t, ok, "exactly the minimum is accepted")

	err: domain.Domain_Error
	r, err, ok = context_window_request_parse("PUT", "", `{"provider":"claude","model":"opus","context_window":99999}`)
	testing.expect(t, !ok, "below 100K is rejected server-side")
	testing.expect_value(t, err.code, domain.Error_Code.Validation_Failed)
	testing.expect(t, strings.contains(err.details_json, "below_minimum"))

	r, err, ok = context_window_request_parse("PUT", "", `{"provider":"claude","model":"opus","context_window":100000001}`)
	testing.expect(t, !ok)
	testing.expect(t, strings.contains(err.details_json, "above_maximum"))

	_, _, ok = context_window_request_parse("PUT", "", `{"provider":"claude","model":"opus","context_window":"500000"}`)
	testing.expect(t, !ok, "a string value is rejected")
	_, _, ok = context_window_request_parse("PUT", "", `{"provider":"claude","model":"opus","context_window":150000.5}`)
	testing.expect(t, !ok, "a fractional value is rejected")
	_, _, ok = context_window_request_parse("PUT", "", `{"provider":"claude","model":"opus"}`)
	testing.expect(t, !ok, "a missing value is rejected")
	r, err, ok = context_window_request_parse("PUT", "", `{"provider":" ","model":"opus","context_window":500000}`)
	testing.expect(t, !ok)
	testing.expect(t, strings.contains(err.details_json, "invalid_provider"))
	r, err, ok = context_window_request_parse("PUT", "", `{"provider":"claude","context_window":500000}`)
	testing.expect(t, !ok)
	testing.expect(t, strings.contains(err.details_json, "invalid_model"))

	r, _, ok = context_window_request_parse("DELETE", "provider=claude&model=claude-opus-4%5B1m%5D", "")
	testing.expect(t, ok)
	testing.expect_value(t, r.op, "clear")
	testing.expect_value(t, r.model, "claude-opus-4[1m]")
	r, _, ok = context_window_request_parse("DELETE", "", `{"provider":"codex","model":"gpt-5"}`)
	testing.expect(t, ok, "clear also accepts a JSON body")
	testing.expect_value(t, r.provider, "codex")
	_, _, ok = context_window_request_parse("DELETE", "provider=codex", "")
	testing.expect(t, !ok, "clear needs a model")
	_, _, ok = context_window_request_parse("POST", "", "")
	testing.expect(t, !ok)
}

@(test)
test_context_window_bridge_error_mapping :: proc(t: ^testing.T) {
	e := context_window_bridge_error("too_many_overrides")
	testing.expect_value(t, e.code, domain.Error_Code.Validation_Failed)
	testing.expect_value(t, e.details_json, `{"bridge_error":"too_many_overrides"}`)
	e = context_window_bridge_error("persist_failed")
	testing.expect_value(t, e.code, domain.Error_Code.Internal_Error)
	e = context_window_bridge_error(`evil"code`)
	testing.expect_value(t, e.details_json, `{"bridge_error":"unknown"}`, )
}

@(test)
test_context_window_relay_authorization :: proc(t: ^testing.T) {
	f := setup_update_test_fixture(t, "ctxwin-auth")
	defer teardown_update_test_fixture(f)
	path := fmt.tprintf("/api/v1/bridges/%s/context-windows", f.bridge_id)
	req := Request{method = "GET", path = path, request_id = "ctxwin-anon", remote_addr = "192.0.2.1:1234"}
	testing.expect_value(t, bridge_context_windows_handler(rawptr(&f.bh), req).status, 401)
	req.headers = f.user_headers
	req.method = "PUT"
	req.body = `{"provider":"claude","model":"opus","context_window":50000}`
	testing.expect_value(t, bridge_context_windows_handler(rawptr(&f.bh), req).status, 400)
	testing.expect(t, !f.sink_rec.sent, "an invalid value never reaches the bridge")
	req.method = "GET"
	req.body = ""
	response := bridge_context_windows_handler(rawptr(&f.bh), req)
	testing.expect(t, response.status >= 400, "an offline bridge never reports a list")
	other := http_test_login(t, &f.auth_svc, "ctxwin_other_owner")
	req.headers = other
	response = bridge_context_windows_handler(rawptr(&f.bh), req)
	testing.expect(t, response.status == 403 || response.status == 404, "another account cannot read or edit the windows")
}

@(private = "file")
Context_Window_Peer :: struct {
	f:          ^update_handler_wire_fixture,
	socket:     net.TCP_Socket,
	generation: int,
	reply_fmt:  string, // %s receives the command id
	command:    string, // the frame the hub sent (temp-cloned)
	correlated: bool,
}

@(private = "file")
context_window_peer :: proc(data: rawptr) {
	peer := (^Context_Window_Peer)(data)
	reader: ws.Frame_Reader
	defer ws.reader_destroy(&reader)
	_, command, ok := ws.read_frame(peer.socket, &reader, time.Second)
	if !ok do return
	defer delete(command)
	peer.command = strings.clone(command)
	id := json_string(command, "command_id", context.temp_allocator)
	reply := fmt.aprintf(peer.reply_fmt, id)
	chunks: [dynamic]Bridge_Chunk_Reassembly
	defer bridge_chunk_reassemblies_free(&chunks)
	peer.correlated = bridge_ws_process_frame(&peer.f.bh, peer.f.bridge_id, peer.generation, peer.socket, &chunks, reply)
}

// context_window_roundtrip runs one request against a live loopback bridge that
// answers with reply_fmt, and returns the response plus the frame the hub sent.
@(private = "file")
context_window_roundtrip :: proc(t: ^testing.T, tag: string, req_in: Request, reply_fmt: string) -> (response: Response, command: string, correlated: bool) {
	f := setup_update_test_fixture(t, tag)
	defer teardown_update_test_fixture(f)
	bridge, ok, _ := iface.bridge_get_bridge(&f.br_repo, f.bridge_id)
	if !testing.expect(t, ok) do return
	defer domain.bridge_destroy(&bridge)
	bridge.status = .Online
	_, saved, _ := iface.bridge_save_bridge(&f.br_repo, bridge)
	testing.expect(t, saved)
	_, generation, live := project_service.bridge_runtime_registry_accept_live(&f.registry, f.bridge_id, false, "", f.owner_user_id)
	if !testing.expect(t, live) do return
	defer project_service.bridge_runtime_registry_destroy(&f.registry)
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
	project_service.bridge_runtime_registry_set_command_socket(&f.registry, f.bridge_id, hub, generation)
	peer := Context_Window_Peer{f = f, socket = socket, generation = generation, reply_fmt = reply_fmt}
	worker := thread.create_and_start_with_data(&peer, context_window_peer, init_context = context) // share the tracking allocator: the hub frees what the peer allocates
	req := req_in
	req.path = fmt.tprintf("/api/v1/bridges/%s/context-windows", f.bridge_id)
	req.remote_addr = "127.0.0.1:4444"
	req.headers = f.user_headers
	response = bridge_context_windows_handler(rawptr(&f.bh), req)
	thread.join(worker)
	thread.destroy(worker)
	command = strings.clone(peer.command, context.temp_allocator)
	delete(peer.command)
	return response, command, peer.correlated
}

CTXWIN_TEST_STATE :: `"default_window":200000,"min_window":100000,"max_window":100000000,"warn_pct":40,"rollover_pct":70,"entries":[],"overrides":[{{"provider":"claude","model":"opus","context_window":500000}}],"windows":[{{"provider":"claude","model":"opus","context_window":500000,"source":"override"}},{{"provider":"codex","model":"gpt-5","context_window":200000,"source":"default"}}]`

@(test)
test_context_window_relay_set_roundtrip :: proc(t: ^testing.T) {
	reply := `{{"type":"context_window_op_result","command_id":"%s","op":"set","ok":true,` + CTXWIN_TEST_STATE + `}}`
	response, command, correlated := context_window_roundtrip(t, "ctxwin-set", Request{method = "PUT", request_id = "ctxwin-set", body = `{"provider":"claude","model":"opus","context_window":500000}`}, reply)
	defer delete(response.body)
	testing.expectf(t, response.status == 200, "set relays and succeeds, got %d (%s)", response.status, response.body)
	testing.expect(t, correlated)
	testing.expect_value(t, json_string(command, "type", context.temp_allocator), "context_window_op")
	testing.expect_value(t, json_string(command, "op", context.temp_allocator), "set")
	testing.expect_value(t, json_string(command, "provider", context.temp_allocator), "claude")
	testing.expect_value(t, json_string(command, "model", context.temp_allocator), "opus")
	testing.expect_value(t, json_int(command, "context_window", 0), 500000)
	testing.expect(t, strings.contains(response.body, `"source":"override"`), "bridge state is returned verbatim")
	testing.expect(t, strings.contains(response.body, `"source":"default"`))
}

@(test)
test_context_window_relay_list_and_clear_roundtrip :: proc(t: ^testing.T) {
	reply := `{{"type":"context_window_op_result","command_id":"%s","op":"list","ok":true,` + CTXWIN_TEST_STATE + `}}`
	response, command, correlated := context_window_roundtrip(t, "ctxwin-list", Request{method = "GET", request_id = "ctxwin-list"}, reply)
	defer delete(response.body)
	testing.expect_value(t, response.status, 200)
	testing.expect(t, correlated)
	testing.expect_value(t, json_string(command, "op", context.temp_allocator), "list")
	testing.expect(t, strings.contains(response.body, `"min_window":100000`))

	reply = `{{"type":"context_window_op_result","command_id":"%s","op":"clear","ok":true,` + CTXWIN_TEST_STATE + `}}`
	clear_resp, clear_cmd, _ := context_window_roundtrip(t, "ctxwin-clear", Request{method = "DELETE", request_id = "ctxwin-clear", query = "provider=claude&model=opus"}, reply)
	defer delete(clear_resp.body)
	testing.expect_value(t, clear_resp.status, 200)
	testing.expect_value(t, json_string(clear_cmd, "op", context.temp_allocator), "clear")
	testing.expect_value(t, json_string(clear_cmd, "model", context.temp_allocator), "opus")
}

@(test)
test_context_window_relay_surfaces_bridge_errors :: proc(t: ^testing.T) {
	reply := `{{"type":"context_window_op_result","command_id":"%s","op":"set","ok":false,"error":"too_many_overrides",` + CTXWIN_TEST_STATE + `}}`
	response, _, _ := context_window_roundtrip(t, "ctxwin-err", Request{method = "PUT", request_id = "ctxwin-err", body = `{"provider":"claude","model":"sonnet","context_window":1000000}`}, reply)
	testing.expect_value(t, response.status, 400)
	testing.expect(t, strings.contains(response.body, "too_many_overrides"), "the bridge error code reaches the caller")
	delete(response.body)

	reply = `{{"type":"context_window_op_result","command_id":"%s","op":"set","ok":false,"error":"persist_failed",` + CTXWIN_TEST_STATE + `}}`
	response, _, _ = context_window_roundtrip(t, "ctxwin-persist", Request{method = "PUT", request_id = "ctxwin-persist", body = `{"provider":"claude","model":"sonnet","context_window":1000000}`}, reply)
	testing.expect_value(t, response.status, 500)
	testing.expect(t, strings.contains(response.body, "persist_failed"))
	delete(response.body)
}


@(test)
test_update_catalog_probe_status_codes :: proc(t: ^testing.T) {
    arena: virtual.Arena
    if !testing.expect_value(t, virtual.arena_init_growing(&arena), nil) do return
    defer virtual.arena_destroy(&arena)
    context.allocator = virtual.arena_allocator(&arena)
    f := setup_update_test_fixture(t, "prune-probe")
    defer teardown_update_test_fixture(f)
    impl: sqlite.Experiment_Repo_SQLite
    experiments := sqlite.new_experiment_repository(&impl, &f.conn)
    f.bh.experiments = &experiments
    req := Request{method = "GET", path = "/api/v1/bridge/update-catalog",
        request_id = "prune-probe", remote_addr = "192.0.2.1:1234",
        headers = {{name = "Authorization", value = fmt.tprintf("Bearer %s", f.bridge_token)}}}
    for enabled in ([]bool{false, true}) {
        saved, err := iface.experiment_set(&experiments, {owner_user_id = f.owner_user_id,
            key = domain.ACTIONS_EXPERIMENT_KEY, enabled = enabled, updated_at = "2026-11-22T00:00:00Z"})
        testing.expect(t, saved && err.code == .None)
        response := bridge_auto_update_catalog_handler(rawptr(&f.bh), req)
        testing.expectf(t, response.status >= 200 && response.status < 300,
            "live token with actions=%v: %d %s", enabled, response.status, response.body)
    }
    count, revoked, err := iface.bridge_revoke_tokens_for_bridge(&f.br_repo, f.bridge_id, "2026-11-22T00:00:00Z")
    testing.expect(t, revoked && count > 0 && err.code == .None)
    response := bridge_auto_update_catalog_handler(rawptr(&f.bh), req)
    testing.expectf(t, response.status == 401 || response.status == 403, "revoked token: %d %s", response.status, response.body)
}

@(test)
test_bridge_fleet_embedding_rejects_cross_owner_and_invalid_selection :: proc(t: ^testing.T) {
	f := setup_update_test_fixture(t, "fleet-embedding")
	defer teardown_update_test_fixture(f)
	req := Request{
		method = "PUT", path = fmt.tprintf("/api/v1/bridges/%s/fleet/embedding", f.bridge_id),
		request_id = "fleet-embedding", remote_addr = "192.0.2.1:1234",
		body = `{"tier":"small","idle_only":true}`,
	}
	testing.expect_value(t, bridge_embedding_config_handler(rawptr(&f.bh), req).status, 401)
	req.headers = http_test_login(t, &f.auth_svc, "embedding_other_owner")
	status := bridge_embedding_config_handler(rawptr(&f.bh), req).status
	testing.expect(t, status == 403 || status == 404)
	req.headers = f.user_headers
	req.body = `{"tier":"large","model":"bge-small-en-v1.5","idle_only":true}`
	testing.expect_value(t, bridge_embedding_config_handler(rawptr(&f.bh), req).status, 400)
}

// REQ-SEM-3: POST …/fleet/embedding/build relays a read-only Build now command.
@(test)
test_bridge_embedding_command_for_methods :: proc(t: ^testing.T) {
	get, get_ok := bridge_embedding_command_for("GET", "")
	testing.expect(t, get_ok && !get.write && !get.build_now)
	build, build_ok := bridge_embedding_command_for("POST", "")
	testing.expect(t, build_ok && build.build_now && !build.write, "Build now never writes the selection")
	testing.expect_value(t, build.type, contracts.BRIDGE_EMBEDDING_CONFIG_COMMAND)
	put, put_ok := bridge_embedding_command_for("PUT", `{"tier":"small","model":"bge-small-en-v1.5","idle_only":true}`)
	testing.expect(t, put_ok && put.write && !put.build_now && put.config.idle_only)
	_, bad_ok := bridge_embedding_command_for("PUT", `{"tier":"huge"}`)
	testing.expect(t, !bad_ok)
}


// The delivery details relay (delivery_details_handlers.odin) waits for the
// bridge's "<type>_result" reply; the hub must route those frames to the
// pending command rather than refuse them as unknown_frame_type.
@(test)
test_delivery_result_frames_are_not_refused :: proc(t: ^testing.T) {
	f := setup_update_test_fixture(t, "delivery-result-frames")
	defer teardown_update_test_fixture(f)
	_, generation, live := project_service.bridge_runtime_registry_accept_live(&f.registry, f.bridge_id, false, "", f.owner_user_id)
	if !testing.expect(t, live) do return
	defer project_service.bridge_runtime_registry_destroy(&f.registry)
	listener, listen_err := net.listen_tcp({address = net.IP4_Loopback, port = 0})
	if listen_err != nil do testing.fail_now(t, "loopback listen")
	defer net.close(listener)
	bound, _ := net.bound_endpoint(listener)
	peer, dial_err := net.dial_tcp(net.Endpoint{address = net.IP4_Loopback, port = bound.port})
	if dial_err != nil do testing.fail_now(t, "loopback dial")
	defer net.close(peer)
	hub, _, accept_err := net.accept_tcp(listener)
	if accept_err != nil do testing.fail_now(t, "loopback accept")
	defer net.close(hub)
	project_service.bridge_runtime_registry_set_command_socket(&f.registry, f.bridge_id, hub, generation)
	for frame_type in ([]string{"delivery_query_result", "delivery_probe_result"}) {
		chunks: [dynamic]Bridge_Chunk_Reassembly
		frame := fmt.aprintf(`{{"type":"%s","command_id":"cmd_dq_unmatched","ok":true,"data":{{}}}}`, frame_type)
		_ = bridge_ws_process_frame(&f.bh, f.bridge_id, generation, hub, &chunks, frame)
		bridge_chunk_reassemblies_free(&chunks)
	}
	reader: ws.Frame_Reader
	defer ws.reader_destroy(&reader)
	_, refusal, got := ws.read_frame(peer, &reader, 300 * time.Millisecond)
	if got do defer delete(refusal)
	testing.expectf(t, !got, "hub refused a delivery result frame: %s", refusal)
}
