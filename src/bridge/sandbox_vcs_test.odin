#+build !windows
package main

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import "core:testing"
import httpc "odin_test:lib/httpc"
import jsonx "odin_test:lib/jsonx"

// M1.4 §5.4.1 with a fake box: "inside the box" git runs on a local /work stand-in
// whose /out and /host-objects paths are mapped to local directories. All tests
// here hold sandbox_event_test_mu, then registry_test_mu (the M1.5 order).

@(private = "file")
fake_hub_status: int
@(private = "file")
fake_hub_body: string

// The last request body the fake hub received (what the bridge relayed).
@(private = "file")
fake_hub_sent: string

@(private = "file")
fake_hub_fetch :: proc(req: httpc.Request) -> (httpc.Response, httpc.Error) {
	#partial switch b in req.body {
	case httpc.Json_Body: fake_hub_sent = strings.clone(string(b.encoded), context.temp_allocator)
	case httpc.Raw_Body:  fake_hub_sent = strings.clone(string(b.bytes), context.temp_allocator)
	}
	return httpc.Response{status = fake_hub_status, body = transmute([]byte)strings.clone(fake_hub_body)}, .None
}

@(private = "file")
Vcs_Fx :: struct { root, host, work, objects, base, host_wt: string }
@(private = "file")
vfx: Vcs_Fx
@(private = "file")
vfx_events: [dynamic]string

@(private = "file")
vsh :: proc(dir, script: string) -> (string, bool) {
	return vcs_run({"/bin/sh", "-c", strings.concatenate({"cd '", dir, "' && ", script}, context.temp_allocator)})
}

@(private = "file")
git_out :: proc(dir, script: string) -> string {
	out, _ := vsh(dir, script)
	return strings.trim_space(out)
}

