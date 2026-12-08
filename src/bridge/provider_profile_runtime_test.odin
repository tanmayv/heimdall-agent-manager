package main

import "core:encoding/json"

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"

P1c_Test_State :: struct {
	dir, data_dir, store_path:                   string,
	test_catalog:                                []string,
	catalog:                                     ^Bridge_Provider_Catalog_Snapshot,
	catalog_loaded, paths_loaded, models_loaded: bool,
	paths:                                       [dynamic]Bridge_Provider_Path,
	models:                                      [dynamic]Bridge_Provider_Models,
	models_last_key:                             string,
	models_last_completed:                       i64,
}

p1c_test_setup :: proc(t: ^testing.T) -> P1c_Test_State {
	sync.mutex_lock(&bridge_test_config_mutex)
	sync.mutex_lock(&g_profile_test_mu)
	dir := fmt.tprintf("/tmp/ham-p1c-%d-%d", os.get_pid(), time.time_to_unix_nano(time.now()))
	testing.expect(t, os.make_directory(dir, {.Read_User, .Write_User, .Execute_User}) == nil)
	st := P1c_Test_State {
		dir          = dir,
		data_dir     = bridge_config.data_dir,
		store_path   = g_profile_test_store_path,
		test_catalog = g_profile_test_catalog,
	}
	bridge_config.data_dir = profile_join(dir, "data")
	g_profile_test_store_path = profile_join(dir, "provider_profiles.json")
	names := make([]string, 5, context.temp_allocator)
	copy(names, []string{"claude", "codex", "pi", "copilot", "antigravity"})
	g_profile_test_catalog = names
	sync.rw_mutex_lock(&bridge_provider_catalog_mutex)
	st.catalog, st.catalog_loaded =
		bridge_provider_catalog_snapshot, bridge_provider_catalog_loaded
	snap := new(Bridge_Provider_Catalog_Snapshot, runtime.default_allocator())
	snap.providers = make([]Bridge_Catalog_Provider, 2, runtime.default_allocator())
	snap.providers[0] = Bridge_Catalog_Provider {
		provider = "claude",
		binary   = "p1c-missing-cli",
		state    = "active",
	}
	snap.providers[1] = Bridge_Catalog_Provider {
		provider = "codex",
		binary   = "p1c-other-missing-cli",
		state    = "active",
	}
	snap.providers[0].models = make([]Bridge_Catalog_Model, 1, runtime.default_allocator())
	snap.providers[0].models[0] = {
		model_id = "seed",
		state    = "active",
	}
	bridge_provider_catalog_snapshot, bridge_provider_catalog_loaded = snap, true
	sync.rw_mutex_unlock(&bridge_provider_catalog_mutex)
	sync.rw_mutex_lock(&bridge_provider_paths_mutex)
	st.paths, st.paths_loaded = bridge_provider_paths, bridge_provider_paths_loaded
	bridge_provider_paths, bridge_provider_paths_loaded =
		make([dynamic]Bridge_Provider_Path, runtime.default_allocator()), true
	sync.rw_mutex_unlock(&bridge_provider_paths_mutex)
	sync.mutex_lock(&bridge_models_mu)
	st.models, st.models_loaded = bridge_models_cache, bridge_models_loaded
	st.models_last_key, st.models_last_completed =
		bridge_models_last_key, bridge_models_last_completed
	bridge_models_cache, bridge_models_loaded =
		make([dynamic]Bridge_Provider_Models, runtime.default_allocator()), true
	bridge_models_last_key, bridge_models_last_completed = "", 0
	sync.mutex_unlock(&bridge_models_mu)
	return st
}

p1c_test_teardown :: proc(st: P1c_Test_State) {
	sync.rw_mutex_lock(&bridge_provider_catalog_mutex)
	delete(bridge_provider_catalog_snapshot.providers[0].models, runtime.default_allocator())
	delete(bridge_provider_catalog_snapshot.providers, runtime.default_allocator())
	free(bridge_provider_catalog_snapshot, runtime.default_allocator())
	bridge_provider_catalog_snapshot, bridge_provider_catalog_loaded =
		st.catalog, st.catalog_loaded
	sync.rw_mutex_unlock(&bridge_provider_catalog_mutex)
	sync.rw_mutex_lock(&bridge_provider_paths_mutex)
	for &p in bridge_provider_paths do bridge_provider_path_destroy(&p, runtime.default_allocator())
	delete(bridge_provider_paths)
	bridge_provider_paths, bridge_provider_paths_loaded = st.paths, st.paths_loaded
	sync.rw_mutex_unlock(&bridge_provider_paths_mutex)
	sync.mutex_lock(&bridge_models_mu)
	for &m in bridge_models_cache do bridge_models_destroy(&m, runtime.default_allocator())
	delete(bridge_models_cache)
	delete(bridge_models_last_key, runtime.default_allocator())
	bridge_models_cache, bridge_models_loaded = st.models, st.models_loaded
	bridge_models_last_key, bridge_models_last_completed =
		st.models_last_key, st.models_last_completed
	sync.mutex_unlock(&bridge_models_mu)
	bridge_config.data_dir = st.data_dir
	g_profile_test_store_path, g_profile_test_catalog = st.store_path, st.test_catalog
	_ = os.remove_all(st.dir)
	sync.mutex_unlock(&g_profile_test_mu)
	sync.mutex_unlock(&bridge_test_config_mutex)
}

