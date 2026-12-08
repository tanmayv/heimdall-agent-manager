package main

import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:sync"
import contracts "odin_test:contracts"

profile_effective_id :: proc(provider, id: string) -> string {
	return id if id != "" else provider
}

profile_env_value :: proc(env: []string, name: string) -> string {
	for entry in env {
		eq := strings.index_byte(entry, '=')
		if eq >= 0 && profile_env_name_equal(entry[:eq], name) do return entry[eq + 1:]
	}
	return ""
}

profile_child_env :: proc(p: ^Provider_Profile) -> (env: []string, ok: bool) {
	base, err := os.environ(context.temp_allocator)
	if err != nil do return nil, false
	return profile_apply_env_plan(base, profile_env_plan(p)), true
}

// Resolve binaries against the child's PATH, without changing process-global env.
profile_resolve_binary :: proc(binary: string, env: []string) -> string {
	if strings.contains_any(binary, "/\\") {
		if bridge_provider_path_executable(binary) do return strings.clone(binary)
		return ""
	}
	separator := ":"
	when ODIN_OS == .Windows {separator = ";"}
	for dir in strings.split(profile_env_value(env, "PATH"), separator, context.temp_allocator) {
		if dir == "" do continue
		for name in bridge_os_executable_names(binary) {
			path, _ := filepath.join({dir, name}, context.temp_allocator)
			if bridge_provider_path_executable(path) {
				absolute, err := os.get_absolute_path(path, context.temp_allocator)
				if err == nil do return strings.clone(absolute)
			}
		}
	}
	return ""
}

profile_runtime_configured :: proc(p: ^Provider_Profile) -> bool {
	c := &p.config
	return(
		p.profile_id != p.provider ||
		len(p.environment) > 0 ||
		c.binary_path != "" ||
		c.config_dir != "" ||
		c.home_path != "" ||
		c.shadow_home_path != "" ||
		c.launch_args != "" ||
		len(c.custom_models) > 0 ||
		c.auth_method != "" ||
		c.api_key != "" ||
		c.gcp_project != "" ||
		c.gcp_location != "" \
	)
}

profile_join :: proc(a, b: string) -> string {
	path, _ := filepath.join({a, b}, context.temp_allocator)
	return path
}

PROFILE_CODEX_SHARED_DIRS := [?]string {
	"sessions",
	"archived_sessions",
	"sqlite",
	"shell_snapshots",
	"worktrees",
	"skills",
	"plugins",
	"cache",
	"logs",
	"mcp-oauth-locks",
	"thread-writer-locks",
}
PROFILE_CODEX_PRIVATE := [?]string{"auth.json", "auth.lock", "models_cache.json"}
PROFILE_CODEX_LOCAL := [?]string{"log", "memories", "tmp", ".DS_Store"}

profile_codex_shared_link :: proc(shared, shadow, name: string) -> bool {
	context.allocator = context.temp_allocator
	target, link := profile_join(shared, name), profile_join(shadow, name)
	info, err := os.lstat(link, context.temp_allocator)
	if err == nil {
		if info.type == .Symlink {
			existing, rerr := os.read_link(link, context.temp_allocator)
			if rerr != nil do return false
			if !filepath.is_abs(existing) do existing = profile_join(shadow, existing)
			existing = profile_normalize_path(existing)
			if profile_env_name_equal(existing, target) do return true
			if os.remove(link) != nil do return false
		} else {
			// t3code only replaces these local locks guarding shared state.
			if name != "mcp-oauth-locks" && name != "thread-writer-locks" && name != ".sqlite-maintenance.lock" do return false
			if name == "thread-writer-locks" {
				entries, rerr := os.read_directory_by_path(link, -1, context.temp_allocator)
				if rerr != nil do return false
				for entry in entries {
					if strings.has_suffix(entry.name, ".lock") && entry.name != ".coordination.lock" do return true
				}
			}
			if info.type == .Directory {
				if os.remove_all(link) != nil do return false
			} else if os.remove(link) != nil {return false}
		}
	} else if err != .Not_Exist {return false}
	return os.symlink(target, link) == nil
}

