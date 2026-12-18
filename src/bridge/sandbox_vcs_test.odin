#+build !windows
package main

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import "core:testing"
import httpc "odin_test:lib/httpc"

// M1.4 §5.4.1 with a fake box: "inside the box" git runs on a local /work stand-in
// whose /out and /host-objects paths are mapped to local directories.

@(private = "file")
fake_hub_body: string

@(private = "file")
fake_hub_fetch :: proc(req: httpc.Request) -> (httpc.Response, httpc.Error) {
	return httpc.Response{status = 200, body = transmute([]byte)strings.clone(fake_hub_body)}, .None
}

@(private = "file")
Vcs_Fx :: struct { root, host, work, objects: string }
@(private = "file")
vfx: Vcs_Fx
@(private = "file")
vfx_events: [dynamic]string

@(private = "file")
vsh :: proc(dir, script: string) -> (string, bool) {
	return vcs_run({"/bin/sh", "-c", strings.concatenate({"cd '", dir, "' && ", script}, context.temp_allocator)})
}

@(private = "file")
box_map :: proc(s: string) -> string {
	out, _ := strings.replace_all(s, SANDBOX_BOX_OUT + "/", strings.concatenate({vfx.root, "/state/sandbox-out/inst_v/"}, context.temp_allocator), context.temp_allocator)
	out, _ = strings.replace_all(out, SANDBOX_BOX_OBJECTS, vfx.objects, context.temp_allocator)
	out, _ = strings.replace_all(out, "/work", vfx.work, context.temp_allocator)
	return out
}

@(private = "file")
fake_box_git :: proc(instance_id: string, args: []string) -> (string, bool) {
	argv := make([dynamic]string, context.temp_allocator)
	append(&argv, "git", "-C", vfx.work)
	for a in args do append(&argv, box_map(a))
	out, ok := vcs_run(argv[:])
	s := strings.clone(out, context.temp_allocator)
	delete(out)
	return s, ok
}

@(private = "file")
fake_box_sh :: proc(instance_id, line: string) -> (string, bool) {
	l := strings.concatenate({"HEIMDALL_AGENT_INSTANCE_ID=", instance_id, "; export HEIMDALL_AGENT_INSTANCE_ID; ", box_map(line)}, context.temp_allocator)
	out, ok := vcs_run({"/bin/sh", "-c", l})
	s := strings.clone(out, context.temp_allocator)
	delete(out)
	return s, ok
}

@(private = "file")
git_out :: proc(dir, script: string) -> string {
	out, _ := vsh(dir, script)
	return strings.trim_space(out)
}

