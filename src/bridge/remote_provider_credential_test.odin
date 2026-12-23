#+build !windows
package main

// C3.3 (plan docs/plans/c3-remote-bridge-runtime-increments.md §3.5): the Claude home
// bootstrap every boot, and the sealed Claude credential opened in memory and set in
// a launched agent's env only (refetched with If-None-Match on every launch), never
// on disk, in the state blob or in a log. The envelopes come from the shared fixture
// tests/fixtures/provider_credential_envelope.json (a TEST key only).

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:testing"
import "core:time"
import vault "odin_test:lib/vault"

RPC_FIXTURE :: #load("../../tests/fixtures/provider_credential_envelope.json", string)

@(private = "file")
Rpc_Case :: struct {
	kind, env, plaintext, token: string,
}

@(private = "file")
Rpc_Fixture :: struct {
	vault_id, epoch_key, owner_user_id: string,
	epoch: u32,
	cases: []Rpc_Case,
}

// The fake hub behind bridge_remote_credential_fetch (guarded by bridge_test_config_mutex).
@(private = "file")
Rpc_Hub :: struct {
	stored:     bool,
	kind:       string,
	envelope:   string,
	version:    i64,
	down:       bool,     // no answer at all
	asked:      int,
	last_inm:   string,
}

@(private = "file")
rpc_hub: Rpc_Hub

@(private = "file")
rpc_fetch :: proc(if_none_match: string) -> (status: int, body: string, sent: bool) {
	h := &rpc_hub
	h.asked += 1
	h.last_inm = strings.clone(if_none_match, context.temp_allocator)
	if h.down do return 0, "", false
	if !h.stored do return 404, `{"error":{"code":"not_found"}}`, true
	if if_none_match == fmt.tprintf("\"%d\"", h.version) do return 304, "", true
	data, _ := json.marshal(struct {provider, kind, envelope: string, version: i64, updated_at: string}{"claude", h.kind, h.envelope, h.version, "2026-12-22T00:00:00Z"}, allocator = context.temp_allocator)
	return 200, strings.concatenate({`{"data":`, string(data), `,"meta":{}}`}, context.temp_allocator), true
}

@(private = "file")
rpc_fixture :: proc(t: ^testing.T) -> Rpc_Fixture {
	f: Rpc_Fixture
	err := json.unmarshal_string(RPC_FIXTURE, &f, json.Specification.JSON, context.temp_allocator)
	testing.expect(t, err == nil && len(f.cases) == 2, "the fixture parses")
	return f
}

@(private = "file")
rpc_keyring_fixture: Rpc_Fixture

@(private = "file")
rpc_keyring :: proc() -> (vault.Vault_Keyring, bool) {
	f := rpc_keyring_fixture
	key: [32]byte
	_ = vault.hex_decode_into(key[:], f.epoch_key)
	vid, _ := vault.vault_id_from_hex(f.vault_id)
	return vault.keyring_from_single_key(f.owner_user_id, vid, f.epoch, key[:])
}

@(private = "file")
Rpc_Saved :: struct {
	active: bool,
	fetch:  Remote_Provider_Credential_Fetch,
	kr:     proc() -> (vault.Vault_Keyring, bool),
}

// rpc_install: remote mode on, the fake hub and the fixture keyring. The caller holds
// bridge_test_config_mutex.
@(private = "file")
rpc_install :: proc(t: ^testing.T) -> (Rpc_Saved, Rpc_Fixture) {
	saved := Rpc_Saved{active = sync.atomic_load(&bridge_remote_active), fetch = bridge_remote_credential_fetch, kr = bridge_remote_credential_keyring}
	f := rpc_fixture(t)
	rpc_keyring_fixture = f
	rpc_hub = {}
	bridge_remote_credential_fetch = rpc_fetch
	bridge_remote_credential_keyring = rpc_keyring
	bridge_remote_provider_credential_forget()
	sync.atomic_store(&bridge_remote_active, true)
	return saved, f
}