// profile_private_home is the private config home a profile's launch uses
// (descriptor private_home): its config directory when that is not the
// bridge's own one (the CLI env var, else the home default). "" for the
// default profile, a provider without private homes, or a profile pointed at
// the bridge's directory, whose launch env and files stay untouched.
profile_private_home :: proc(d: contracts.Provider_Descriptor, p: ^Provider_Profile) -> string {
	context.allocator = context.temp_allocator
	ph := d.private_home
	if !ph.generated && len(ph.shared) == 0 && len(ph.env) == 0 && len(ph.sign_in_env) == 0 do return ""
	dir := profile_config_dir(d, p)
	if dir == "" do return ""
	shared := bridge_provider_config_dir(d, nil, nil)
	if shared != "" && profile_env_name_equal(bridge_fs_canonicalize_existing(dir), bridge_fs_canonicalize_existing(profile_normalize_path(shared))) do return ""
	return dir
}

// profile_prepare_private_home creates a profile's private home (0700 when
// new) and links the descriptor's shared entries (global skills, rules, MCP
// config) from the bridge's own config directory into it, as t3code's
// linkAntigravityUserConfig does. Credentials are never linked. A link that
// cannot be made leaves the launch running without that shared entry.
profile_prepare_private_home :: proc(p: ^Provider_Profile) -> Profile_Error {
	context.allocator = context.temp_allocator
	d := bridge_provider_traits(p.provider)
	home := profile_private_home(d, p)
	if home == "" do return .None
	return profile_private_home_populate(home, bridge_provider_config_dir(d, nil, nil), d.private_home.shared)
}

// profile_private_home_populate creates home (0700 when new) and links each
// shared entry from the shared config directory into it.
profile_private_home_populate :: proc(home, shared: string, entries: []string) -> Profile_Error {
	context.allocator = context.temp_allocator
	if !os.is_dir(home) {
		if err := bridge_make_directory_all(filepath.dir(home)); err != nil && !os.is_dir(filepath.dir(home)) do return .Path_Invalid
		if os.make_directory(home, {.Read_User, .Write_User, .Execute_User}) != nil && !os.is_dir(home) do return .Path_Invalid
	}
	if shared == "" do return .None
	for rel in entries do profile_private_home_link(profile_join(shared, rel), profile_join(home, rel), home)
	return .None
}

// profile_private_home_link points link at target. A missing target removes a
// stale link (the CLI creates these folders itself, and fails on a dangling
// link). An empty placeholder the CLI made on a launch without the link is
// replaced; a non-empty file or folder the profile owns is kept.
profile_private_home_link :: proc(target, link, home: string) -> bool {
	context.allocator = context.temp_allocator
	// Only ever inside home: a folder on the way that is a symlink (e.g. a
	// user's config -> ~/.gemini/config) must not redirect the change.
	inside :: proc(path, home: string) -> bool {
		real_home := bridge_fs_canonicalize_existing(home)
		real := bridge_fs_canonicalize_existing(path)
		return profile_env_name_equal(real, real_home) || strings.has_prefix(real, strings.concatenate({real_home, "/"})) ||
			(ODIN_OS == .Windows && strings.has_prefix(real, strings.concatenate({real_home, "\\"})))
	}
	if !inside(filepath.dir(link), home) do return false
	info, err := os.lstat(link, context.temp_allocator)
	exists := err == nil
	if err != nil && err != .Not_Exist do return false
	if !os.exists(target) {
		if exists && info.type == .Symlink do return os.remove(link) == nil
		return true
	}
	if exists {
		switch info.type {
		case .Symlink:
			existing, rerr := os.read_link(link, context.temp_allocator)
			if rerr != nil do return false
			if !filepath.is_abs(existing) do existing = profile_join(filepath.dir(link), existing)
			if profile_normalize_path(existing) == profile_normalize_path(target) do return true
			if os.remove(link) != nil do return false
		case .Directory:
			entries, rerr := os.read_directory_by_path(link, -1, context.temp_allocator)
			if rerr != nil || len(entries) > 0 do return false
			if os.remove(link) != nil do return false
		case .Regular:
			if info.size > 0 || os.remove(link) != nil do return false
		case .Undetermined, .Named_Pipe, .Socket, .Block_Device, .Character_Device:
			return false
		}
	}
	if err := bridge_make_directory_all(filepath.dir(link)); err != nil && !os.is_dir(filepath.dir(link)) do return false
	if !inside(filepath.dir(link), home) do return false
	// Windows: a file symlink needs elevation or Developer Mode; a failed link
	// leaves that entry unshared (t3code copies config files there instead).
	return os.symlink(target, link) == nil
}