@(test)
test_sandbox_vcs_seed_submit_checkpoint_without_host_worktree :: proc(t: ^testing.T) {
	// Same order as the M1.5 budget test: events, then the launch registry.
	sync.lock(&sandbox_event_test_mu)
	defer sync.unlock(&sandbox_event_test_mu)
	sync.lock(&registry_test_mu)
	defer sync.unlock(&registry_test_mu)
	vfx.root = fmt.tprintf("/tmp/sbx-vcs-%d", os.get_pid())
	_ = os.remove_all(vfx.root)
	defer os.remove_all(vfx.root)
	vfx.host, _ = filepath.join({vfx.root, "host"}, context.temp_allocator)
	vfx.work, _ = filepath.join({vfx.root, "work"}, context.temp_allocator)
	_ = os.make_directory_all(vfx.work)
	_, ok := vsh(vfx.root, fmt.tprintf("git init -q -b main '%s' && cd '%s' && echo base > base.txt && git add . && git -c user.name=t -c user.email=t@t commit -q -m base", vfx.host, vfx.host))
	if !testing.expect(t, ok, "host repo") do return
	vfx.objects = bridge_sandbox_host_objects_dir(vfx.host)
	if !testing.expect(t, vfx.objects != "", "objects dir") do return
	base := git_out(vfx.host, "git rev-parse HEAD")

	saved_git, saved_sh, saved_root, saved_cp := sandbox_box_git, sandbox_box_sh, sandbox_vcs_root_override, sandbox_checkpoint_event
	defer { sandbox_box_git, sandbox_box_sh, sandbox_vcs_root_override, sandbox_checkpoint_event = saved_git, saved_sh, saved_root, saved_cp }
	sandbox_box_git, sandbox_box_sh = fake_box_git, fake_box_sh
	sandbox_vcs_root_override, _ = filepath.join({vfx.root, "state"}, context.temp_allocator)
	vfx_events = make([dynamic]string, context.temp_allocator)
	sandbox_checkpoint_event = proc(instance_id, chain_id, project_id, detail: string) {
		append(&vfx_events, strings.clone(detail, context.temp_allocator))
	}

	bridge_sandbox_register_launch({instance_id = "inst_v", chain_id = "c", project_id = "p", token_hash = "h", image_ref = DIGEST_REF, run_dir = "/r", shim_dir = "/s"})
	defer bridge_sandbox_forget_launch("inst_v")
	defer bridge_sandbox_vcs_forget("inst_v")
	bridge_sandbox_set_repo("inst_v", vfx.host)
	testing.expect_value(t, bridge_sandbox_launch_objects("inst_v"), vfx.objects)
	// The launcher mounts them (objects read-only, /out for this box).
	spec, _ := bridge_sandbox_pending_launch("inst_v")
	joined := strings.join(bridge_sandbox_podman_run_args(spec, context.temp_allocator), " ", context.temp_allocator)
	testing.expect(t, strings.contains(joined, fmt.tprintf("-v %s:/host-objects:ro,z", vfx.objects)), joined)
	testing.expect(t, strings.contains(joined, ":/out:rw,Z"), joined)

	// lease next for the box: no host worktree; box clone seeded; Workdir /work.
	host_wt, _ := filepath.join({vfx.host, ".heimdall", "worktrees", "task_v"}, context.temp_allocator)
	body := fmt.tprintf(`{{"data":{{"pack":{{"task_id":"task_v","placement":{{"directory_path":%q,"workdir":%q,"branch":"heimdall/task_v","destination_ref":"main"}}}}}}}}`, vfx.host, host_wt)
	// Through the real lease RPC as a channel (box) caller, with a fake hub.
	fake_hub_body = body
	saved_up := sync.atomic_load(&bridge_hub_runtime_up)
	defer sync.atomic_store(&bridge_hub_runtime_up, saved_up)
	sync.atomic_store(&bridge_hub_runtime_up, true)
	sandbox_channel_test_set_current(true)
	reply := bridge_agent_lease_local_rpc("r1", "agent.lease.next", {"api", "v1", "agent-actions"}, `{}`,
		Bridge_Local_Agent_Token_Record{agent_instance_id = "inst_v", instance_token = "tok"}, fake_hub_fetch)
	sandbox_channel_test_set_current(false)
	defer delete(reply)
	out := reply
	testing.expectf(t, !strings.contains(reply, `"ok":false`), "lease next relayed: %s", reply)
	testing.expect(t, strings.contains(out, `"workdir":"/work"`), out)
	testing.expect(t, !strings.contains(out, vfx.host), "no host path reaches the box")
	testing.expect(t, !os.exists(host_wt), "no host worktree created for the box")
	testing.expect_value(t, git_out(vfx.work, "git rev-parse HEAD"), base)
	testing.expect_value(t, git_out(vfx.work, "git symbolic-ref --short HEAD"), "heimdall/task_v")
	testing.expect(t, os.exists(filepath.join({vfx.work, "base.txt"}, context.temp_allocator) or_else ""), "checked out from the borrowed objects")

	// The box commits, leaves WIP, and submits.
	_, _ = vsh(vfx.work, "echo feature > f.txt && git add f.txt && git commit -q -m feature && echo wip > wip.txt")
	head := git_out(vfx.work, "git rev-parse HEAD")
	params, refused := bridge_sandbox_enrich_lease_params("agent.lease.submit", `{"summary":"x"}`, "inst_v")
	if !testing.expectf(t, refused == "", "submit: %s", refused) do return
	testing.expect(t, strings.contains(params, fmt.tprintf(`"head":"%s"`, head)), params)
	testing.expect(t, strings.contains(params, `"branch":"heimdall/task_v"`), params)
	testing.expect(t, strings.contains(params, `"path":"f.txt"`), "files computed in the host repo")
	testing.expect(t, strings.contains(params, `"dirty":true`), "dirty is box-reported")
	testing.expect(t, strings.contains(params, fmt.tprintf(`"vcs_base":"%s"`, base)), params)
	testing.expect_value(t, git_out(vfx.host, "git rev-parse heimdall/task_v"), head)
	// The WIP checkpoint came out, but never onto the task branch.
	cp := git_out(vfx.host, "git rev-parse refs/sandbox/inst_v/checkpoints/inst_v")
	testing.expect(t, len(cp) == 40, "checkpoint ingested")
	_, on_branch := vsh(vfx.host, fmt.tprintf("git merge-base --is-ancestor %s heimdall/task_v", cp))
	testing.expect(t, !on_branch, "checkpoint not on the task branch")
	testing.expect(t, len(vfx_events) >= 1 && strings.has_prefix(vfx_events[0], "refs/sandbox/inst_v/checkpoints/inst_v "), "checkpoint event")
	testing.expect_value(t, git_out(vfx.work, "git rev-parse HEAD"), head) // the agent's branch untouched
	testing.expect(t, git_out(vfx.work, "git status --porcelain") != "", "the agent's WIP untouched")

	// A box branch rewritten to an unrelated history is refused, never advanced.
	_, _ = vsh(vfx.work, "git checkout -q --orphan other && git commit -q -m unrelated && git branch -f heimdall/task_v HEAD && git checkout -q heimdall/task_v")
	_, refused2 := bridge_sandbox_enrich_lease_params("agent.lease.submit", `{}`, "inst_v")
	testing.expect(t, refused2 != "", "non-descendant head refused")
	testing.expect_value(t, git_out(vfx.host, "git rev-parse heimdall/task_v"), head)
	// The host worktree path still never appeared.
	testing.expect(t, !os.exists(host_wt), "still no host worktree")
}