@(private = "file")
rpc_restore :: proc(saved: Rpc_Saved) {
	bridge_remote_provider_credential_forget()
	sync.atomic_store(&bridge_remote_active, saved.active)
	bridge_remote_credential_fetch = saved.fetch
	bridge_remote_credential_keyring = saved.kr
	rpc_hub = {}
}

@(private = "file")
rpc_store :: proc(c: Rpc_Case, version: i64) {
	rpc_hub.stored, rpc_hub.kind, rpc_hub.envelope, rpc_hub.version = true, c.kind, c.token, version
}

// rpc_launch_env builds a Claude PTY launch the production way and returns its env
// as "NAME=value" (temp).
@(private = "file")
rpc_launch_env :: proc(t: ^testing.T, instance, run_dir: string, provider := "claude", extra: []string = nil) -> map[string]string {
	profile := Bridge_Provider_Profile{name = provider, command = {provider}, model_flag = "--model", prompt_delivery = "flag-injection", starter_prompt = "go"}
	base := make([dynamic]string, context.temp_allocator)
	append(&base, "HEIMDALL_AGENT_INSTANCE_ID=x")
	append(&base, ..extra)
	req, ok := bridge_pty_host_build_spawn_for_profile(instance, run_dir, profile, "model", "token", base[:])
	out := make(map[string]string, 16, context.temp_allocator)
	if !testing.expect(t, ok, "the spawn builds") do return out
	defer bridge_pty_host_spawn_request_delete(req)
	defer bridge_pty_host_untrack_instance_provider(instance)
	for kv in req.env do out[strings.clone(kv[0], context.temp_allocator)] = strings.clone(kv[1], context.temp_allocator)
	return out
}

@(private = "file")
rpc_tmp_root :: proc(name: string) -> string {
	dir := fmt.tprintf("/tmp/ham-rpc-%s-%d-%d", name, os.get_pid(), time.time_to_unix_nano(time.now()))
	_ = os.make_directory_all(dir, {.Read_User, .Write_User, .Execute_User})
	return dir
}

// rpc_tree_contains reports whether any regular file under dir holds needle.
@(private = "file")
rpc_tree_contains :: proc(dir, needle: string) -> bool {
	found := false
	w := os.walker_create(dir)
	defer os.walker_destroy(&w)
	for info in os.walker_walk(&w) {
		if info.type != .Regular do continue
		data, err := os.read_entire_file(info.fullpath, context.temp_allocator)
		if err == nil && strings.contains(string(data), needle) do found = true
	}
	return found
}

@(private = "file")
rpc_true :: proc(v: json.Value) -> bool {
	b, ok := v.(json.Boolean)
	return ok && bool(b)
}

@(private = "file")
rpc_num :: proc(v: json.Value) -> f64 {
	#partial switch n in v {
	case json.Integer: return f64(n)
	case json.Float:   return f64(n)
	}
	return -1
}

// ── Provider home ───────────────────────────────────────────────────────────────────

