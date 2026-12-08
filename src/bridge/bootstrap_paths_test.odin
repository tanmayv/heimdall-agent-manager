#+build !windows
package main

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"

// Bootstrap file names come from Hub data; these tests prove a hostile name
// cannot place a file outside the agent's run directory.

bootstrap_paths_test_root :: proc(name: string) -> string {
	root := fmt.aprintf("/tmp/ham-bootpaths-%s-%d", name, os.get_pid())
	_ = os.remove_all(root)
	testing_ok := os.make_directory_all(fmt.tprintf("%s/run", root)) == nil
	assert(testing_ok)
	return root
}

bootstrap_paths_test_exists :: proc(path: string) -> bool {
	_, err := os.lstat(path, context.temp_allocator)
	return err == nil
}

@(test)
test_bootstrap_relative_path_safe_cases :: proc(t: ^testing.T) {
	for rel in ([]string{"MEMORY.md", "CLAUDE.md", "bin/ham-ctl", ".claude/skills/heimdall-ctl-communication/SKILL.md"}) {
		testing.expectf(t, bridge_bootstrap_relative_path_safe(rel), "accepts %q", rel)
	}
	for rel in ([]string{"", "../x", "/etc/x", "a/../../x", "a/..", "./x", "a//b", "a/", ".", "..", "x\x00y"}) {
		testing.expectf(t, !bridge_bootstrap_relative_path_safe(rel), "refuses %q", rel)
	}
}

@(test)
test_bootstrap_place_file_refuses_escapes :: proc(t: ^testing.T) {
	root := bootstrap_paths_test_root("escape")
	defer delete(root)
	defer os.remove_all(root)
	run_dir := fmt.tprintf("%s/run", root)
	// /etc/x is mapped under root so the absolute case never touches the real /etc.
	for rel in ([]string{"../x", "a/../../x", "/../x", fmt.tprintf("%s/x", root)}) {
		ok := bridge_bootstrap_place_file(run_dir, Bridge_Bootstrap_File{relative_path = rel, content = "pwned", mode = 0o644})
		testing.expectf(t, !ok, "refuses %q", rel)
	}
	testing.expect(t, !bootstrap_paths_test_exists(fmt.tprintf("%s/x", root)), "nothing written beside the run dir")
	testing.expect(t, !bridge_bootstrap_place_file(run_dir, Bridge_Bootstrap_File{relative_path = "/etc/x", content = "pwned"}), "refuses /etc/x")

	// A normal nested skill and the executable shim still land inside run_dir.
	testing.expect(t, bridge_bootstrap_write_skill_file(run_dir, ".claude/skills/s/SKILL.md", "body"))
	testing.expect(t, bridge_bootstrap_place_file(run_dir, Bridge_Bootstrap_File{relative_path = "bin/ham-ctl", content = "#!/bin/sh\n", mode = 0o755}))
	data, err := os.read_entire_file(fmt.tprintf("%s/.claude/skills/s/SKILL.md", run_dir), context.temp_allocator)
	testing.expect(t, err == nil && string(data) == "body", "skill written")
	info, serr := os.stat(fmt.tprintf("%s/bin/ham-ctl", run_dir), context.temp_allocator)
	testing.expect(t, serr == nil && .Execute_User in info.mode, "shim is executable")
}

@(test)
test_bootstrap_place_file_refuses_symlinked_parent_and_leaf :: proc(t: ^testing.T) {
	root := bootstrap_paths_test_root("symlink")
	defer delete(root)
	defer os.remove_all(root)
	run_dir := fmt.tprintf("%s/run", root)
	outside := fmt.tprintf("%s/outside", root)
	testing.expect(t, os.make_directory_all(outside) == nil)
	testing.expect(t, os.symlink(outside, fmt.tprintf("%s/.claude", run_dir)) == nil)
	testing.expect(t, !bridge_bootstrap_write_skill_file(run_dir, ".claude/skills/s/SKILL.md", "pwned"), "symlinked parent refused")
	testing.expect(t, !bootstrap_paths_test_exists(fmt.tprintf("%s/skills", outside)), "nothing created through the link")

	target := fmt.tprintf("%s/target", outside)
	testing.expect(t, os.write_entire_file(target, transmute([]u8)string("original")) == nil)
	testing.expect(t, os.symlink(target, fmt.tprintf("%s/MEMORY.md", run_dir)) == nil)
	testing.expect(t, !bridge_bootstrap_place_file(run_dir, Bridge_Bootstrap_File{relative_path = "MEMORY.md", content = "pwned"}), "symlinked leaf refused")
	data, _ := os.read_entire_file(target, context.temp_allocator)
	testing.expect_value(t, string(data), "original")
}