p1c_put :: proc(t: ^testing.T, path, body: string, executable := false) {
	parent := filepath.dir(path)
	if err := bridge_make_directory_all(parent); err != nil && !os.is_dir(parent) do testing.expect(t, false)
	testing.expect(t, os.write_entire_file(path, transmute([]byte)body) == nil)
	if executable do testing.expect(t, os.chmod(path, {.Read_User, .Write_User, .Execute_User}) == nil)
}

p1c_profile :: proc(id, binary, cfg, marker: string) -> Provider_Profile {
	env := make([]Provider_Profile_Env, 2, context.temp_allocator)
	env[0] = {
		name  = "PROFILE_MARKER",
		value = marker,
	}
	env[1] = {
		name  = "CLAUDE_CONFIG_DIR",
		value = "/wrong",
	}
	return Provider_Profile {
		profile_id = id,
		provider = "claude",
		enabled = true,
		config = Provider_Profile_Config{binary_path = binary, config_dir = cfg},
		environment = env,
	}
}

@(test)
test_profile_codex_shadow_layout_and_private_auth :: proc(t: ^testing.T) {
	when ODIN_OS == .Windows do return // runtime symlink privilege is platform-dependent
	st := p1c_test_setup(t); defer p1c_test_teardown(st)
	shared, shadow := profile_join(st.dir, "shared"), profile_join(st.dir, "shadow")
	p1c_put(t, profile_join(shared, "auth.json"), "shared-auth")
	p1c_put(t, profile_join(shared, "config.toml"), "shared-config")
	p1c_put(t, profile_join(shared, "models_cache.json"), "shared-models")
	p1c_put(t, profile_join(shared, "auth.lock"), "shared-lock")
	p1c_put(t, profile_join(shared, "log/old"), "private-log")
	p1c_put(t, profile_join(shared, "memories/old"), "private-memory")
	p1c_put(t, profile_join(shared, "tmp/old"), "private-tmp")
	p1c_put(t, profile_join(shared, ".DS_Store"), "metadata")
	p1c_put(t, profile_join(shadow, "auth.json"), "shadow-auth")
	testing.expect(
		t,
		os.symlink(profile_join(shared, "auth.lock"), profile_join(shadow, "auth.lock")) == nil,
	)
	testing.expect(
		t,
		os.symlink(
			profile_join(shared, "models_cache.json"),
			profile_join(shadow, "models_cache.json"),
		) ==
		nil,
	)
	p := Provider_Profile {
		provider = "codex",
		config = Provider_Profile_Config{home_path = shared, shadow_home_path = shadow},
	}
	testing.expect_value(t, profile_prepare_runtime(&p), Profile_Error.None)
	testing.expect_value(t, profile_prepare_runtime(&p), Profile_Error.None)
	for name in ([]string{"config.toml", "sessions", "skills", "plugins", "sqlite", "logs", "thread-writer-locks"}) {
		link, err := os.read_link(profile_join(shadow, name), context.temp_allocator)
		testing.expect(t, err == nil && link == profile_join(shared, name))
	}
	auth, _ := os.read_entire_file(profile_join(shadow, "auth.json"), context.temp_allocator)
	testing.expect_value(t, string(auth), "shadow-auth")
	for name in ([]string{"auth.lock", "models_cache.json", "log", "memories", "tmp", ".DS_Store"}) {
		_, err := os.lstat(profile_join(shadow, name), context.temp_allocator)
		testing.expect(t, err == .Not_Exist)
	}
	testing.expect(t, os.remove(profile_join(shadow, "auth.json")) == nil)
	testing.expect(
		t,
		os.symlink(profile_join(shared, "auth.json"), profile_join(shadow, "auth.json")) == nil,
	)
	testing.expect_value(t, profile_prepare_runtime(&p), Profile_Error.Shadow_Home_Invalid)
	source, _ := os.read_entire_file(profile_join(shared, "auth.json"), context.temp_allocator)
	testing.expect_value(t, string(source), "shared-auth")
}

// A shadow profile without home_path shares the default Codex home, which
// honours CODEX_HOME (the config-dir resolver), not a hardcoded ~/.codex.
// Only a provider with the profile_shadow_home trait prepares an overlay; for
// any other provider the field is inert and nothing is created.
@(test)
test_profile_shadow_home_overlay_follows_descriptor_trait :: proc(t: ^testing.T) {
	when ODIN_OS == .Windows do return
	st := p1c_test_setup(t); defer p1c_test_teardown(st)
	shared, shadow := profile_join(st.dir, "shared"), profile_join(st.dir, "shadow")
	for provider in ([]string{"claude", "copilot", "catalog-only"}) {
		p := Provider_Profile{provider = provider, config = Provider_Profile_Config{home_path = shared, shadow_home_path = shadow}}
		testing.expect_value(t, profile_prepare_runtime(&p), Profile_Error.None)
		testing.expectf(t, !os.exists(shadow), "%s created a shadow home", provider)
	}
	p := Provider_Profile{provider = "codex", config = Provider_Profile_Config{home_path = shared, shadow_home_path = shadow}}
	testing.expect_value(t, profile_prepare_runtime(&p), Profile_Error.None)
	testing.expect(t, os.is_dir(shadow), "codex prepares its shadow home")
}