@(test)
test_remote_claude_home_has_onboarding_and_trust_after_every_boot :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex); defer sync.mutex_unlock(&bridge_test_config_mutex)
	context.allocator = context.temp_allocator
	home := rpc_tmp_root("home")
	defer os.remove_all(home)
	runs := strings.concatenate({home, "/.local/share/heimdall/scratch"})
	path := strings.concatenate({home, "/.claude.json"})

	check :: proc(t: ^testing.T, path: string, roots: []string, boot: int) -> json.Object {
		data, err := os.read_entire_file(path, context.temp_allocator)
		if !testing.expectf(t, err == nil, "boot %d wrote .claude.json", boot) do return nil
		v, perr := json.parse(data, json.DEFAULT_SPECIFICATION, true, context.temp_allocator)
		if !testing.expect(t, perr == nil) do return nil
		o := v.(json.Object)
		testing.expectf(t, rpc_true(o["hasCompletedOnboarding"]), "boot %d: onboarding done", boot)
		testing.expectf(t, rpc_true(o["bypassPermissionsModeAccepted"]), "boot %d: skip-permissions consent", boot)
		projects := o["projects"].(json.Object)
		for r in roots {
			entry, has := projects[r]
			testing.expectf(t, has && rpc_true(entry.(json.Object)["hasTrustDialogAccepted"]), "boot %d: %s trusted", boot, r)
		}
		st: posix.stat_t
		testing.expectf(t, posix.stat(strings.clone_to_cstring(path, context.temp_allocator), &st) == .OK && st.st_mode & {.IRGRP, .IWGRP, .IXGRP, .IROTH, .IWOTH, .IXOTH} == {}, "boot %d: owner-only file", boot)
		return o
	}

	// Through main's call: remote mode, the bridge's HOME (bridge_remote_root) and run base.
	saved_active, saved_root, saved_runs := sync.atomic_load(&bridge_remote_active), bridge_remote_root, bridge_config.local_endpoint_run_dir
	defer {sync.atomic_store(&bridge_remote_active, saved_active); bridge_remote_root = saved_root; bridge_config.local_endpoint_run_dir = saved_runs}
	bridge_remote_root, bridge_config.local_endpoint_run_dir = home, runs
	sync.atomic_store(&bridge_remote_active, false)
	bridge_remote_provider_home_bootstrap()
	testing.expect(t, !os.exists(path), "a local bridge's home is untouched")
	sync.atomic_store(&bridge_remote_active, true)

	// Boot 1: a fresh container.
	bridge_remote_provider_home_bootstrap()
	check(t, path, {home, runs}, 1)
	// The CLI then rewrites the file (state of its own, onboarding reset, another project).
	testing.expect(t, os.write_entire_file(path, transmute([]byte)string(`{"hasCompletedOnboarding":false,"numStartups":5,"projects":{"/work/x":{"allowedTools":[]}}}`)) == nil)
	// Boot 2 (a restart on a kept disk): the keys are back and the CLI's own are kept.
	bridge_remote_provider_home_bootstrap()
	o := check(t, path, {home, runs}, 2)
	if o != nil {
		testing.expect(t, rpc_num(o["numStartups"]) == 5, "the CLI's own keys are kept")
		_, kept := o["projects"].(json.Object)["/work/x"]
		testing.expect(t, kept, "the CLI's own project entry is kept")
	}
	// Boot 3: the disk is not kept between starts (no .claude.json in the blob).
	_ = os.remove(path)
	bridge_remote_provider_home_bootstrap()
	check(t, path, {home, runs}, 3)
	testing.expect(t, !remote_state_path_allowed(".claude.json"), "the Claude home is never in the state blob")
	// A relative home is refused (never written relative to the working directory).
	testing.expect(t, !remote_claude_home_bootstrap("relative/home", {"/x"}))
}

// ── Sealed credential ───────────────────────────────────────────────────────────────