@(private = "file")
box_map :: proc(s: string) -> string {
	out, _ := strings.replace_all(s, SANDBOX_BOX_OUT + "/", strings.concatenate({bridge_sandbox_out_dir("inst_v"), "/"}, context.temp_allocator), context.temp_allocator)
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
Saved :: struct {
	git:  proc(string, []string) -> (string, bool),
	sh:   proc(string, string) -> (string, bool),
	root: string,
	obs:  proc(string, string, string, string),
	up:   bool,
}

// vfx_setup: a host repo (main), a launch of inst_v with the repo mounted, the
// fake box seams, an event sink. Returns false when the fixture failed.
@(private = "file")
vfx_setup :: proc(t: ^testing.T, name: string) -> (saved: Saved, ok: bool) {
	vfx.root = fmt.tprintf("/tmp/sbx-vcs-%s-%d", name, os.get_pid())
	_ = os.remove_all(vfx.root)
	vfx.host, _ = filepath.join({vfx.root, "host"}, context.temp_allocator)
	vfx.work, _ = filepath.join({vfx.root, "work"}, context.temp_allocator)
	vfx.host_wt, _ = filepath.join({vfx.host, ".heimdall", "worktrees", "task_v"}, context.temp_allocator)
	_ = os.make_directory_all(vfx.work)
	_, ok = vsh(vfx.root, fmt.tprintf("git init -q -b main '%s' && cd '%s' && echo base > base.txt && git add . && git -c user.name=t -c user.email=t@t commit -q -m base", vfx.host, vfx.host))
	if !testing.expect(t, ok, "host repo") do return
	vfx.objects = bridge_sandbox_host_objects_dir(vfx.host)
	vfx.base = git_out(vfx.host, "git rev-parse HEAD")
	saved = {sandbox_box_git, sandbox_box_sh, sandbox_vcs_root_override, sandbox_event_observer, sync.atomic_load(&bridge_hub_runtime_up)}
	sandbox_box_git, sandbox_box_sh = fake_box_git, fake_box_sh
	sandbox_vcs_root_override, _ = filepath.join({vfx.root, "state"}, context.temp_allocator)
	vfx_events = make([dynamic]string, context.temp_allocator)
	sandbox_event_observer = proc(kind, instance_id, decision, detail: string) {
		if instance_id == "inst_v" do append(&vfx_events, strings.clone(fmt.tprintf("%s|%s|%s", kind, decision, detail), context.temp_allocator))
	}
	sync.atomic_store(&bridge_hub_runtime_up, true)
	bridge_sandbox_register_launch({instance_id = "inst_v", chain_id = "c", project_id = "p", token_hash = "h", image_ref = DIGEST_REF, run_dir = "/r", shim_dir = "/s"})
	bridge_sandbox_set_repo("inst_v", vfx.host)
	return saved, vfx.objects != ""
}

@(private = "file")
vfx_teardown :: proc(saved: Saved) {
	bridge_sandbox_vcs_forget("inst_v")
	bridge_sandbox_forget_launch("inst_v")
	sandbox_box_git, sandbox_box_sh, sandbox_vcs_root_override, sandbox_event_observer = saved.git, saved.sh, saved.root, saved.obs
	sync.atomic_store(&bridge_hub_runtime_up, saved.up)
	_ = os.remove_all(vfx.root)
}

@(private = "file")
vfx_pack :: proc(kind := "work", repo := false, task := "task_v", submitted := "") -> string {
	repo_obj := `,"repo":{"name":"x","dest":"/srv/x","clone_url":"git@example.com:x.git"}` if repo else ""
	where_obj := fmt.tprintf(`,"where_you_are":{{"head":"%s"}}`, submitted) if submitted != "" else ""
	return fmt.tprintf(`{{"task_id":"%s","lease":{{"kind":"%s"}}%s,"placement":{{"directory_path":%q,"workdir":%q,"branch":"heimdall/%s","destination_ref":"main"%s}}}}`, task, kind, where_obj, vfx.host, vfx.host_wt, task, repo_obj)
}

// vfx_repo_pack: a pack as the hub sends it for a task with a repo (a git
// chain folder auto-linked as a project repo): directory_path is only the
// hub's folder hint, and there is no workdir, branch or destination_ref. The
// hub repeats the placement in the lease object.
@(private = "file")
vfx_repo_pack :: proc(remote := "", task := "task_v") -> string {
	place := fmt.tprintf(`{{"directory_path":%q,"repo":{{"repo_id":"repo_v","name":"host","vcs":"git","remote_url":%q,"clone_url":%q,"dest":"","branch":"heimdall/%s"}}}}`, vfx.host, remote, vfx.host, task)
	return fmt.tprintf(`{{"task_id":"%s","lease":{{"kind":"work","placement":%s}},"placement":%s}}`, task, place, place)
}

@(private = "file")
vfx_delivery_home :: proc() -> string {
	return strings.concatenate({vfx.root, "/home"}, context.temp_allocator)
}

@(private = "file")
next_with :: proc(pack: string) -> string {
	return rpc("agent.lease.next", `{}`, hub_body = fmt.tprintf(`{{"data":{{"pack":%s}}}}`, pack))
}

// rpc runs a lease verb as the box (channel caller) through the real local RPC.
@(private = "file")
rpc :: proc(method, params: string, hub_status := 200, hub_body := `{"data":{}}`) -> string {
	fake_hub_status, fake_hub_body = hub_status, hub_body
	sandbox_channel_test_set_current(true)
	defer sandbox_channel_test_set_current(false)
	r := bridge_agent_lease_local_rpc("r", method, {"api", "v1", "agent-actions"}, params,
		Bridge_Local_Agent_Token_Record{agent_instance_id = "inst_v", instance_token = "tok"}, fake_hub_fetch)
	out := strings.clone(r, context.temp_allocator)
	delete(r)
	return out
}

// Launch with a pack -> lease next -> submit (hub refuses, then accepts) ->
// the host merge with the REAL placement workdir: no host worktree ever exists,
// the branch moves only after acceptance, and the merge lands the box's work.
@(test)
test_sandbox_vcs_launch_next_submit_merge :: proc(t: ^testing.T) {
	sync.lock(&sandbox_event_test_mu)
	defer sync.unlock(&sandbox_event_test_mu)
	sync.lock(&registry_test_mu)
	defer sync.unlock(&registry_test_mu)
	saved, ok := vfx_setup(t, "flow")
	defer vfx_teardown(saved)
	if !ok do return
	// Mounts for the box.
	spec, _ := bridge_sandbox_pending_launch("inst_v")
	joined := strings.join(bridge_sandbox_podman_run_args(spec, context.temp_allocator), " ", context.temp_allocator)
	testing.expect(t, strings.contains(joined, fmt.tprintf("-v %s:/host-objects:ro,z", vfx.objects)), joined)
	testing.expect(t, strings.contains(joined, ":/out:rw,Z") && strings.contains(joined, "/work:rw,size=1g,mode=0755,U"), joined)

	// Launch/wake: the pack the box sees names /work and carries no host path.
	boxed, bok := bridge_sandbox_box_pack(vfx_pack(repo = true))
	testing.expect(t, bok && strings.contains(boxed, `"workdir":"/work"`) && !strings.contains(boxed, vfx.host) && !strings.contains(boxed, "clone_url"), boxed)
	testing.expect(t, !os.exists(vfx.host_wt), "launch: no host worktree")

	// lease next as the box.
	reply := rpc("agent.lease.next", `{}`, hub_body = fmt.tprintf(`{{"data":{{"pack":%s}}}}`, vfx_pack()))
	testing.expectf(t, !strings.contains(reply, `"ok":false`) && strings.contains(reply, `"workdir":"/work"`) && !strings.contains(reply, vfx.host), "lease next: %s", reply)
	testing.expect(t, !os.exists(vfx.host_wt), "lease next: no host worktree")
	testing.expect_value(t, git_out(vfx.work, "git rev-parse HEAD"), vfx.base)
	testing.expect_value(t, git_out(vfx.work, "git rev-parse refs/heimdall/task-tip"), vfx.base)

	// Work in the box, then a submit the hub REFUSES: the branch does not move.
	_, _ = vsh(vfx.work, "echo feature > f.txt && git add f.txt && git commit -q -m feature && echo wip > wip.txt")
	head := git_out(vfx.work, "git rev-parse HEAD")
	refused := rpc("agent.lease.submit", `{}`, hub_status = 409, hub_body = `{"error":{"code":"lease_lost"}}`)
	testing.expectf(t, strings.contains(refused, `"ok":false`) && strings.contains(refused, "lease_lost"), "the hub's refusal is what refused it: %s", refused)
	_, branch_exists := vsh(vfx.host, "git rev-parse -q --verify refs/heads/heimdall/task_v")
	testing.expect(t, !branch_exists, "a refused submit never moves the host task branch")
	testing.expect(t, git_out(vfx.host, "git rev-parse refs/sandbox/inst_v/heads/heimdall/task_v") == head, "the work is kept under refs/sandbox/ only")

	// Accepted submit, with the box trying to supply its own VCS facts: the
	// relayed params carry the HOST's (head = ingested ref, fixed branch, files
	// diffed in the host repo, box-reported dirty, the destination base).
	accepted := rpc("agent.lease.submit", `{"vcs":{"kind":"git","head":"0000000000000000000000000000000000000000","branch":"evil","dirty":false,"files":[]},"vcs_base":"1111111111111111111111111111111111111111"}`)
	testing.expectf(t, !strings.contains(accepted, `"ok":false`), "accepted: %s", accepted)
	testing.expect_value(t, git_out(vfx.host, "git rev-parse heimdall/task_v"), head)
	sent := fake_hub_sent
	testing.expectf(t, strings.contains(sent, fmt.tprintf(`"head":"%s"`, head)), "relayed head is the ingested ref: %s", sent)
	testing.expect(t, strings.contains(sent, `"branch":"heimdall/task_v"`) && !strings.contains(sent, "evil"), "relayed branch is fixed by the bridge")
	// (Key order is the relay's: assert each field.)
	files_at := strings.index(sent, `"files":[`)
	files_part := sent[files_at:] if files_at >= 0 else ""
	if end := strings.index_byte(files_part, ']'); end >= 0 do files_part = files_part[:end]
	testing.expectf(t, strings.count(files_part, "{") == 1 && strings.contains(files_part, `"path":"f.txt"`) && strings.contains(files_part, `"status":"A"`) &&
		strings.contains(files_part, `"add":1`) && strings.contains(files_part, `"del":0`), "files from the host repo: %s", sent)
	testing.expect(t, strings.contains(sent, `"dirty":true`), "dirty: the box has WIP")
	testing.expect(t, strings.contains(sent, fmt.tprintf(`"vcs_base":"%s"`, vfx.base)) && !strings.contains(sent, "1111111111"), "vcs_base is the destination base")
	testing.expect(t, !strings.contains(sent, "0000000000000000"), "the box's head is not relayed")
	found_cp := false
	for e in vfx_events do if strings.has_prefix(e, `checkpoint|ok|{"ref":"refs/sandbox/inst_v/checkpoints/task_v/inst_v"`) do found_cp = true
	testing.expect(t, found_cp, "checkpoint event at the sink")
	cp := git_out(vfx.host, "git rev-parse refs/sandbox/inst_v/checkpoints/task_v/inst_v")
	_, cp_on_branch := vsh(vfx.host, fmt.tprintf("git merge-base --is-ancestor %s heimdall/task_v", cp))
	testing.expect(t, !cp_on_branch, "checkpoint not on the task branch")
	// Without WIP the relayed dirty is false, and the task's checkpoints are
	// dropped in the box and (once accepted) on the host: nothing stale is
	// exported or restored later (REQ-SBX-RES-4).
	_, _ = vsh(vfx.work, "rm -f wip.txt")
	_ = rpc("agent.lease.submit", `{}`)
	testing.expectf(t, strings.contains(fake_hub_sent, `"dirty":false`), "clean box: %s", fake_hub_sent)
	testing.expect_value(t, git_out(vfx.work, "git for-each-ref refs/checkpoints/"), "")
	testing.expect_value(t, git_out(vfx.host, "git for-each-ref refs/sandbox/inst_v/checkpoints/"), "")

	// The host merge with the placement workdir the vcs reported: the box's work lands.
	r := bridge_taskv2_merge_task_worktree(vfx.host, vfx.host_wt, "heimdall/task_v", "task_v")
	testing.expectf(t, r.ok, "merge: %s", r.detail)
	testing.expect_value(t, git_out(vfx.host, "git show HEAD:f.txt"), "feature")
	testing.expect(t, !strings.contains(git_out(vfx.host, "git log --format=%s -3"), "uncommitted work left"), "no stale worktree commit on top of the box's head")
}

// A repo placement whose clone is the mounted repo (a git chain folder the hub
// auto-linked as a project repo) runs the directory flow: lease next seeds
// /work with no host path and no host worktree, submit moves the host task
// branch, and the repo merge (no worktree) lands the box's work.
@(test)
test_sandbox_vcs_repo_placement_of_the_mounted_repo :: proc(t: ^testing.T) {
	sync.lock(&sandbox_event_test_mu)
	defer sync.unlock(&sandbox_event_test_mu)
	sync.lock(&registry_test_mu)
	defer sync.unlock(&registry_test_mu)
	saved, ok := vfx_setup(t, "repo")
	defer vfx_teardown(saved)
	if !ok do return
	saved_home := sandbox_delivery_home
	defer sandbox_delivery_home = saved_home
	sandbox_delivery_home = vfx_delivery_home

	// Launch/wake pack: both placements (pack and pack.lease) name /work only.
	boxed, bok := bridge_sandbox_box_pack(vfx_repo_pack())
	testing.expectf(t, bok && !strings.contains(boxed, vfx.host) && strings.count(boxed, `"workdir":"/work"`) == 2, "launch pack: %s", boxed)

	reply := next_with(vfx_repo_pack())
	testing.expectf(t, !strings.contains(reply, `"ok":false`), "repo next: %s", reply)
	testing.expectf(t, strings.contains(reply, `"workdir":"/work"`) && strings.contains(reply, `"directory_path":"/work"`), "box paths: %s", reply)
	testing.expectf(t, !strings.contains(reply, vfx.host) && !strings.contains(reply, `"repo":`) && !strings.contains(reply, "clone_url"), "no host path: %s", reply)
	testing.expect(t, !os.exists(strings.concatenate({vfx_delivery_home(), "/worktrees"}, context.temp_allocator)), "no host worktree")
	testing.expect_value(t, git_out(vfx.work, "git rev-parse HEAD"), vfx.base)
	testing.expect_value(t, git_out(vfx.work, "git symbolic-ref HEAD"), "refs/heads/heimdall/task_v")
	testing.expect_value(t, git_out(vfx.work, "git rev-parse refs/heimdall/base"), vfx.base)

	_, _ = vsh(vfx.work, "echo feature > f.txt && git add f.txt && git commit -q -m feature")
	head := git_out(vfx.work, "git rev-parse HEAD")
	accepted := rpc("agent.lease.submit", `{}`)
	testing.expectf(t, !strings.contains(accepted, `"ok":false`), "submit: %s", accepted)
	testing.expect_value(t, git_out(vfx.host, "git rev-parse heimdall/task_v"), head)
	testing.expectf(t, strings.contains(fake_hub_sent, fmt.tprintf(`"head":"%s"`, head)), "relayed head: %s", fake_hub_sent)

	// The hub's repo merge for this task (as delivery_handle_merge runs it).
	spec := Delivery_Repo_Spec{repo_id = "repo_v", clone_url = vfx.host, branch = "heimdall/task_v"}
	r := delivery_merge(WD_Git{run = wd_git_process}, vfx_delivery_home(), spec, "task_v", vfx.host, delivery_checked_out_at(WD_Git{run = wd_git_process}, vfx.host, spec.branch), head)
	testing.expectf(t, r.ok, "repo merge: %s", r.detail)
	testing.expect_value(t, git_out(vfx.host, "git show main:f.txt"), "feature")
}

// A review box is seeded at the submitted head and never exports or moves the
// branch, whatever it does; a repo placement for another repo is refused; heartbeat
// checkpoints are rate-bounded.
@(test)
test_sandbox_vcs_review_box_repo_placement_and_checkpoint_bound :: proc(t: ^testing.T) {
	sync.lock(&sandbox_event_test_mu)
	defer sync.unlock(&sandbox_event_test_mu)
	sync.lock(&registry_test_mu)
	defer sync.unlock(&registry_test_mu)
	saved, ok := vfx_setup(t, "review")
	defer vfx_teardown(saved)
	if !ok do return
	submitted := git_out(vfx.host, "git -c user.name=t -c user.email=t@t commit -q --allow-empty -m submitted && git branch heimdall/task_v && git reset -q --hard HEAD~1 && git rev-parse heimdall/task_v")

	// Repo placement for ANOTHER repo (resolves to a clone that is not the
	// mounted one): refused, nothing about the host leaks.
	saved_home := sandbox_delivery_home
	defer sandbox_delivery_home = saved_home
	sandbox_delivery_home = vfx_delivery_home
	rr := rpc("agent.lease.next", `{}`, hub_body = fmt.tprintf(`{{"data":{{"pack":%s}}}}`, vfx_repo_pack(remote = "git@example.com:other.git")))
	testing.expectf(t, strings.contains(rr, "not the one mounted into the sandbox") && !strings.contains(rr, vfx.host), "repo placement: %s", rr)

	// Review lease: seeded at the submitted head.
	reply := next_with(vfx_pack(kind = "review", submitted = submitted))
	testing.expectf(t, !strings.contains(reply, `"ok":false`), "review next: %s", reply)
	testing.expect_value(t, git_out(vfx.work, "git rev-parse HEAD"), submitted)
	_, _ = vsh(vfx.work, "echo rogue > r.txt && git add r.txt && git commit -q -m rogue")
	_ = rpc("agent.lease.heartbeat", `{}`)
	s := rpc("agent.lease.submit", `{}`)
	_ = s
	testing.expect_value(t, git_out(vfx.host, "git rev-parse heimdall/task_v"), submitted)
	_, exported := vsh(vfx.host, "git rev-parse -q --verify refs/sandbox/inst_v/heads/heimdall/task_v")
	testing.expect(t, !exported, "a review box never exports")

	// Work lease again (a different task would checkpoint+clean; same task here):
	// heartbeat checkpoints happen at most once per interval.
	_ = rpc("agent.lease.next", `{}`, hub_body = fmt.tprintf(`{{"data":{{"pack":%s}}}}`, vfx_pack()))
	_, _ = vsh(vfx.work, "echo a > wip1.txt")
	_ = rpc("agent.lease.heartbeat", `{}`)
	first := git_out(vfx.host, "git rev-parse -q --verify refs/sandbox/inst_v/checkpoints/task_v/inst_v")
	testing.expect(t, len(first) == 40, "first heartbeat checkpoints")
	_, _ = vsh(vfx.work, "echo b > wip2.txt")
	_ = rpc("agent.lease.heartbeat", `{}`)
	testing.expect_value(t, git_out(vfx.host, "git rev-parse -q --verify refs/sandbox/inst_v/checkpoints/task_v/inst_v"), first)
}

// Round 2: an existing box branch is re-pointed for a review (the second review
// lands on the new submitted head), a switch away and back ends on the task's
// branch, an unseeded box cannot submit, and an accepted handoff moves the host
// branch (the next attempt starts from it).
@(test)
test_sandbox_vcs_reseed_switch_unseeded_and_handoff :: proc(t: ^testing.T) {
	sync.lock(&sandbox_event_test_mu)
	defer sync.unlock(&sandbox_event_test_mu)
	sync.lock(&registry_test_mu)
	defer sync.unlock(&registry_test_mu)
	saved, ok := vfx_setup(t, "reseed")
	defer vfx_teardown(saved)
	if !ok do return
	// Unseeded box with a mounted repo: submit and handoff are refused.
	r0 := rpc("agent.lease.submit", `{}`)
	testing.expectf(t, strings.contains(r0, "run `ham-ctl lease next` first"), "unseeded submit: %s", r0)
	r1 := rpc("agent.lease.handoff", `{}`)
	testing.expectf(t, strings.contains(r1, "run `ham-ctl lease next` first"), "unseeded handoff: %s", r1)

	// Two review rounds in one live box: the second lands on the new head.
	h1 := git_out(vfx.host, "git -c user.name=t -c user.email=t@t commit -q --allow-empty -m r1 && git rev-parse HEAD")
	_ = next_with(vfx_pack(kind = "review", submitted = h1))
	testing.expect_value(t, git_out(vfx.work, "git rev-parse HEAD"), h1)
	h2 := git_out(vfx.host, "git -c user.name=t -c user.email=t@t commit -q --allow-empty -m r2 && git rev-parse HEAD")
	_ = next_with(vfx_pack(kind = "review", submitted = h2))
	testing.expect_value(t, git_out(vfx.work, "git rev-parse HEAD"), h2)
	bad := next_with(vfx_pack(kind = "review", submitted = "2222222222222222222222222222222222222222"))
	testing.expectf(t, strings.contains(bad, "not in the host repo"), "unknown submitted head refused: %s", bad)

	// Work on task A, switch to B, back to A: HEAD is on heimdall/task_a with its commit.
	_ = next_with(vfx_pack(task = "task_a"))
	_, _ = vsh(vfx.work, "echo a > a.txt && git add a.txt && git commit -q -m a")
	a_head := git_out(vfx.work, "git rev-parse HEAD")
	_ = next_with(vfx_pack(task = "task_b"))
	testing.expect_value(t, git_out(vfx.work, "git symbolic-ref --short HEAD"), "heimdall/task_b")
	_ = next_with(vfx_pack(task = "task_a"))
	testing.expect_value(t, git_out(vfx.work, "git symbolic-ref --short HEAD"), "heimdall/task_a")
	testing.expect_value(t, git_out(vfx.work, "git rev-parse HEAD"), a_head)

	// An accepted handoff moves the host branch, so the next attempt starts there.
	_, _ = vsh(vfx.work, "echo more > m.txt && git add m.txt && git commit -q -m more")
	handed := git_out(vfx.work, "git rev-parse HEAD")
	hr := rpc("agent.lease.handoff", `{}`)
	testing.expectf(t, !strings.contains(hr, `"ok":false`), "handoff: %s", hr)
	testing.expect_value(t, git_out(vfx.host, "git rev-parse heimdall/task_a"), handed)
}

// ---- REQ-SBX-RES-4: a relaunched box gets its checkpoint back, and TASK.md says so ----

// vfx_resumed_pack: a work pack with the hub's pack.resumed (or none).
@(private = "file")
vfx_resumed_pack :: proc(resumed: string, task := "task_v") -> string {
	p := vfx_pack(task = task)
	if resumed == "" do return p
	return strings.concatenate({p[:len(p) - 1], `,"resumed":`, resumed, "}"}, context.temp_allocator)
}

// vfx_relaunch: the box is gone (its /work is a tmpfs) and so is the bridge's
// record of it (a bridge restart, or a new launch of the instance).
@(private = "file")
vfx_relaunch :: proc() {
	_ = os.remove_all(vfx.work)
	_ = os.make_directory_all(vfx.work)
	bridge_sandbox_vcs_forget("inst_v")
}

// The TASK.md a lease next reply materialises (the pack as the box sees it).
@(private = "file")
reply_task_md :: proc(reply: string) -> string {
	pack, ok := jsonx.extract_raw_object(reply, "pack", false, context.temp_allocator)
	if !ok do return ""
	md := bridge_taskv2_render_task_md(pack, allocator = context.temp_allocator)
	return md
}

@(private = "file")
RES_OOM :: `{"cause":"oom","restart":1,"restarts_max":3,"interrupted_at":"2026-12-20T02:00:00Z","restarted_at":"2026-12-20T02:00:30Z"}`

@(test)
test_sandbox_vcs_relaunch_restores_the_checkpoint :: proc(t: ^testing.T) {
	sync.lock(&sandbox_event_test_mu)
	defer sync.unlock(&sandbox_event_test_mu)
	sync.lock(&registry_test_mu)
	defer sync.unlock(&registry_test_mu)
	saved, ok := vfx_setup(t, "resume")
	defer vfx_teardown(saved)
	if !ok do return

	// First run: a commit, then uncommitted work (an edit, a deletion, a new
	// file), checkpointed on a heartbeat. Then the box is killed.
	_ = next_with(vfx_pack())
	_, _ = vsh(vfx.work, "echo one > c1.txt && echo gone > gone.txt && git add . && git commit -q -m c1")
	c1 := git_out(vfx.work, "git rev-parse HEAD")
	_, _ = vsh(vfx.work, "echo edited >> base.txt && git rm -q gone.txt && echo new > new.txt")
	_ = rpc("agent.lease.heartbeat", `{}`)
	cp := git_out(vfx.host, "git rev-parse -q --verify refs/sandbox/inst_v/checkpoints/task_v/inst_v")
	if !testing.expectf(t, len(cp) == 40, "checkpoint ingested per task: %q", cp) do return
	vfx_relaunch()

	// Launch-time TASK.md (before lease next): the cause, and what lease next does.
	boxed, _ := bridge_sandbox_box_pack(vfx_resumed_pack(RES_OOM))
	early := bridge_taskv2_render_task_md(boxed, allocator = context.temp_allocator)
	testing.expectf(t, strings.contains(early, "## Resumed") && strings.contains(early, "killed for running out of memory") &&
		strings.contains(early, "Run `ham-ctl lease next` first"), "launch TASK.md: %s", early)

	// lease next in the fresh box: the branch is back at c1, the WIP is back
	// uncommitted (edit, deletion, untracked file), the index is HEAD's.
	reply := next_with(vfx_resumed_pack(RES_OOM))
	testing.expectf(t, !strings.contains(reply, `"ok":false`), "relaunch next: %s", reply)
	testing.expect_value(t, git_out(vfx.work, "git symbolic-ref HEAD"), "refs/heads/heimdall/task_v")
	testing.expect_value(t, git_out(vfx.work, "git rev-parse HEAD"), c1)
	testing.expect_value(t, git_out(vfx.work, "git status --porcelain"), "M base.txt\n D gone.txt\n?? new.txt")
	testing.expect_value(t, git_out(vfx.work, "git diff --cached --name-only"), "")
	testing.expect_value(t, git_out(vfx.work, "git rev-parse refs/heimdall/task-tip"), vfx.base)
	md := reply_task_md(reply)
	for want in ([]string{
		"## Resumed", "the box was killed for running out of memory", "(at 2026-12-20T02:00:00Z)", "(restart 1 of 3)",
		"**Checkpoint restored**: `refs/sandbox/inst_v/checkpoints/task_v/inst_v`", fmt.tprintf("at `%s`", cp[:12]),
		"`base.txt`", "`c1.txt`", "`new.txt`", "may be lost; check `git log`",
	}) {
		testing.expectf(t, strings.contains(md, want), "TASK.md lacks %q:\n%s", want, md)
	}
	testing.expectf(t, !strings.contains(md, vfx.host), "no host path in TASK.md:\n%s", md)

	// A repeated lease next in the same box keeps the work and the section.
	_, _ = vsh(vfx.work, "echo more >> new.txt")
	again := reply_task_md(next_with(vfx_resumed_pack(RES_OOM)))
	testing.expect(t, strings.contains(again, "**Checkpoint restored**"), "repeated next keeps the section")
	testing.expect_value(t, git_out(vfx.work, "cat new.txt"), "new\nmore")
	// Once the hub no longer reports the restart, the section is gone.
	later := reply_task_md(next_with(vfx_pack()))
	testing.expectf(t, !strings.contains(later, "## Resumed"), "no restart, no section:\n%s", later)

	// The restored work submits as usual: from the seed, with c1 in it.
	_, _ = vsh(vfx.work, "git add -A && git commit -q -m wip")
	sub := rpc("agent.lease.submit", `{}`)
	testing.expectf(t, !strings.contains(sub, `"ok":false`), "submit after restore: %s", sub)
	_, has_c1 := vsh(vfx.host, fmt.tprintf("git merge-base --is-ancestor %s heimdall/task_v", c1))
	testing.expect(t, has_c1, "the box's pre-kill commit reached the host task branch")

	// Stale: the task branch moved past the checkpoint (a submit after it).
	// Plant an old checkpoint below the new tip: not restored, said so.
	_, _ = vsh(vfx.host, fmt.tprintf("git update-ref refs/sandbox/inst_v/checkpoints/task_v/inst_v %s", cp))
	vfx_relaunch()
	stale := next_with(vfx_resumed_pack(`{"cause":"crash","restart":2,"restarts_max":3}`))
	smd := reply_task_md(stale)
	testing.expectf(t, strings.contains(smd, "**Checkpoint not restored**") && strings.contains(smd, "older than the task branch") &&
		strings.contains(smd, "the box exited with an error") && strings.contains(smd, "restart 2 of 3"), "stale:\n%s", smd)
	testing.expect_value(t, git_out(vfx.work, "git status --porcelain"), "")
	testing.expect_value(t, git_out(vfx.work, "git rev-parse HEAD"), git_out(vfx.host, "git rev-parse heimdall/task_v"))
}

// No checkpoint (another task's checkpoint never counts), every cause's
// sentence, the uncounted capability wait, and no section without a restart.
@(test)
test_sandbox_vcs_relaunch_without_checkpoint_and_each_cause :: proc(t: ^testing.T) {
	sync.lock(&sandbox_event_test_mu)
	defer sync.unlock(&sandbox_event_test_mu)
	sync.lock(&registry_test_mu)
	defer sync.unlock(&registry_test_mu)
	saved, ok := vfx_setup(t, "resume-none")
	defer vfx_teardown(saved)
	if !ok do return
	// task_v has a checkpoint; task_n has none.
	_ = next_with(vfx_pack())
	_, _ = vsh(vfx.work, "echo wip > w.txt")
	_ = rpc("agent.lease.heartbeat", `{}`)
	testing.expect(t, len(git_out(vfx.host, "git rev-parse -q --verify refs/sandbox/inst_v/checkpoints/task_v/inst_v")) == 40, "task_v checkpoint")
	// Switching tasks in a live box drops the box-side ref (kept on the host
	// under task_v), so task_n never exports task_v's checkpoint.
	_ = next_with(vfx_pack(task = "task_n"))
	testing.expect_value(t, git_out(vfx.work, "git for-each-ref refs/checkpoints/"), "")
	_ = rpc("agent.lease.heartbeat", `{}`)
	testing.expect_value(t, git_out(vfx.host, "git for-each-ref refs/sandbox/inst_v/checkpoints/task_n/"), "")

	causes := [][2]string{
		{"crash", "the box exited with an error"},
		{"oom", "the box was killed for running out of memory"},
		{"wall_clock", "the box reached its wall-clock limit"},
		{"sandbox_unavailable", "the sandbox runtime was unavailable"},
		{"unknown", "the box stopped without an exit cause (for example a bridge or Podman VM restart)"},
	}
	for c in causes {
		vfx_relaunch()
		restart := `,"restart":1,"restarts_max":3` if c[0] != "sandbox_unavailable" else ""
		md := reply_task_md(next_with(vfx_resumed_pack(fmt.tprintf(`{{"cause":"%s"%s}}`, c[0], restart), task = "task_n")))
		testing.expectf(t, strings.contains(md, "## Resumed") && strings.contains(md, c[1]), "%s:\n%s", c[0], md)
		testing.expectf(t, strings.contains(md, "**No checkpoint restored**") && strings.contains(md, fmt.tprintf("`%s`", vfx.base[:12])) &&
			strings.contains(md, "may be lost; check `git log`"), "%s: no checkpoint:\n%s", c[0], md)
		testing.expectf(t, strings.contains(md, "(restart 1 of 3)") == (c[0] != "sandbox_unavailable"), "%s: restart number:\n%s", c[0], md)
		testing.expect_value(t, git_out(vfx.work, "git status --porcelain"), "")
	}

	// A fresh box without a restart and without a checkpoint: no section.
	vfx_relaunch()
	plain := reply_task_md(next_with(vfx_pack(task = "task_n")))
	testing.expectf(t, !strings.contains(plain, "## Resumed"), "no section:\n%s", plain)
	// Without a restart but WITH a checkpoint (a relaunch after an answered
	// block): restored, and the section says so without a cause.
	vfx_relaunch()
	relaunched := reply_task_md(next_with(vfx_pack()))
	testing.expectf(t, strings.contains(relaunched, "This box was relaunched") && strings.contains(relaunched, "**Checkpoint restored**") &&
		strings.contains(relaunched, "`w.txt`"), "restored without a restart:\n%s", relaunched)
	testing.expect_value(t, git_out(vfx.work, "git status --porcelain"), "?? w.txt")
	// A review lease never restores.
	vfx_relaunch()
	h := git_out(vfx.host, "git -c user.name=t -c user.email=t@t commit -q --allow-empty -m r && git rev-parse HEAD")
	rv := reply_task_md(next_with(vfx_pack(kind = "review", submitted = h)))
	testing.expect(t, !strings.contains(rv, "## Resumed"), "review: no section")
	testing.expect_value(t, git_out(vfx.work, "git status --porcelain"), "")
}