@(test)
test_profile_codex_shadow_default_shared_home_honours_codex_home :: proc(t: ^testing.T) {
	when ODIN_OS == .Windows do return
	st := p1c_test_setup(t); defer p1c_test_teardown(st)
	shared, shadow := profile_join(st.dir, "codex-env-home"), profile_join(st.dir, "shadow")
	p1c_put(t, profile_join(shared, "config.toml"), "source")
	saved := os.get_env("CODEX_HOME", context.temp_allocator)
	defer { if saved != "" do _ = os.set_env("CODEX_HOME", saved); else do os.unset_env("CODEX_HOME") }
	testing.expect(t, os.set_env("CODEX_HOME", shared) == nil)
	p := Provider_Profile{provider = "codex", config = Provider_Profile_Config{shadow_home_path = shadow}}
	testing.expect_value(t, profile_prepare_runtime(&p), Profile_Error.None)
	link, err := os.read_link(profile_join(shadow, "config.toml"), context.temp_allocator)
	testing.expect(t, err == nil && link == profile_join(shared, "config.toml"), link)
}

@(test)
test_profile_codex_shadow_conflicts_preserve_files_and_active_locks :: proc(t: ^testing.T) {
	when ODIN_OS == .Windows do return
	st := p1c_test_setup(t); defer p1c_test_teardown(st)
	shared, shadow := profile_join(st.dir, "shared"), profile_join(st.dir, "shadow")
	p1c_put(t, profile_join(shared, "config.toml"), "source")
	p1c_put(t, profile_join(shadow, "config.toml"), "do-not-overwrite")
	p := Provider_Profile {
		provider = "codex",
		config = Provider_Profile_Config{home_path = shared, shadow_home_path = shadow},
	}
	testing.expect_value(t, profile_prepare_runtime(&p), Profile_Error.Shadow_Home_Invalid)
	raw, _ := os.read_entire_file(profile_join(shadow, "config.toml"), context.temp_allocator)
	testing.expect_value(t, string(raw), "do-not-overwrite")
	_ = os.remove(profile_join(shadow, "config.toml"))
	// Replace a pre-existing sessions link if it points at a different source.
	_ = os.remove(profile_join(shadow, "sessions"))
	testing.expect(
		t,
		os.symlink(profile_join(st.dir, "wrong"), profile_join(shadow, "sessions")) == nil,
	)
	p1c_put(t, profile_join(shadow, "thread-writer-locks/active.lock"), "held")
	testing.expect_value(t, profile_prepare_runtime(&p), Profile_Error.None)
	testing.expect(t, os.exists(profile_join(shadow, "thread-writer-locks/active.lock")))
	_ = os.remove(profile_join(shadow, "thread-writer-locks/active.lock"))
	testing.expect_value(t, profile_prepare_runtime(&p), Profile_Error.None)
	link, err := os.read_link(profile_join(shadow, "thread-writer-locks"), context.temp_allocator)
	testing.expect(t, err == nil && link == profile_join(shared, "thread-writer-locks"))
	p.config.shadow_home_path = shared
	testing.expect_value(t, profile_prepare_runtime(&p), Profile_Error.Shadow_Home_Invalid)
	p.config.shadow_home_path = profile_join(shared, "nested")
	testing.expect_value(t, profile_prepare_runtime(&p), Profile_Error.Shadow_Home_Invalid)
}