@(test)
test_remote_sealed_credential_reaches_claude_code_oauth_token_of_launched_agent_and_nothing_on_disk_or_in_blob :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex); defer sync.mutex_unlock(&bridge_test_config_mutex)
	context.allocator = context.temp_allocator
	saved, f := rpc_install(t)
	defer rpc_restore(saved)
	oauth := f.cases[0]
	testing.expect_value(t, oauth.env, "CLAUDE_CODE_OAUTH_TOKEN")
	root := rpc_tmp_root("oauth")
	defer os.remove_all(root)
	// Some saved state of the bridge, as in a real container.
	cfg := strings.concatenate({root, "/.config/heimdall/bridges/brg_x"})
	_ = os.make_directory_all(cfg, {.Read_User, .Write_User, .Execute_User})
	_ = os.write_entire_file(strings.concatenate({cfg, "/identity_key"}), transmute([]byte)string("not-a-real-key"))
	testing.expect(t, remote_claude_home_bootstrap(root, {root}))
	run_dir := strings.concatenate({root, "/.local/share/heimdall/bridge/instances/inst_rpc"})
	_ = os.make_directory_all(run_dir, {.Read_User, .Write_User, .Execute_User})

	rpc_store(oauth, 1)
	// A profile/launch env that carries the OTHER credential variable, and the same in
	// what ham-pty-host inherits: neither may reach the agent.
	os.set_env("ANTHROPIC_API_KEY", "planted-inherited-api-key")
	env := rpc_launch_env(t, "inst_rpc_oauth", run_dir, extra = []string{"ANTHROPIC_API_KEY=planted-profile-api-key"})
	os.unset_env("ANTHROPIC_API_KEY")
	testing.expect_value(t, env["CLAUDE_CODE_OAUTH_TOKEN"], oauth.plaintext)
	testing.expect_value(t, env["ANTHROPIC_API_KEY"], "") // absent, or the removal entry
	testing.expect(t, strings.contains(env[AGENT_ENV_REMOVE_MARKER], "ANTHROPIC_API_KEY"), "ham-pty-host's inherited ANTHROPIC_API_KEY is removed")
	testing.expect_value(t, rpc_hub.asked, 1)
	// Not on disk anywhere under the container's home, and not in the state blob.
	testing.expect(t, !rpc_tree_contains(root, oauth.plaintext), "the token is on no file")
	blob, _, packed := remote_state_pack(root, context.temp_allocator)
	testing.expect(t, packed && len(blob) > 0, "the state packs")
	testing.expect(t, !strings.contains(string(blob), oauth.plaintext), "the token is not in the blob")
	testing.expect(t, !strings.contains(string(blob), "CLAUDE_CODE_OAUTH_TOKEN"), "nor its variable")
	// Another provider gets nothing, and neither does a local bridge.
	codex := rpc_launch_env(t, "inst_rpc_codex", run_dir, "codex")
	_, codex_has := codex["CLAUDE_CODE_OAUTH_TOKEN"]
	testing.expect(t, !codex_has, "not for another provider")
	sync.atomic_store(&bridge_remote_active, false)
	local := rpc_launch_env(t, "inst_rpc_local", run_dir)
	_, local_has := local["CLAUDE_CODE_OAUTH_TOKEN"]
	testing.expect(t, !local_has, "a local bridge launch is unchanged")
	testing.expect_value(t, rpc_hub.asked, 1) // neither asked the hub
	sync.atomic_store(&bridge_remote_active, true)
	// An envelope sealed for another owner does not open: nothing is set.
	rpc_hub.envelope = f.cases[1].token // the api_key token presented as an oauth_token: wrong AAD
	rpc_hub.version = 2
	wrong := rpc_launch_env(t, "inst_rpc_wrong", run_dir)
	_, wrong_has := wrong["CLAUDE_CODE_OAUTH_TOKEN"]
	testing.expect(t, !wrong_has, "a credential that does not open is not used")
}

@(test)
test_remote_sealed_credential_api_key_variant :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex); defer sync.mutex_unlock(&bridge_test_config_mutex)
	context.allocator = context.temp_allocator
	saved, f := rpc_install(t)
	defer rpc_restore(saved)
	api := f.cases[1]
	testing.expect_value(t, api.env, "ANTHROPIC_API_KEY")
	rpc_store(api, 1)
	os.set_env("CLAUDE_CODE_OAUTH_TOKEN", "planted-inherited-oauth")
	env := rpc_launch_env(t, "inst_rpc_api", "/tmp/unused-run", extra = []string{"CLAUDE_CODE_OAUTH_TOKEN=planted-profile-oauth"})
	os.unset_env("CLAUDE_CODE_OAUTH_TOKEN")
	testing.expect_value(t, env["ANTHROPIC_API_KEY"], api.plaintext)
	testing.expect_value(t, env["CLAUDE_CODE_OAUTH_TOKEN"], "") // absent, or the removal entry
	testing.expect(t, strings.contains(env[AGENT_ENV_REMOVE_MARKER], "CLAUDE_CODE_OAUTH_TOKEN"), "ham-pty-host's inherited CLAUDE_CODE_OAUTH_TOKEN is removed")
}