// profile_sign_in_env is the environment a manual sign-in for this profile
// needs ("NAME=value" pairs, space-separated; values with spaces quoted), so it
// lands in the profile's private home rather than the bridge's own sign-in.
// "" when the profile has no private home.
profile_sign_in_env :: proc(p: ^Provider_Profile, allocator := context.temp_allocator) -> string {
	d := bridge_provider_traits(p.provider)
	if profile_private_home(d, p) == "" do return ""
	plan := profile_env_plan(p)
	b := strings.builder_make(allocator)
	write :: proc(b: ^strings.Builder, kv: [2]string) {
		if strings.builder_len(b^) > 0 do strings.write_byte(b, ' ')
		strings.write_string(b, kv[0]); strings.write_byte(b, '=')
		if strings.contains_any(kv[1], " \t'\"$`\\") {
			strings.write_byte(b, '\'')
			for r in kv[1] {
				if r == '\'' do strings.write_string(b, `'"'"'`)
				else do strings.write_rune(b, r)
			}
			strings.write_byte(b, '\'')
		} else do strings.write_string(b, kv[1])
	}
	names := make([dynamic]string, context.temp_allocator)
	append(&names, d.config_dir_env)
	for pair in d.config_dir_derived_env do append(&names, pair[0])
	for pair in d.private_home.env do append(&names, pair[0])
	for name in names {
		for kv in plan.set do if profile_env_name_equal(kv[0], name) do write(&b, kv)
	}
	for kv in plan.fallback do write(&b, kv)
	return strings.to_string(b)
}