@(test)
test_profile_discovery_models_and_disabled_isolation :: proc(t: ^testing.T) {
	when ODIN_OS == .Windows do return
	st := p1c_test_setup(t); defer p1c_test_teardown(st)
	binary := profile_join(st.dir, "provider")
	p1c_put(
		t,
		binary,
		`#!/bin/sh
printf '%s\n' "$*" >> "$CLAUDE_CONFIG_DIR/calls"
if [ "$1" = --version ]; then printf '%s %s\n' "$PROFILE_MARKER" "$CLAUDE_CONFIG_DIR"; exit 0; fi
IFS= read -r request
printf '{"type":"control_response","response":{"request_id":"models","subtype":"success","response":{"models":[{"value":"model-%s","displayName":"Profile model"}]}}}\n' "$PROFILE_MARKER"
while :; do sleep 1; done
`,
		true,
	)
	a := p1c_profile("claude_a", binary, profile_join(st.dir, "a"), "A")
	b := p1c_profile("claude_b", binary, profile_join(st.dir, "b"), "B")
	custom := make(
		[]string,
		2,
		context.temp_allocator,
	); custom[0], custom[1] = "custom-A", "model-A"
	a.config.custom_models = custom
	testing.expect_value(t, profile_upsert(&a, nil, 1), Profile_Error.None)
	testing.expect_value(t, profile_upsert(&b, nil, 1), Profile_Error.None)
	for p in ([]Provider_Profile{a, b}) {
		results := bridge_provider_discover({"claude"}, p.profile_id)
		if testing.expect_value(t, len(results), 1) {
			testing.expect_value(t, results[0].profile_id, p.profile_id)
			testing.expect_value(t, results[0].state, "present")
			testing.expect_value(t, results[0].resolved_path, binary)
			testing.expect_value(
				t,
				results[0].version_text,
				fmt.tprintf("%s %s", p.environment[0].value, p.config.config_dir),
			)
			report := bridge_provider_discovery_report_json(
				"request",
				results[:],
			); defer delete(report)
			testing.expect(t, strings.contains(report, p.profile_id))
		}
		bridge_provider_paths_destroy_all(&results)
	}
	by_id := bridge_provider_discover(nil, a.profile_id)
	testing.expect(t, len(by_id) == 1 && by_id[0].provider == "claude")
	bridge_provider_paths_destroy_all(&by_id)
	testing.expect_value(t, len(bridge_provider_paths), 2)
	for p in ([]Provider_Profile{a, b}) {
		values := bridge_models_refresh({"claude"}, profile_id = p.profile_id)
		if testing.expect_value(t, len(values), 1) {
			testing.expect_value(t, values[0].profile_id, p.profile_id)
			testing.expect_value(t, values[0].models_state, "success")
			expected := 2 if p.profile_id == a.profile_id else 1
			testing.expect_value(t, len(values[0].models), expected)
			if len(values[0].models) > 0 do testing.expect_value(t, values[0].models[0].model_id, fmt.tprintf("model-%s", p.environment[0].value))
		}
		for &v in values do bridge_models_destroy(&v)
		delete(values)
	}
	snapshot := bridge_models_get(
		"claude",
		profile_id = a.profile_id,
	); defer bridge_models_destroy(&snapshot)
	testing.expect_value(t, len(snapshot.models), 1) // settings custom entries never enter probe snapshots
	default_snapshot := bridge_models_get("claude"); defer bridge_models_destroy(&default_snapshot)
	testing.expect(t, !default_snapshot.has_snapshot)
	testing.expect(
		t,
		profile_has_model(&a, "claude", "model-A") && !profile_has_model(&b, "claude", "model-A"),
	)
	testing.expect(t, profile_has_model(&a, "claude", "custom-A"))
	default_models := bridge_models_clone(
		Bridge_Provider_Models {
			provider = "claude",
			has_snapshot = true,
			models = []Bridge_Discovered_Model {
				{model_id = "default-only", label = "Default only"},
			},
		},
	)
	bridge_models_save(default_models)
	bridge_models_destroy(&default_models)
	fresh := Provider_Profile {
		provider   = "claude",
		profile_id = "claude_fresh",
	}
	testing.expect(
		t,
		!profile_has_model(&fresh, "claude", "default-only") &&
		profile_has_model(&fresh, "claude", "seed"),
	)
	before, _ := os.read_entire_file(
		profile_join(a.config.config_dir, "calls"),
		context.temp_allocator,
	)
	a.enabled = false
	testing.expect_value(t, profile_upsert(&a, nil, 2), Profile_Error.None)
	disabled := bridge_provider_discover({"claude"}, a.profile_id)
	testing.expect(
		t,
		len(disabled) == 1 &&
		disabled[0].state == "disabled" &&
		disabled[0].profile_id == a.profile_id,
	)
	bridge_provider_paths_destroy_all(&disabled)
	disabled_models := bridge_models_refresh({"claude"}, profile_id = a.profile_id)
	testing.expect(t, len(disabled_models) == 1 && disabled_models[0].models_state == "disabled")
	for &v in disabled_models do bridge_models_destroy(&v)
	delete(disabled_models)
	bridge_hub_handle_extension_install_command(
		nil,
		`{"provider":"claude","profile_id":"claude_a"}`,
	)
	after, _ := os.read_entire_file(
		profile_join(a.config.config_dir, "calls"),
		context.temp_allocator,
	)
	testing.expect_value(t, string(after), string(before))
}

@(test)
test_profile_extension_detection_uses_child_config_only :: proc(t: ^testing.T) {
	st := p1c_test_setup(t); defer p1c_test_teardown(st)
	cfg := profile_join(st.dir, "gemini-profile")
	p1c_put(t, profile_join(cfg, "config.json"), `{"plugins":{"heimdall":{"enabled":false}}}`)
	p1c_put(t, profile_join(cfg, "plugins/heimdall/plugin.json"), `{"version":"2.0.0"}`)
	env := []string {
		strings.concatenate({"GEMINI_HOME=", cfg}, context.temp_allocator),
		"HOME=/unrelated-home",
	}
	ext := Bridge_Catalog_Extension {
		plugin_id          = "heimdall",
		detect_argv        = []string{"plugin", "list"},
		detect_collection  = "imports",
		detect_id_key      = "name",
		detect_version_key = "version",
		detect_enabled_key = "enabled",
		min_version        = "1.0.0",
	}
	state, version := bridge_provider_extension_evaluate(
		ext,
		`{"imports":[{"name":"heimdall","importedAt":"today"}]}`,
		true,
		env = env,
	)
	defer delete(version)
	testing.expect_value(t, state, "disabled")
	testing.expect_value(t, version, "2.0.0")
	for path in bridge_extension_plugin_config_paths(env, "heimdall", true) do testing.expect(t, strings.has_prefix(path, cfg))
}