@(test)
test_bootstrap_fileset_store_write_refuses_escape :: proc(t: ^testing.T) {
	root := bootstrap_paths_test_root("store")
	defer delete(root)
	defer os.remove_all(root)
	run_dir := fmt.tprintf("%s/run", root)
	instance := fmt.tprintf("inst_bootpaths_%d", os.get_pid())
	files := []Bridge_Bootstrap_File{
		{file_id = "AGENTS.md", relative_path = "AGENTS.md", kind = "AGENTS_MD", content = "ok", mode = 0o644},
		{file_id = "../x", relative_path = "../x", kind = "MEMORY_MD", content = "pwned", mode = 0o644},
	}
	bridge_bootstrap_fileset_store_put(instance, "codex", files)
	defer {
		sync.mutex_lock(&bridge_bootstrap_fileset_mutex)
		bridge_bootstrap_fileset_store_drop_locked(instance)
		sync.mutex_unlock(&bridge_bootstrap_fileset_mutex)
	}
	testing.expect(t, !bridge_bootstrap_fileset_store_write_run_dir(instance, run_dir), "store write refuses escape")
	testing.expect(t, !bootstrap_paths_test_exists(fmt.tprintf("%s/x", root)), "nothing written beside the run dir")
}

// The full launch writer: a Hub manifest naming a hostile MEMORY.md path fails
// at assembly and writes nothing outside run_dir.
@(test)
test_bootstrap_materialize_refuses_hostile_memory_path :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex)
	defer sync.mutex_unlock(&bridge_test_config_mutex)
	prev, had := os.lookup_env("HEIMDALL_HAM_CTL_BIN", context.allocator)
	defer {
		if had {
			_ = os.set_env("HEIMDALL_HAM_CTL_BIN", prev)
		} else {
			os.unset_env("HEIMDALL_HAM_CTL_BIN")
		}
		delete(prev)
	}
	_ = os.set_env("HEIMDALL_HAM_CTL_BIN", "/bin/sh")

	root := bootstrap_paths_test_root("materialize")
	defer delete(root)
	defer os.remove_all(root)
	run_dir := fmt.tprintf("%s/run", root)
	cache_dir := fmt.tprintf("%s/cache", root)
	tpl_body := "Agent: {agent_name}\n"
	mem_body := "# Applicable Memories\n"
	tpl_hash := test_bootstrap_sha256(tpl_body)
	defer delete(tpl_hash)
	mem_hash := test_bootstrap_sha256(mem_body)
	defer delete(mem_hash)
	cache: Bootstrap_Cache
	bootstrap_cache_init(&cache, cache_dir, 1024 * 1024)
	bootstrap_cache_put(&cache, tpl_hash, tpl_body)
	bootstrap_cache_put(&cache, mem_hash, mem_body)
	d := Bridge_Bootstrap_Descriptor{instance_id = "inst_bootpaths", agent_name = "A", role = "worker"}

	for rel in ([]string{"../x", "/etc/x", "a/../../x"}) {
		manifest := fmt.tprintf(`{{"protocol":2,"version":"v1","agent_id":"agt_1","files":[{{"kind":"AGENTS_MD","relative_path":"AGENTS.md","assembly":[]}},{{"kind":"MEMORY_MD","relative_path":"%s","hash":"%s"}}],"template":{{"kind":"AGENTS_TEMPLATE","hash":"%s"}},"variables":[]}}`, rel, mem_hash, tpl_hash)
		res := bridge_bootstrap_materialize_run_dir(manifest, d, run_dir, "unix:/tmp/test.sock", "tok", "codex", &cache)
		testing.expectf(t, !res.ok, "manifest MEMORY path %q refused", rel)
		testing.expect(t, !bootstrap_paths_test_exists(fmt.tprintf("%s/x", root)), "nothing written beside the run dir")
	}
	// Names inside the run dir are refused too: the memory file must not replace a
	// provider config file or the ctl shim the agent runs.
	for rel in ([]string{"bin/ham-ctl", ".claude/settings.json", ".codex/config.toml", "AGENTS.md", "memory.md"}) {
		manifest := fmt.tprintf(`{{"protocol":2,"version":"v1","agent_id":"agt_1","files":[{{"kind":"AGENTS_MD","relative_path":"AGENTS.md","assembly":[]}},{{"kind":"MEMORY_MD","relative_path":"%s","hash":"%s"}}],"template":{{"kind":"AGENTS_TEMPLATE","hash":"%s"}},"variables":[]}}`, rel, mem_hash, tpl_hash)
		res := bridge_bootstrap_materialize_run_dir(manifest, d, run_dir, "unix:/tmp/test.sock", "tok", "codex", &cache)
		testing.expectf(t, !res.ok, "manifest MEMORY path %q inside the run dir refused", rel)
	}
	testing.expect(t, !bootstrap_paths_test_exists(fmt.tprintf("%s/.claude/settings.json", run_dir)), "no provider config written")
	// Control: the same manifest with the normal name still materializes.
	manifest := fmt.tprintf(`{{"protocol":2,"version":"v1","agent_id":"agt_1","files":[{{"kind":"AGENTS_MD","relative_path":"AGENTS.md","assembly":[]}},{{"kind":"MEMORY_MD","relative_path":"MEMORY.md","hash":"%s"}}],"template":{{"kind":"AGENTS_TEMPLATE","hash":"%s"}},"variables":[]}}`, mem_hash, tpl_hash)
	res := bridge_bootstrap_materialize_run_dir(manifest, d, run_dir, "unix:/tmp/test.sock", "tok", "codex", &cache)
	testing.expect(t, res.ok, res.detail)
	testing.expect(t, bootstrap_paths_test_exists(fmt.tprintf("%s/MEMORY.md", run_dir)), "MEMORY.md written")
}