// The ACP launch path sets the same variable (agent env only).
@(test)
test_remote_sealed_credential_reaches_acp_launch :: proc(t: ^testing.T) {
	st := p1c_test_setup(t); defer p1c_test_teardown(st) // holds bridge_test_config_mutex
	context.allocator = context.temp_allocator
	saved, f := rpc_install(t)
	defer rpc_restore(saved)
	rpc_store(f.cases[0], 1)
	binary := profile_join(st.dir, "profile-claude")
	p1c_put(t, binary, "#!/bin/sh\nexit 0\n")
	bridge_os_make_owner_executable(binary)
	pp := Provider_Profile{provider = "claude", profile_id = "claude", enabled = true,
		config = {binary_path = "profile-claude", config_dir = profile_join(st.dir, "claude-config")},
		environment = {{name = "PATH", value = st.dir}}}
	pp.environment = {{name = "PATH", value = st.dir}, {name = "ANTHROPIC_API_KEY", value = "planted-profile-api-key"}}
	r := ACP_Runtime{run_dir = st.dir, instance = "inst_rpc_acp", epoch = "epoch_rpc"}
	os.set_env("ANTHROPIC_API_KEY", "planted-inherited-api-key")
	req, built := acp_runtime_build_spawn(&r, "unix:/tmp/unused", "test-token", &pp)
	os.unset_env("ANTHROPIC_API_KEY")
	if !testing.expect(t, built) do return
	got, other, marker := "", "", ""
	for kv in req.env {
		if kv[0] == "CLAUDE_CODE_OAUTH_TOKEN" do got = kv[1]
		if kv[0] == "ANTHROPIC_API_KEY" do other = kv[1]
		if kv[0] == AGENT_ENV_REMOVE_MARKER do marker = kv[1]
	}
	testing.expect_value(t, got, f.cases[0].plaintext)
	testing.expect_value(t, other, "")
	testing.expect(t, strings.contains(marker, "ANTHROPIC_API_KEY"), "ham-pty-host's inherited ANTHROPIC_API_KEY is removed (ACP)")
}

@(test)
test_remote_relogin_is_used_by_next_launch_without_restart :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex); defer sync.mutex_unlock(&bridge_test_config_mutex)
	context.allocator = context.temp_allocator
	saved, f := rpc_install(t)
	defer rpc_restore(saved)
	oauth, api := f.cases[0], f.cases[1]
	// No credential yet: the launch proceeds without one, and asks with no If-None-Match.
	none := rpc_launch_env(t, "inst_rpc_r0", "/tmp/unused-run")
	_, none_has := none["CLAUDE_CODE_OAUTH_TOKEN"]
	testing.expect(t, !none_has)
	testing.expect_value(t, rpc_hub.last_inm, "")
	// Login 1.
	rpc_store(oauth, 1)
	e1 := rpc_launch_env(t, "inst_rpc_r1", "/tmp/unused-run")
	testing.expect_value(t, e1["CLAUDE_CODE_OAUTH_TOKEN"], oauth.plaintext)
	// The next launch revalidates with If-None-Match and the hub answers 304: same value.
	e2 := rpc_launch_env(t, "inst_rpc_r2", "/tmp/unused-run")
	testing.expect_value(t, rpc_hub.last_inm, `"1"`)
	testing.expect_value(t, e2["CLAUDE_CODE_OAUTH_TOKEN"], oauth.plaintext)
	// A re-login (here to the API key) on the hub: the very next launch uses it, no restart.
	rpc_store(api, 2)
	e3 := rpc_launch_env(t, "inst_rpc_r3", "/tmp/unused-run")
	testing.expect_value(t, rpc_hub.last_inm, `"1"`)
	testing.expect_value(t, e3["ANTHROPIC_API_KEY"], api.plaintext)
	_, stale := e3["CLAUDE_CODE_OAUTH_TOKEN"]
	testing.expect(t, !stale, "the old login is gone")
	// The hub is unreachable: the last good credential is kept.
	rpc_hub.down = true
	e4 := rpc_launch_env(t, "inst_rpc_r4", "/tmp/unused-run")
	testing.expect_value(t, e4["ANTHROPIC_API_KEY"], api.plaintext)
	rpc_hub.down = false
	// Removed on the hub (404): the next launch has none.
	rpc_hub.stored = false
	e5 := rpc_launch_env(t, "inst_rpc_r5", "/tmp/unused-run")
	_, still := e5["ANTHROPIC_API_KEY"]
	testing.expect(t, !still, "a removed credential is forgotten")
	testing.expect_value(t, rpc_hub.asked, 6) // one ask per launch
}