@(test)
test_profile_extension_install_remove_stays_in_selected_dirs :: proc(t: ^testing.T) {
	when ODIN_OS == .Windows do return
	st := p1c_test_setup(t); defer p1c_test_teardown(st)
	binary, bundle := profile_join(st.dir, "provider"), profile_join(st.dir, "bundle")
	p1c_put(t, profile_join(bundle, ".claude-plugin/plugin.json"), `{"version":"1.0.0"}`)
	p1c_put(t, profile_join(bundle, ".claude-plugin/marketplace.json"), `{"name":"heimdall"}`)
	p1c_put(
		t,
		binary,
		`#!/bin/sh
set -eu
printf '%s\n' "$*" >> "$CLAUDE_CONFIG_DIR/calls"
if [ "$1" = --version ]; then echo 1.0.0; exit; fi
if [ "$1 $2" = 'plugin list' ]; then
  if [ -f "$CLAUDE_CONFIG_DIR/installed" ]; then
    printf '%s\n' '[{"id":"heimdall@heimdall","version":"1.0.0","enabled":true}]'
  else echo '[]'; fi
  exit
fi
if [ "$1 $2" = 'plugin marketplace' ]; then
  case "$3" in
    list) if [ -f "$CLAUDE_CONFIG_DIR/marketplace" ]; then
      printf '[{"name":"heimdall","path":"%s"}]\n' "$(cat "$CLAUDE_CONFIG_DIR/marketplace")"
      else echo '[]'; fi;;
    add) printf '%s\n' "$4" > "$CLAUDE_CONFIG_DIR/marketplace";;
    remove) rm -f "$CLAUDE_CONFIG_DIR/marketplace";;
  esac
  exit
fi
case "$2" in
  install|update) if [ "$PROFILE_MARKER" = FAIL ]; then printf "credential=%s\\n" "$PROFILE_TOKEN" >&2; exit 37; fi; printf '%s\n' "$PROFILE_MARKER" > "$CLAUDE_CONFIG_DIR/installed";;
  uninstall) rm -f "$CLAUDE_CONFIG_DIR/installed";;
  *) exit 21;;
esac
`,
		true,
	)
	ext := Bridge_Catalog_Extension {
		plugin_id          = BRIDGE_CLAUDE_PLUGIN_ID,
		detect_argv        = []string{"plugin", "list", "--json"},
		detect_version_key = "version",
		detect_enabled_key = "enabled",
		min_version        = "1.0.0",
	}
	bridge_provider_catalog_snapshot.providers[0].extension = ext
	a := p1c_profile("claude_a", binary, profile_join(st.dir, "a"), "A")
	b := p1c_profile("claude_b", binary, profile_join(st.dir, "b"), "B")
	testing.expect_value(t, profile_upsert(&a, nil, 1), Profile_Error.None)
	testing.expect_value(t, profile_upsert(&b, nil, 1), Profile_Error.None)
	for p in ([]Provider_Profile{a, b}) {
		pp := p
		env, ok := profile_child_env(&pp)
		testing.expect(t, ok)
		result := bridge_extension_ensure(
			"claude",
			bundle,
			binary,
			time.time_add(time.now(), 10 * time.Second),
			Bridge_Extension_Sink{profile = &pp, env = env},
		)
		testing.expectf(
			t,
			result.ok,
			"install %s failed: %s %s",
			pp.profile_id,
			result.code,
			result.message,
		)
		raw, err := os.read_entire_file(
			profile_join(p.config.config_dir, "installed"),
			context.temp_allocator,
		)
		testing.expect(t, err == nil && strings.trim_space(string(raw)) == p.environment[0].value)
	}
	aenv, _ := profile_child_env(&a)
	removed := bridge_extension_remove(
		"claude",
		binary,
		time.time_add(time.now(), 10 * time.Second),
		Bridge_Extension_Sink{profile = &a, env = aenv},
	)
	testing.expectf(t, removed.ok, "remove failed: %s %s", removed.code, removed.message)
	testing.expect(t, !os.exists(profile_join(a.config.config_dir, "installed")))
	testing.expect(t, os.exists(profile_join(b.config.config_dir, "installed")))
	// An installer error is sent through the real handler; secret env values
	// must not reach its cached client response even when the CLI echoes them.
	secret_env := make([]Provider_Profile_Env, 2, context.temp_allocator)
	secret_env[0] = {
		name  = "PROFILE_MARKER",
		value = "FAIL",
	}
	secret_env[1] = {
		name      = "PROFILE_TOKEN",
		value     = "sensitive-profile-token",
		sensitive = true,
	}
	a.environment = secret_env
	testing.expect_value(t, profile_upsert(&a, nil, 3), Profile_Error.None)
	old_resolver := bridge_extension_bundle_resolver
	bridge_extension_bundle_resolver = p1c_test_bundle_resolver
	p1c_test_bundle_path = bundle
	defer {bridge_extension_bundle_resolver = old_resolver; p1c_test_bundle_path = ""}
	bridge_hub_handle_extension_install_command(
		nil,
		`{"command_id":"p1c-secret-error","provider":"claude","profile_id":"claude_a"}`,
	)
	response, found := bridge_runtime_cached_command("p1c-secret-error")
	testing.expect(
		t,
		found &&
		!strings.contains(response, "sensitive-profile-token") &&
		strings.contains(response, "[redacted]"),
	)
	progress := bridge_provider_extension_install_progress_json(
		"cmd",
		"claude",
		"succeeded",
		100,
		"done",
		"claude_b",
	)
	defer delete(progress)
	testing.expect(t, strings.contains(progress, `"profile_id":"claude_b"`))
}