@(test)
test_bootstrap_skill_dir_from_catalog_is_checked :: proc(t: ^testing.T) {
	// The skill name is sanitised; the resulting path must also pass the check.
	path := bridge_bootstrap_skill_relative_path("codex", "../../evil")
	defer delete(path)
	testing.expect(t, path == "" || bridge_bootstrap_relative_path_safe(path), "skill path stays relative")
	testing.expect(t, !strings.contains(path, ".."), "no parent segment")
}

@(test)
test_bridge_runtime_instance_id_safe_cases :: proc(t: ^testing.T) {
	for id in ([]string{"inst_18ef5018fe9b5a9b", "hit-1", "a.b"}) {
		testing.expectf(t, bridge_runtime_instance_id_safe(id), "accepts %q", id)
	}
	for id in ([]string{"", " ", ".", "..", " .. ", "a/b", "../x", "/abs", "a\\b"}) {
		testing.expectf(t, !bridge_runtime_instance_id_safe(id), "refuses %q", id)
	}
	for id in ([]string{".", ".."}) {
		dir := bridge_runtime_default_run_dir(id)
		defer delete(dir)
		testing.expectf(t, strings.has_suffix(dir, "/instances/_invalid_"), "run dir for %q stays one level below instances: %s", id, dir)
	}
}

// Launch commands refuse a hostile id before any run dir is resolved or wiped.
@(test)
test_bridge_launch_refuses_dot_instance_ids :: proc(t: ^testing.T) {
	for id in ([]string{".", "..", "a/../.."}) {
		cmd := fmt.tprintf(`{{"agent_instance_id":"%s"}}`, id)
		ok, detail, _ := bridge_runtime_launch_provider_test("cmd_test", cmd)
		testing.expectf(t, !ok && detail == "invalid provider test request", "provider test refuses %q (%s)", id, detail)
		ok, detail, _ = bridge_runtime_launch_agent("cmd_test", cmd)
		testing.expectf(t, !ok && detail == "invalid agent_instance_id", "launch refuses %q (%s)", id, detail)
	}
}