// The shadow-home overlay (descriptor trait profile_shadow_home; Codex) follows
// t3code CodexHomeLayout: private auth never links; shared runtime dirs/files
// link into home_path, shadow-local files stay local.
profile_prepare_runtime :: proc(p: ^Provider_Profile) -> Profile_Error {
	context.allocator = context.temp_allocator
	if e := profile_prepare_private_home(p); e != .None do return e
	if !bridge_provider_traits(p.provider).profile_shadow_home || p.config.shadow_home_path == "" do return .None
	shared := p.config.home_path
	// No profile home: the default Codex home ($CODEX_HOME, else ~/.codex).
	if shared == "" do shared = bridge_codex_default_home()
	shadow := p.config.shadow_home_path
	// Canonicalize existing parents as well, so aliases cannot share auth.
	shared = bridge_fs_canonicalize_existing(shared)
	shadow = bridge_fs_canonicalize_existing(shadow)
	shared_cmp, shadow_cmp := shared, shadow
	when ODIN_OS == .Windows {
		shared_cmp, _ = strings.replace_all(
			strings.to_lower(shared, context.temp_allocator),
			"\\",
			"/",
			context.temp_allocator,
		)
		shadow_cmp, _ = strings.replace_all(
			strings.to_lower(shadow, context.temp_allocator),
			"\\",
			"/",
			context.temp_allocator,
		)
	}
	if shared_cmp == shadow_cmp ||
	   strings.has_prefix(
		   shadow_cmp,
		   strings.concatenate({shared_cmp, "/"}, context.temp_allocator),
	   ) ||
	   strings.has_prefix(
		   shared_cmp,
		   strings.concatenate({shadow_cmp, "/"}, context.temp_allocator),
	   ) {return .Shadow_Home_Invalid}
	for dir in ([]string{shared, shadow}) {
		if err := bridge_make_directory_all(dir); err != nil && !os.is_dir(dir) do return .Shadow_Home_Invalid
	}
	when ODIN_OS != .Windows {
		if os.chmod(shadow, {.Read_User, .Write_User, .Execute_User}) != nil do return .Shadow_Home_Invalid
	}
	// Refuse a pre-existing auth symlink before changing anything else.
	if auth, err := os.lstat(profile_join(shadow, "auth.json"), context.temp_allocator);
	   err == nil {
		if auth.type == .Symlink do return .Shadow_Home_Invalid
	} else if err != .Not_Exist {return .Shadow_Home_Invalid}
	for dir in PROFILE_CODEX_SHARED_DIRS {
		path := profile_join(shared, dir)
		if err := bridge_make_directory_all(path); err != nil && !os.is_dir(path) do return .Shadow_Home_Invalid
	}
	// Remove legacy shared auth.lock/models_cache links, preserving local files.
	for name in PROFILE_CODEX_PRIVATE {
		if name == "auth.json" do continue
		path := profile_join(shadow, name)
		if info, err := os.lstat(path, context.temp_allocator); err == nil {
			if info.type == .Symlink && os.remove(path) != nil do return .Shadow_Home_Invalid
		} else if err != .Not_Exist {return .Shadow_Home_Invalid}
	}
	entries, err := os.read_directory_by_path(shared, -1, context.temp_allocator)
	if err != nil do return .Shadow_Home_Invalid
	for entry in entries {
		if slice.contains(PROFILE_CODEX_PRIVATE[:], entry.name) || slice.contains(PROFILE_CODEX_LOCAL[:], entry.name) do continue
		if !profile_codex_shared_link(shared, shadow, entry.name) do return .Shadow_Home_Invalid
	}
	return .None
}

profile_has_model :: proc(p: ^Provider_Profile, provider, model: string) -> bool {
	if slice.contains(p.config.custom_models, model) do return true
	observed := bridge_models_get(provider, profile_id = p.profile_id)
	defer bridge_models_destroy(&observed)
	if observed.has_snapshot {
		return bridge_models_list_has(observed.models, model)
	}
	// A new custom profile may use catalog seeds, but must not borrow the
	// default profile's account-specific discovered snapshot.
	bridge_provider_catalog_init()
	sync.rw_mutex_shared_lock(&bridge_provider_catalog_mutex)
	defer sync.rw_mutex_shared_unlock(&bridge_provider_catalog_mutex)
	if bridge_provider_catalog_snapshot == nil do return false
	for entry in bridge_provider_catalog_snapshot.providers {
		if entry.provider != provider || entry.state != "active" do continue
		for m in entry.models do if m.model_id == model && m.state == "active" do return true
	}
	return false
}

// Provider diagnostics can echo credentials. Only known secret values are
// redacted; non-sensitive config and environment retain their normal text.
profile_redact_text :: proc(text: string, p: ^Provider_Profile) -> string {
	if p == nil do return text
	out := text
	for e in p.environment {
		if e.sensitive && e.value != "" {
			out, _ = strings.replace_all(out, e.value, "[redacted]", context.temp_allocator)
		}
	}
	if p.config.api_key != "" do out, _ = strings.replace_all(out, p.config.api_key, "[redacted]", context.temp_allocator)
	return out
}

profile_provider_name :: proc(profile_id: string) -> string {
	profiles, err := profile_list(context.temp_allocator)
	if err != .None do return ""
	for p in profiles do if p.profile_id == profile_id do return p.provider
	if profile_catalog_has(profile_id) do return profile_id
	return ""
}