@(test)
test_profile_uninstall_purges_selected_profile_store_only :: proc(t: ^testing.T) {
	st := p1c_test_setup(t); defer p1c_test_teardown(st)
	selected := profile_join(st.dir, "selected/bridge/provider_profiles.json")
	other := profile_join(st.dir, "other/bridge/provider_profiles.json")
	p1c_put(t, selected, "settings")
	p1c_put(t, profile_join(st.dir, "selected/bridge/profile-secrets/key.bin"), "secret")
	p1c_put(t, other, "other-settings")
	testing.expect(t, profile_purge_path(selected))
	testing.expect(
		t,
		!os.exists(selected) &&
		!os.exists(profile_join(st.dir, "selected/bridge/profile-secrets")),
	)
	testing.expect(t, os.exists(other))
}

p1c_test_bundle_path: string
p1c_test_bundle_resolver :: proc(provider: string, allocator := context.allocator) -> string {
	return strings.clone(p1c_test_bundle_path, allocator)
}

@(test)
test_profile_model_report_custom_view_keeps_observed_provenance :: proc(t:^testing.T) {
 observed:=Bridge_Provider_Models{provider=strings.clone("codex"),profile_id=strings.clone("codex_one"),has_snapshot=true}
 observed.models=make([]Bridge_Discovered_Model,1)
 observed.models[0]={model_id=strings.clone("observed"),label=strings.clone("Observed")}
 view:=bridge_models_with_custom(observed,[]string{"custom","observed"})
 defer bridge_models_destroy(&view)
 testing.expect_value(t,len(view.models),2)
 testing.expect_value(t,len(view.custom_models),2)
 decoded:[]Bridge_Discovered_Model
 testing.expect(t,json.unmarshal_string(view.observed_models_json,&decoded,allocator=context.temp_allocator)==nil)
 testing.expect_value(t,len(decoded),1)
 if len(decoded)==1 do testing.expect_value(t,decoded[0].model_id,"observed")
}

// REQ-AGYQ-6 part 2: a non-default Antigravity profile signs in under its own
// GEMINI_HOME, so failing over to it reaches another account.
agyq_profile :: proc(id: string, auth := "", home := "", created: i64 = 1700000000123) -> Provider_Profile {
	return Provider_Profile{profile_id = id, provider = "antigravity", enabled = true, created_at = created, config = Provider_Profile_Config{auth_method = auth, home_path = home}}
}

// agyq_home_base points generated homes at a private temp dir (never HOME).
agyq_home_base :: proc(t: ^testing.T, tag: string) -> string {
	sync.mutex_lock(&g_profile_test_mu)
	dir := fmt.tprintf("/tmp/ham-agyq-%s-%d-%d", tag, os.get_pid(), time.time_to_unix_nano(time.now()))
	testing.expect(t, os.make_directory(dir, {.Read_User, .Write_User, .Execute_User}) == nil)
	g_profile_test_home_base = dir
	return dir
}

agyq_home_base_done :: proc(dir: string) {
	g_profile_test_home_base = ""
	_ = os.remove_all(dir)
	sync.mutex_unlock(&g_profile_test_mu)
}

@(test)
test_antigravity_profiles_launch_with_distinct_gemini_homes :: proc(t: ^testing.T) {
	base_dir := agyq_home_base(t, "env"); defer agyq_home_base_done(base_dir)
	base := []string{"HOME=/bridge/home", "PATH=/bin"}
	a, b := agyq_profile("agy-a"), agyq_profile("agy-b", "oauth-personal")
	env_a := profile_apply_env_plan(base, profile_env_plan(&a))
	env_b := profile_apply_env_plan(base, profile_env_plan(&b))
	home_a, home_b := profile_env_value(env_a, "GEMINI_HOME"), profile_env_value(env_b, "GEMINI_HOME")
	testing.expect_value(t, home_a, profile_join(base_dir, ".heimdall-antigravity-agy-a-1700000000123"))
	testing.expect_value(t, home_b, profile_join(base_dir, ".heimdall-antigravity-agy-b-1700000000123"))
	testing.expect(t, home_a != home_b)
	// A Google sign-in goes to the profile's token file, not the shared keyring entry.
	for env in ([][]string{env_a, env_b}) {
		testing.expect_value(t, profile_env_value(env, "AGY_ACP_FORCE_FILE_STORAGE"), "1")
		testing.expect_value(t, profile_env_value(env, "SSH_CONNECTION"), "127.0.0.1 0 127.0.0.1 0")
		testing.expect_value(t, profile_env_value(env, "HOME"), "/bridge/home")
	}
	// A real SSH session is kept, never duplicated.
	ssh := profile_apply_env_plan([]string{"SSH_CONNECTION=10.0.0.1 22 10.0.0.2 5000", "HOME=/h"}, profile_env_plan(&a))
	count := 0
	for e in ssh do if strings.has_prefix(e, "SSH_CONNECTION=") do count += 1
	testing.expect_value(t, count, 1)
	testing.expect_value(t, profile_env_value(ssh, "SSH_CONNECTION"), "10.0.0.1 22 10.0.0.2 5000")
	// An API-key profile is isolated too but needs no SSH hint.
	k := agyq_profile("agy-key", "gemini-api-key")
	env_k := profile_apply_env_plan(base, profile_env_plan(&k))
	testing.expect_value(t, profile_env_value(env_k, "GEMINI_HOME"), profile_join(base_dir, ".heimdall-antigravity-agy-key-1700000000123"))
	testing.expect_value(t, profile_env_value(env_k, "SSH_CONNECTION"), "")
	// An explicit home_path wins over the generated one; so does a GEMINI_HOME row.
	c := agyq_profile("agy-c", home = "/srv/agy-c")
	testing.expect_value(t, profile_env_value(profile_apply_env_plan(base, profile_env_plan(&c)), "GEMINI_HOME"), "/srv/agy-c")
	r := agyq_profile("agy-r")
	r.environment = []Provider_Profile_Env{{name = "GEMINI_HOME", value = "/row"}}
	testing.expect_value(t, profile_env_value(profile_apply_env_plan(base, profile_env_plan(&r)), "GEMINI_HOME"), "/row")
	// The manual sign-in hint carries the same isolation.
	hint := profile_sign_in_env(&b)
	testing.expect(t, strings.contains(hint, strings.concatenate({"GEMINI_HOME=", home_b}, context.temp_allocator)), hint)
	testing.expect(t, strings.contains(hint, "AGY_ACP_FORCE_FILE_STORAGE=1") && strings.contains(hint, "SSH_CONNECTION='127.0.0.1 0 127.0.0.1 0'"), hint)
}