// Runs fn with this process's stdout and stderr sent to a file; returns what was written.
@(private = "file")
rpc_capture_output :: proc(fn: proc(t: ^testing.T, f: Rpc_Fixture), t: ^testing.T, f: Rpc_Fixture) -> string {
	path := fmt.tprintf("/tmp/ham-rpc-log-%d-%d", os.get_pid(), time.time_to_unix_nano(time.now()))
	defer os.remove(path)
	fd := posix.open(strings.clone_to_cstring(path, context.temp_allocator), {.WRONLY, .CREAT, .TRUNC}, {.IRUSR, .IWUSR})
	if fd < 0 do return "<capture failed>"
	saved_out, saved_err := posix.dup(posix.STDOUT_FILENO), posix.dup(posix.STDERR_FILENO)
	posix.dup2(fd, posix.STDOUT_FILENO)
	posix.dup2(fd, posix.STDERR_FILENO)
	fn(t, f)
	posix.dup2(saved_out, posix.STDOUT_FILENO)
	posix.dup2(saved_err, posix.STDERR_FILENO)
	posix.close(saved_out); posix.close(saved_err); posix.close(fd)
	data, _ := os.read_entire_file(path, context.temp_allocator)
	return string(data)
}

@(test)
test_remote_credential_never_in_logs_nor_in_state_blob :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex); defer sync.mutex_unlock(&bridge_test_config_mutex)
	context.allocator = context.temp_allocator
	saved, f := rpc_install(t)
	defer rpc_restore(saved)
	root := rpc_tmp_root("logs")
	defer os.remove_all(root)
	saved_root := bridge_remote_root
	defer bridge_remote_root = saved_root
	bridge_remote_root = root
	out := rpc_capture_output(proc(t: ^testing.T, f: Rpc_Fixture) {
		// Every path that logs: the home bootstrap, a good launch, a malformed answer, a
		// credential that does not open, a locked vault, a removal.
		bridge_remote_provider_home_bootstrap()
		rpc_store(f.cases[0], 1)
		_ = rpc_launch_env(t, "inst_rpc_l1", "/tmp/unused-run")
		rpc_hub.kind = "password"; rpc_hub.version = 2
		_ = rpc_launch_env(t, "inst_rpc_l2", "/tmp/unused-run")
		rpc_store(f.cases[0], 3); rpc_hub.kind = "api_key" // the oauth token presented as an api key
		_ = rpc_launch_env(t, "inst_rpc_l3", "/tmp/unused-run")
		rpc_store(f.cases[1], 4)
		bridge_remote_credential_keyring = proc() -> (vault.Vault_Keyring, bool) {return {}, false}
		_ = rpc_launch_env(t, "inst_rpc_l4", "/tmp/unused-run")
		bridge_remote_credential_keyring = rpc_keyring
		_ = rpc_launch_env(t, "inst_rpc_l5", "/tmp/unused-run")
		rpc_hub.stored = false
		_ = rpc_launch_env(t, "inst_rpc_l6", "/tmp/unused-run")
	}, t, f)
	testing.expect(t, strings.contains(out, "bridge remote mode:"), "the paths did log (capture works)")
	for c in f.cases {
		testing.expectf(t, !strings.contains(out, c.plaintext), "the %s plaintext is never logged", c.kind)
		testing.expectf(t, !strings.contains(out, c.token), "the %s envelope is never logged", c.kind)
	}
	testing.expect(t, !strings.contains(out, "TEST-ONLY"), "no part of a credential is logged")
	// Nor in the state blob of the container's home after all that.
	blob, _, _ := remote_state_pack(root, context.temp_allocator)
	for c in f.cases do testing.expect(t, !strings.contains(string(blob), c.plaintext))
	claude_json, _ := os.read_entire_file(strings.concatenate({root, "/.claude.json"}), context.temp_allocator)
	testing.expect(t, len(claude_json) > 0 && !strings.contains(string(claude_json), "TEST-ONLY"), "the Claude home holds no credential")
}
