package main

import "core:os"
import "core:strings"

// Every bootstrap file name comes, directly or through the provider catalog,
// from data the Hub sends. Before the bridge writes one, the name must stay a
// plain relative path inside the agent's run directory, and nothing between the
// run directory and the file may be a symlink.

// bridge_bootstrap_relative_path_safe is the name check: a relative file path
// with no empty, '.' or '..' parts (bridge_app_relative_path_valid).
bridge_bootstrap_relative_path_safe :: proc(rel: string) -> bool {
	return !strings.has_suffix(rel, "/") && bridge_app_relative_path_valid(rel)
}

// bridge_bootstrap_memory_path_allowed: the Hub names the memory file, but the
// only name it ever sends is MEMORY.md (agent_service.odin). Any other name, even
// a safe one inside the run dir, could overwrite a provider config file or the
// ctl shim the agent runs, so it is refused.
bridge_bootstrap_memory_path_allowed :: proc(rel: string) -> bool {
	return rel == "MEMORY.md"
}

// bridge_bootstrap_run_dir_target returns run_dir/rel when rel passes the name
// check and no part of it below run_dir is a symlink. The caller owns `full`.
bridge_bootstrap_run_dir_target :: proc(run_dir, rel: string) -> (full: string, ok: bool) {
	root := strings.trim_right(run_dir, "/")
	if strings.trim_space(root) == "" || !bridge_bootstrap_relative_path_safe(rel) do return "", false
	full = strings.concatenate({root, "/", rel})
	for i := len(root) + 1; i <= len(full); i += 1 {
		if i < len(full) && full[i] != '/' do continue
		info, err := os.lstat(full[:i], context.temp_allocator)
		if err != nil do break // the rest does not exist yet
		if info.type == .Symlink {
			delete(full)
			return "", false
		}
	}
	return full, true
}

// bridge_bootstrap_place_file writes one file set entry into run_dir, creating
// parent directories, and marks the ctl shim executable. It refuses any entry
// whose path is unsafe (see bridge_bootstrap_run_dir_target).
bridge_bootstrap_place_file :: proc(run_dir: string, f: Bridge_Bootstrap_File) -> bool {
	full, ok := bridge_bootstrap_run_dir_target(run_dir, f.relative_path)
	if !ok do return false
	defer delete(full)
	if slash := strings.last_index_byte(full, '/'); slash > 0 do _ = bridge_make_directory_all(full[:slash])
	if bridge_bootstrap_write_file(full, f) != nil do return false
	if f.mode == 0o755 do bridge_os_make_owner_executable(full)
	return true
}

// bridge_runtime_instance_id_safe refuses ids that would not name exactly one
// directory under <run base>/instances: '.', '..', or any path separator.
bridge_runtime_instance_id_safe :: proc(instance_id: string) -> bool {
	id := strings.trim_space(instance_id)
	if id == "" || id == "." || id == ".." do return false
	return !strings.contains_any(id, "/\\\x00")
}