// Review finding 2: a profile deleted and created again under the same id
// must not reuse the earlier profile's sign-in.
@(test)
test_antigravity_recreated_profile_id_gets_a_fresh_home :: proc(t: ^testing.T) {
	base_dir := agyq_home_base(t, "recreate"); defer agyq_home_base_done(base_dir)
	d := bridge_provider_traits("antigravity")
	old, recreated := agyq_profile("agy-work", created = 1700000000001), agyq_profile("agy-work", created = 1700000999999)
	old_home := profile_config_dir(d, &old)
	testing.expect_value(t, profile_prepare_private_home(&old), Profile_Error.None)
	p1c_put(t, profile_join(old_home, "antigravity-cli/antigravity-oauth-token"), "account-a")
	new_home := profile_config_dir(d, &recreated)
	testing.expect(t, new_home != "" && new_home != old_home)
	testing.expect_value(t, profile_prepare_private_home(&recreated), Profile_Error.None)
	testing.expect(t, !os.exists(profile_join(new_home, "antigravity-cli/antigravity-oauth-token")))
	// The same saved profile keeps its home across launches.
	again := old
	testing.expect_value(t, profile_config_dir(d, &again), old_home)
}

// Review finding 1: no bridge test may create a generated home under the real
// HOME. Without the test base, a saved non-default profile generates none.
@(test)
test_antigravity_generated_home_never_touches_real_home_in_tests :: proc(t: ^testing.T) {
	sync.mutex_lock(&g_profile_test_mu); defer sync.mutex_unlock(&g_profile_test_mu)
	testing.expect_value(t, g_profile_test_home_base, "")
	p := agyq_profile("ag_work")
	testing.expect_value(t, profile_config_dir(bridge_provider_traits("antigravity"), &p), "")
	testing.expect_value(t, profile_private_home(bridge_provider_traits("antigravity"), &p), "")
	testing.expect_value(t, profile_prepare_runtime(&p), Profile_Error.None)
	testing.expect(t, !os.exists(profile_normalize_path("~/.heimdall-antigravity-ag_work-1700000000123")))
}

@(test)
test_antigravity_default_profile_env_is_unchanged :: proc(t: ^testing.T) {
	base_dir := agyq_home_base(t, "default"); defer agyq_home_base_done(base_dir)
	base := []string{"HOME=/bridge/home", "PATH=/bin", "GOOGLE_CLOUD_PROJECT=x"}
	for auth in ([]string{"", "oauth-personal"}) {
		d := agyq_profile("antigravity", auth)
		plan := profile_env_plan(&d)
		testing.expect(t, len(plan.set) == 0 && len(plan.unset) == 0 && len(plan.fallback) == 0)
		env := profile_apply_env_plan(base, plan)
		testing.expect_value(t, strings.join(env, "\n", context.temp_allocator), strings.join(base, "\n", context.temp_allocator))
		testing.expect_value(t, profile_sign_in_env(&d), "")
	}
	// Other providers never get a generated home.
	cl := Provider_Profile{profile_id = "work", provider = "claude", created_at = 1}
	testing.expect_value(t, profile_env_value(profile_apply_env_plan(base, profile_env_plan(&cl)), "CLAUDE_CONFIG_DIR"), "")
}

@(test)
test_antigravity_extension_detection_follows_profile_home :: proc(t: ^testing.T) {
	dir := fmt.tprintf("/tmp/ham-agyq-ext-%d-%d", os.get_pid(), time.time_to_unix_nano(time.now()))
	defer os.remove_all(dir)
	base := []string{strings.concatenate({"HOME=", dir}, context.temp_allocator), "PATH=/bin"}
	// The default profile still finds the hooks under the bridge's ~/.gemini.
	d := agyq_profile("antigravity")
	for path in bridge_extension_plugin_config_paths(profile_apply_env_plan(base, profile_env_plan(&d)), "heimdall", true) {
		testing.expect(t, strings.has_prefix(path, profile_join(dir, ".gemini")), path)
	}
	p := agyq_profile("agy-a", home = profile_join(dir, "agy-a"))
	for path in bridge_extension_plugin_config_paths(profile_apply_env_plan(base, profile_env_plan(&p)), "heimdall", true) {
		testing.expect(t, strings.has_prefix(path, profile_join(dir, "agy-a")), path)
	}
}

@(test)
test_antigravity_private_home_links_shared_config_not_credentials :: proc(t: ^testing.T) {
	dir := fmt.tprintf("/tmp/ham-agyq-home-%d-%d", os.get_pid(), time.time_to_unix_nano(time.now()))
	defer os.remove_all(dir)
	shared, home := profile_join(dir, "gemini"), profile_join(dir, "profiles/agy-a")
	p1c_put(t, profile_join(shared, "config/skills/s/SKILL.md"), "skill")
	p1c_put(t, profile_join(shared, "AGENTS.md"), "rules")
	p1c_put(t, profile_join(shared, "GEMINI.md"), "shared rules")
	p1c_put(t, profile_join(shared, "config/mcp_config.json"), `{"mcpServers":{}}`)
	p1c_put(t, profile_join(shared, "antigravity-cli/antigravity-oauth-token"), "secret")
	// The CLI's empty placeholder is replaced; a file the profile owns is kept.
	p1c_put(t, profile_join(home, "config/mcp_config.json"), "")
	p1c_put(t, profile_join(home, "GEMINI.md"), "profile rules")
	entries := bridge_provider_traits("antigravity").private_home.shared
	for _ in 0 ..< 2 { // idempotent
		testing.expect_value(t, profile_private_home_populate(home, shared, entries), Profile_Error.None)
		for rel in ([]string{"config/skills", "AGENTS.md", "config/mcp_config.json"}) {
			target, err := os.read_link(profile_join(home, rel), context.temp_allocator)
			testing.expectf(t, err == nil && target == profile_join(shared, rel), "%s -> %s", rel, target)
		}
		owned, _ := os.read_entire_file(profile_join(home, "GEMINI.md"), context.temp_allocator)
		testing.expect_value(t, string(owned), "profile rules")
		testing.expect(t, !os.exists(profile_join(home, "antigravity-cli/antigravity-oauth-token")))
		testing.expect(t, !os.exists(profile_join(home, "antigravity-cli/skills")))
	}
	// A new private home is created owner-only.
	fresh := profile_join(dir, "profiles/agy-new")
	testing.expect_value(t, profile_private_home_populate(fresh, shared, entries), Profile_Error.None)
	info, serr := os.stat(fresh, context.temp_allocator)
	testing.expect(t, serr == nil && info.mode & {.Read_Group, .Write_Group, .Execute_Group, .Read_Other, .Write_Other, .Execute_Other} == {})
	// A shared entry that disappears leaves no dangling link behind.
	testing.expect(t, os.remove(profile_join(shared, "AGENTS.md")) == nil)
	testing.expect_value(t, profile_private_home_populate(home, shared, entries), Profile_Error.None)
	_, lerr := os.lstat(profile_join(home, "AGENTS.md"), context.temp_allocator)
	testing.expect(t, lerr == .Not_Exist)
	// Review: a folder inside a user-set home that links elsewhere (here into
	// the shared dir) is never followed; the shared dir stays untouched.
	linked := profile_join(dir, "profiles/agy-linked")
	testing.expect(t, os.make_directory(linked, {.Read_User, .Write_User, .Execute_User}) == nil)
	outside := profile_join(dir, "outside-config")
	testing.expect(t, os.make_directory(outside, {.Read_User, .Write_User, .Execute_User}) == nil)
	testing.expect(t, os.make_directory(profile_join(outside, "skills"), {.Read_User, .Write_User, .Execute_User}) == nil)
	testing.expect(t, os.symlink(outside, profile_join(linked, "config")) == nil)
	testing.expect_value(t, profile_private_home_populate(linked, shared, entries), Profile_Error.None)
	sinfo, sierr := os.lstat(profile_join(outside, "skills"), context.temp_allocator)
	testing.expect(t, sierr == nil && sinfo.type == .Directory, "the empty folder behind the link is kept")
	testing.expect(t, !os.exists(profile_join(outside, "mcp_config.json")))
	// A profile pointed at the bridge's own directory is not a private home.
	q := agyq_profile("agy-q", home = profile_normalize_path(bridge_provider_config_dir(bridge_provider_traits("antigravity"), nil, nil)))
	testing.expect_value(t, profile_private_home(bridge_provider_traits("antigravity"), &q), "")
	testing.expect_value(t, profile_env_value(profile_apply_env_plan(nil, profile_env_plan(&q)), "AGY_ACP_FORCE_FILE_STORAGE"), "")
}
