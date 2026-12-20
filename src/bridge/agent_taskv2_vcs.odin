package main

// Task System v2 (M2): bridge-side VCS enrichment for the lease verbs (docs: m2
// wire contract §"Bridge .Local enrichment").
//
//   agent.lease.next      -> params.vcs_base = <git HEAD of the agent's repo>
//   agent.lease.submit    -> params.vcs = {head, dirty, files:[{path,status,add,del}]}
//   agent.lease.handoff   -> same as submit
//
// All git calls go through the bridge's own `vcs_run` (argv, no shell, bounded
// by VCS_LOCAL_TIMEOUT) and FAIL SOFT: a directory that is not a git repository
// simply produces no enrichment and the params relay unchanged.
//
// Repository resolution (bridge_taskv2_repo_for_agent): the agent's working
// directory is not something the bridge observes directly, so it is derived in
// order of fidelity:
//   1. params.cwd — ham-ctl sends its own cwd, which IS the agent's cwd (ham-ctl
//      runs as the agent's child). Used only when it is a git repository.
//   2. the launch record's project_path (the chain/project directory the agent
//      was told about in AGENTS.md).
//   3. the launch record's run_dir (the managed run directory; normally not a
//      repo, included so a repo-initialised run dir still works).

import "core:fmt"
import contracts "odin_test:contracts"
import "core:mem"
import "core:encoding/json"
import domain "odin_test:hub/domain"
import "core:os"
import "core:strings"
import taskseal "odin_test:lib/taskseal"
import vault "odin_test:lib/vault"
import "core:sync"
import jsonx "odin_test:lib/jsonx"
import httpc "odin_test:lib/httpc"
import ws "odin_test:lib/ws"

// bridge_taskv2_git_head returns HEAD's sha for `dir`, or ("", false) when the
// directory is not a usable git repository (no repo, unborn branch, git missing).
// The returned sha is an owned clone.
bridge_taskv2_git_head :: proc(dir: string) -> (string, bool) {
	if strings.trim_space(dir) == "" do return "", false
	out, ok := vcs_run([]string{"git", "-C", dir, "rev-parse", "--verify", "HEAD"})
	defer if len(out) > 0 do delete(out)
	if !ok do return "", false
	sha := strings.trim_space(out)
	if sha == "" do return "", false
	return strings.clone(sha), true
}

// bridge_taskv2_git_dirty reports whether the working tree has any change
// (`git status --porcelain` non-empty). ok=false when the directory is not a repo.
bridge_taskv2_git_dirty :: proc(dir: string) -> (dirty: bool, ok: bool) {
	if strings.trim_space(dir) == "" do return false, false
	out, run_ok := vcs_run([]string{"git", "-C", dir, "status", "--porcelain"})
	defer if len(out) > 0 do delete(out)
	if !run_ok do return false, false
	return strings.trim_space(out) != "", true
}

// bridge_taskv2_git_files_json renders the vcs facet's `files` array for `dir`:
// every working-tree change (status words from vcs_git_changed_files, with
// +/- counts) and, when `base` names a commit, every file committed between
// base and HEAD (status "committed"). Returns "[]" when nothing changed or the
// directory is not a repo. The returned string is an owned clone.
bridge_taskv2_git_files_json :: proc(dir, base: string) -> string {
	b := strings.builder_make()
	strings.write_byte(&b, '[')
	first := true

	files, _, _, ok := vcs_git_changed_files(dir, "", VCS_FILES_MAX_LIMIT)
	defer if ok {
		for f in files do if len(f.path) > 0 do delete(f.path)
		if len(files) > 0 do delete(files)
	}
	if ok {
		for f in files {
			if !first do strings.write_byte(&b, ',')
			first = false
			bridge_taskv2_write_file_change(&b, f.path, f.status, f.additions, f.deletions)
		}
	}

	if base_sha := strings.trim_space(base); base_sha != "" && !strings.has_prefix(base_sha, "-") {
		revspec := strings.concatenate({base_sha, "..HEAD"})
		defer delete(revspec)
		out, run_ok := vcs_run([]string{"git", "-C", dir, "diff", "--numstat", revspec, "--"})
		defer if len(out) > 0 do delete(out)
		if run_ok {
			iter := out
			for line in strings.split_lines_iterator(&iter) {
				parts := strings.fields(line, context.temp_allocator)
				if len(parts) < 3 do continue
				if !first do strings.write_byte(&b, ',')
				first = false
				bridge_taskv2_write_file_change(&b, strings.join(parts[2:], " ", context.temp_allocator), "committed", vcs_atoi(parts[0]), vcs_atoi(parts[1]))
			}
		}
	}
	strings.write_byte(&b, ']')
	return strings.to_string(b)
}

bridge_taskv2_write_file_change :: proc(b: ^strings.Builder, path, status: string, add, del: int) {
	strings.write_string(b, "{\"path\":\"")
	bridge_local_write_json_string(b, path)
	strings.write_string(b, "\",\"status\":\"")
	bridge_local_write_json_string(b, status)
	strings.write_string(b, "\",\"add\":")
	bridge_agent_write_int(b, add)
	strings.write_string(b, ",\"del\":")
	bridge_agent_write_int(b, del)
	strings.write_byte(b, '}')
}

// bridge_taskv2_vcs_object_json builds the `vcs` params object for submit /
// handoff from already-computed pieces. Pure; `files_json` is spliced raw.
bridge_taskv2_vcs_object_json :: proc(head: string, dirty: bool, files_json: string, workdir := "", branch := "", clone_path := "", submitted_commits := "", pushed := -1) -> string {
	b := strings.builder_make()
	strings.write_string(&b, "{\"kind\":\"git\",\"head\":\"")
	bridge_local_write_json_string(&b, head)
	strings.write_string(&b, "\",\"dirty\":")
	strings.write_string(&b, "true" if dirty else "false")
	if workdir != "" {
		strings.write_string(&b, ",\"workdir\":\"")
		bridge_local_write_json_string(&b, workdir)
		strings.write_string(&b, "\",\"branch\":\"")
		bridge_local_write_json_string(&b, branch)
		strings.write_byte(&b, '"')
	}
	if clone_path != "" {
		strings.write_string(&b,",\"clone_path\":\"")
		bridge_local_write_json_string(&b,clone_path)
		strings.write_byte(&b,'"')
	}
	if pushed >= 0 {
		strings.write_string(&b, ",\"pushed\":")
		strings.write_string(&b, "true" if pushed == 1 else "false")
	}
	if submitted_commits != "" {
		strings.write_string(&b, ",\"submitted_commits\":")
		strings.write_string(&b, submitted_commits)
	}
	strings.write_string(&b, ",\"files\":")
	strings.write_string(&b, files_json if strings.trim_space(files_json) != "" else "[]")
	strings.write_byte(&b, '}')
	return strings.to_string(b)
}

// bridge_taskv2_head_pushed reports whether any remote-tracking ref already
// contains head, from refs on this machine only (no network): 1 yes, 0 no,
// -1 unknown. Delivery tracking refines this later.
bridge_taskv2_head_pushed :: proc(g: WD_Git, repo, head: string) -> int {
	if !wd_sha(head) do return -1
	out, code := wd_git_call(g,repo,{"for-each-ref","--count=1","--format=%(refname)","--contains",head,"refs/remotes"})
	if code != 0 do return -1
	return 1 if strings.trim_space(out) != "" else 0
}

// Only the recorded base contributes to delivery evidence. Use the already
// captured OID, not HEAD (the workspace may move during submit enrichment).
bridge_taskv2_submitted_commits :: proc(g: WD_Git, repo, base, head: string) -> (result: domain.Work_Submitted_Commits) {
	result.commits = []string{}
	if !wd_sha(base) {
		result.state = "missing_base"
		return
	}
	result.base_sha, result.state = base, "unavailable"
	if !wd_sha(head) do return
	shallow, status := wd_git_call(g, repo, {"rev-parse", "--is-shallow-repository"})
	if status != 0 || strings.trim_space(shallow) != "false" do return
	max_count := fmt.tprintf("--max-count=%d", domain.WORK_SUBMITTED_COMMITS_LIMIT + 1)
	range := fmt.tprintf("%s..%s", base, head)
	out, rc := wd_git_call(g, repo, {"--no-replace-objects", "rev-list", max_count, range, "--"})
	if rc != 0 || len(out) >= BRIDGE_PROCESS_OUTPUT_LIMIT do return
	items := make([dynamic]string, context.temp_allocator)
	for sha in strings.split_lines_iterator(&out) {
		if !wd_sha(sha) do return
		append(&items, sha)
	}
	if len(items) > domain.WORK_SUBMITTED_COMMITS_LIMIT {
		result.state = "limit"
		return
	}
	result.state, result.commits = "complete", items[:]
	return
}

// bridge_taskv2_params_inject prepends `"key":<raw_json>` to a params object.
// Pure. A missing / empty / non-object params becomes `{"key":<raw>}`. When the
// object already carries `key` at its top level the caller's value wins and the
// params are returned unchanged (an agent that passes --vcs-base explicitly is
// not second-guessed).
bridge_taskv2_params_inject :: proc(params, key, raw_json: string) -> string {
	body := strings.trim_space(params)
	if _, has_str := jsonx.extract_string_found(body, key, true, context.temp_allocator); has_str do return strings.clone(params)
	if _, has_obj := jsonx.extract_raw_object(body, key, true, context.temp_allocator); has_obj do return strings.clone(params)
	if body == "" || body == "{}" || body[0] != '{' {
		return strings.concatenate({"{\"", key, "\":", raw_json, "}"})
	}
	return strings.concatenate({"{\"", key, "\":", raw_json, ",", body[1:]})
}

// bridge_taskv2_repo_for_agent resolves the git repository the lease verbs
// describe (see the file header for the order). Returns ("", false) when none of
// the candidates is a git repository. The path is an owned clone.
bridge_taskv2_repo_for_agent :: proc(params: string, rec: Bridge_Local_Agent_Token_Record) -> (string, bool) {
	if cwd := strings.trim_space(bridge_local_extract_json_string(params, "cwd", "", context.temp_allocator)); cwd != "" {
		if _, ok := bridge_taskv2_git_dirty(cwd); ok do return strings.clone(cwd), true
	}
	if launch, has := bridge_runtime_get_launch(rec.agent_instance_id); has {
		if p := strings.trim_space(launch.project_path); p != "" {
			if _, ok := bridge_taskv2_git_dirty(p); ok do return strings.clone(p), true
		}
		if p := strings.trim_space(launch.run_dir); p != "" {
			if _, ok := bridge_taskv2_git_dirty(p); ok do return strings.clone(p), true
		}
	}
	return "", false
}

// Git may walk up from a subdirectory into the launch checkout. Compare
// canonical top levels, not the spelling of the path supplied by the CLI.
bridge_taskv2_git_toplevel :: proc(path: string) -> string {
	if path == "" do return ""
	out, ok := vcs_run({"git", "-C", path, "rev-parse", "--show-toplevel"})
	defer delete(out)
	if !ok do return ""
	root, resolved := bridge_os_real_path(strings.trim_space(out))
	return root if resolved else ""
}

bridge_taskv2_submit_repo :: proc(params, shared_path: string, allow_cwd := true) -> string {
	get :: proc(params, key: string) -> string {
		return bridge_local_extract_json_string(params, key, "", context.temp_allocator)
	}
	shared := bridge_taskv2_git_toplevel(shared_path)
	for key in ([?]string{"placement_workdir", "workdir", "cwd"}) {
		if key == "cwd" && !allow_cwd do continue
		path := get(params, key)
		if path == "" do continue
		root := bridge_taskv2_git_toplevel(path)
		if root == "" || root == shared do continue
		if key != "cwd" {
			canonical, resolved := bridge_os_real_path(path)
			if !resolved || canonical != root do continue
		}
		return root
	}
	return ""
}

// bridge_taskv2_enrich_lease_params returns the params the bridge relays for a
// lease verb: next gets `vcs_base`, submit/handoff get `vcs`. Anything else, or
// no repository, relays `params` unchanged (always an owned clone).
bridge_taskv2_enrich_lease_params :: proc(method, params: string, rec: Bridge_Local_Agent_Token_Record) -> string {
	// A sandboxed caller (its own channel) never makes the bridge run git in a
	// path the box names: its checkout is the box clone, which the host must not
	// open (spec §5.4 C1), so no VCS facts are gathered here. Host git that still
	// runs on lease next/switch/claim (delivery_rewrite_lease_response, the pack
	// worktree in bridge_taskv2_apply_lease_pack) uses only hub-supplied paths in
	// the host's own repo and run dir (TASK.md the box reads read-only); M1.4
	// replaces it with box-clone seeding and bundle ingest.
	if bridge_sandbox_request_is_channel() do return strings.clone(params)
	// A coordinator assigning another instance cannot describe that instance's
	// checkout using its own cwd or VCS base.
	if method == "agent.lease.claim" && !bridge_taskv2_claim_is_local(params, rec.agent_instance_id) do return strings.clone(params)
	repo: string
	if method == "agent.lease.submit" || method == "agent.lease.handoff" {
		launch, known := bridge_runtime_get_launch(rec.agent_instance_id)
		repo = strings.clone(bridge_taskv2_submit_repo(params, launch.project_path, allow_cwd = known))
	} else {
		repo, _ = bridge_taskv2_repo_for_agent(params, rec)
	}
	if repo == "" do return strings.clone(params)
	defer delete(repo)
	head, head_ok := bridge_taskv2_git_head(repo)
	if !head_ok do return strings.clone(params)
	defer delete(head)

	switch method {
	case "agent.lease.next", "agent.lease.claim":
		quoted := bridge_local_json_escaped(head)
		defer delete(quoted)
		raw := strings.concatenate({"\"", quoted, "\""})
		defer delete(raw)
		return bridge_taskv2_params_inject(params, "vcs_base", raw)
	case "agent.lease.submit", "agent.lease.handoff":
		dirty, _ := bridge_taskv2_git_dirty(repo)
		ref, _ := vcs_run({"git", "-C", repo, "symbolic-ref", "-q", "HEAD"})
		defer delete(ref)
		branch := strings.trim_prefix(strings.trim_space(ref), "refs/heads/")
		base := bridge_local_extract_json_string(params,"vcs_base","",context.temp_allocator)
		if strings.trim_space(base)=="" do base=delivery_worktree_base(WD_Git{run=wd_git_process},repo)
		files := bridge_taskv2_git_files_json(repo,base)
		defer delete(files)
		checkpoint_path := repo
		// Preserve the placement's path spelling when Git canonicalizes a
		// symlinked chain directory. The Hub matches its configured clone path.
		if placed := jsonx.extract_string(params,"placement_workdir","",true,context.temp_allocator); placed != "" {
			if canonical, found := bridge_os_real_path(placed); found && canonical == repo do checkpoint_path = placed
		}
		submitted: string
		pushed := -1
		if method == "agent.lease.submit" && branch != "" {
			// Only the placed checkout can carry new delivery evidence. Leave
			// legacy review enrichment intact.
			placed := jsonx.extract_string(params,"placement_workdir","",true,context.temp_allocator)
			if placed != "" && checkpoint_path == placed {
				recorded := delivery_worktree_base(WD_Git{run=wd_git_process},repo)
				evidence := bridge_taskv2_submitted_commits(WD_Git{run=wd_git_exact_process},repo,recorded,head)
				if body, err := json.marshal(evidence,allocator=context.temp_allocator); err == nil do submitted = string(body)
				pushed = bridge_taskv2_head_pushed(delivery_git(),repo,head)
			}
		}
		obj := bridge_taskv2_vcs_object_json(head, dirty, files, checkpoint_path, branch, "", submitted, pushed)
		defer delete(obj)
		return bridge_taskv2_params_inject(params, "vcs", obj)
	}
	return strings.clone(params)
}

// bridge_agent_lease_local_rpc fulfils the .Local lease routes: enrich, then
// relay to the SAME hub agent-actions path a plain .Envelope route would use,
// with identical error mapping (mirrors the .Envelope branch of the dispatcher).
// On a non-peek `agent.lease.next` (or `agent.lease.switch`) that returns a
// `pack`, materializes `<run_dir>/TASK.md`.
bridge_agent_lease_local_rpc :: proc(request_id, method: string, hub_path: []string, params: string, rec: Bridge_Local_Agent_Token_Record, fetch: Bridge_Hub_Fetch = bridge_hub_http_send) -> string {
	if strings.trim_space(rec.instance_token) == "" do return bridge_local_response_error(request_id, "unavailable", "Bridge-held instance token is unavailable")
	// The hub is down (no runtime session): nothing is sent, so the caller can
	// safely retry. A relay failure after sending stays retryable_unavailable —
	// the hub may have committed it (F2).
	if !sync.atomic_load(&bridge_hub_runtime_up) do return bridge_local_response_error(request_id, "hub_unreachable", "Hub is unreachable; the request was not sent")
	// A sandboxed caller's VCS facts come from its box clone, through a bundle
	// the host checks strictly (sandbox_vcs.odin); a refusal is never relayed.
	enriched: string
	box_advance: Sandbox_Pending_Advance
	if bridge_sandbox_request_is_channel() {
		refused: string
		enriched, refused, box_advance = bridge_sandbox_enrich_lease_params(method, params, rec.agent_instance_id)
		if refused != "" do return bridge_local_response_error(request_id, "sandbox_vcs_refused", refused)
	} else {
		enriched = bridge_taskv2_enrich_lease_params(method, params, rec)
	}
	defer delete(enriched)
	// REQ-SCHED-39: send the version of the pack TASK.md was written from, so
	// an unchanged pack is neither rebuilt by the hub nor rewritten here.
	eff := enriched
	run_dir := bridge_taskv2_lease_run_dir(rec)
	sent_version := ""
	injected := false
	if method == "agent.lease.next" {
		eff, sent_version, injected = bridge_taskv2_inject_pack_version(enriched, run_dir)
	}
	defer if injected do delete(eff)
	relay := bridge_local_relay_agent_envelope_via(hub_path, method, eff, rec, httpc.LONG_TRANSFER_TIMEOUT_MS, fetch)
	defer delete(relay.body)
	if !relay.ok do return bridge_local_relay_failure(request_id, "Hub relay failed", relay)
	if relay.status < 200 || relay.status >= 300 do return bridge_local_response_error(request_id, "hub_error", relay.body)
	// A repo task's placement names no paths: resolve them on this machine
	// before TASK.md, ham-ctl or the agent read the reply.
	if method == "agent.lease.next" || method == "agent.lease.switch" || method == "agent.lease.claim" {
		// A box gets no host worktree and no delivery rewrite: its own clone is
		// seeded and its Workdir is /work.
		if !bridge_sandbox_request_is_channel() {
			if rewritten, changed := delivery_rewrite_lease_response(WD_Git{run=wd_git_process}, delivery_home(), relay.body); changed {
				delete(relay.body)
				relay.body = strings.clone(rewritten)
			}
		} else {
			boxed, why := bridge_sandbox_lease_pack_for_box(rec.agent_instance_id, relay.body)
			if why != "" do return bridge_local_response_error(request_id, "sandbox_vcs_refused", why)
			delete(relay.body)
			relay.body = strings.clone(boxed)
		}
	}
	// Switch has already committed the handoff before this Bridge installs the
	// next task's pack. A local checkout/materialization failure cannot undo it.
	bridge_report_memory_write_citations(method, eff, relay, instance_id = rec.agent_instance_id)
	if strings.trim_space(relay.body) == "" do return bridge_local_response_data(request_id, "{}")
	if method == "agent.lease.next" || method == "agent.lease.switch" || method == "agent.lease.withdraw" || (method == "agent.lease.claim" && bridge_taskv2_claim_is_local(params, rec.agent_instance_id)) {
		if code, message := bridge_taskv2_apply_lease_pack(method, params, run_dir, sent_version, relay.body, skip_worktree = bridge_sandbox_request_is_channel()); code != "" {
			return bridge_local_response_error(request_id, code, message)
		}
	}
	if (method == "agent.lease.submit" || method == "agent.lease.handoff") && (box_advance.head != "" || box_advance.drop_checkpoints) {
		// The hub accepted the box's submit: only now does the host task branch
		// move to the ingested head (fast-forward, checked before the relay).
		if ok, why := bridge_sandbox_after_submit(box_advance); !ok {
			fmt.eprintln("bridge sandbox: accepted submit could not advance the host task branch:", why)
			warned := bridge_taskv2_params_inject(relay.body, "warning", `"The host task branch could not be advanced to the submitted head; the merge will use the previous tip."`)
			defer delete(warned)
			return bridge_local_response_data(request_id, warned)
		}
	}
	if method == "agent.lease.submit" {
		// Best effort: a failed pin never fails an accepted submit.
		_ = bridge_taskv2_pin_after_submit(WD_Git{run=wd_git_process}, enriched, relay.body)
	}
	if method == "agent.lease.submit" || method == "agent.lease.handoff" {
		if _, has_vcs := jsonx.extract_raw_object(enriched, "vcs", true, context.temp_allocator); !has_vcs {
			warned := bridge_taskv2_params_inject(relay.body, "warning", `"No task worktree HEAD was recorded. Pass --workdir <path>."`)
			defer delete(warned)
			return bridge_local_response_data(request_id, warned)
		}
	}
	return bridge_local_response_data(request_id, relay.body)
}

// ---- M3: TASK.md Materialiser + Vault Decryption + 8k-Token Field-Safe Cap -

BRIDGE_TASK_MD_MAX_BYTES :: 32_000 // ~8k tokens (@ 4 bytes/token)

Bridge_Task_Md_Input :: struct {
	fetch: string, // exact pinned generation command for mixed-work inputs
	ref:      string,
	resolved: bool,
	body:     string,
	dropped:  bool,
}

// A task this one waits for, as the hub's pack `dependencies` entry describes
// it: its latest handoff, output and last commit. `dropped` hides the output for
// size (the summary and dead ends always stay). A legacy pack's `verify` result
// is ignored: verification commands were removed.
Bridge_Task_Md_Dependency :: struct {
	task_id, title, state, summary:   string,
	decisions, dead_ends, next_steps: []string,
	output, output_ref:               string,
	output_omitted, dropped:          bool,
	head:                             string,
}

bridge_taskv2_parse_dependencies :: proc(pack_json: string) -> []Bridge_Task_Md_Dependency {
	out := make([dynamic]Bridge_Task_Md_Dependency, context.temp_allocator)
	arr, has := bridge_provider_json_extract_array(pack_json, "dependencies")
	if !has do return out[:]
	defer delete(arr)
	objs := bridge_provider_json_top_level_objects(arr)
	defer bridge_bootstrap_free_object_slice(objs)
	dec_list :: proc(obj, key: string) -> []string {
		raw := jsonx.extract_string_array(obj, key, true, context.temp_allocator)
		for &v in raw do v = bridge_taskv2_open_refused(v)
		return raw[:]
	}
	for obj in objs {
		d := Bridge_Task_Md_Dependency{
			task_id        = jsonx.extract_string(obj, "task_id", "", true, context.temp_allocator),
			title          = bridge_taskv2_open_title(jsonx.extract_string(obj, "title", "", true, context.temp_allocator)),
			state          = jsonx.extract_string(obj, "state", "", true, context.temp_allocator),
			summary        = bridge_taskv2_open_refused(jsonx.extract_string(obj, "summary", "", true, context.temp_allocator)),
			decisions      = dec_list(obj, "decisions"),
			dead_ends      = dec_list(obj, "dead_ends"),
			next_steps     = dec_list(obj, "next_steps"),
			output_ref     = jsonx.extract_string(obj, "output_ref", "", true, context.temp_allocator),
			head           = jsonx.extract_string(obj, "head", "", true, context.temp_allocator),
		}
		d.output_omitted, _ = jsonx.extract_bool_literal(obj, "output_omitted", true)
		if o, ok := jsonx.extract_raw_object(obj, "output", true, context.temp_allocator); ok do d.output = bridge_taskv2_open_fenced(o)
		append(&out, d)
	}
	return out[:]
}

// bridge_taskv2_write_dependencies renders the "From The Tasks This One Waits
// For" section of TASK.md.
bridge_taskv2_write_dependencies :: proc(b: ^strings.Builder, deps: []Bridge_Task_Md_Dependency, task_id: string) {
	if len(deps) == 0 do return
	strings.write_string(b, "\n## From The Tasks This One Waits For\n")
	strings.write_string(b, "Their work is already merged into your checkout. Build on it; do not redo it, and do not repeat their dead ends.\n")
	for d in deps {
		fmt.sbprintf(b, "\n### %s: %s (%s)\n", d.task_id, d.title, d.state if d.state != "" else "unknown")
		if d.state == "cancelled" do strings.write_string(b, "- This task was **cancelled**; its work may be missing or partial.\n")
		if d.summary != "" {
			fmt.sbprintf(b, "- **Handoff Summary**: %s\n", d.summary)
		} else {
			strings.write_string(b, "- No handoff summary was recorded.\n")
		}
		write_list :: proc(b: ^strings.Builder, label: string, items: []string) {
			if len(items) == 0 do return
			fmt.sbprintf(b, "- **%s**:\n", label)
			for it in items do fmt.sbprintf(b, "  - %s\n", it)
		}
		write_list(b, "Decisions", d.decisions)
		write_list(b, "Dead Ends (DO NOT REPEAT)", d.dead_ends)
		write_list(b, "Next Steps It Left", d.next_steps)
		if d.head != "" do fmt.sbprintf(b, "- **Last Commit**: `%s` (see what it changed with `git show --stat %s`)\n", d.head, d.head)
		ref := d.output_ref if d.output_ref != "" else fmt.tprintf("output:%s", d.task_id)
		switch {
		case d.output != "" && !d.dropped:
			fmt.sbprintf(b, "- **Output**: `%s`\n", d.output)
		case d.output != "" || d.output_omitted:
			fmt.sbprintf(b, "- **Output**: omitted for size — fetch with `ham-ctl task fetch %s %s`\n", task_id, ref)
		case d.output_ref != "":
			fmt.sbprintf(b, "- **Output**: see `%s` under Resolved Inputs\n", d.output_ref)
		}
	}
}

// F6: TASK.md fields the account owner seals. Handoff prose is only ever written
// by sealing clients, so plain text there is refused; prose the Hub may write
// itself (workflow, recovery and attention tasks, answers, reasons) is fenced.
bridge_taskv2_open_refused :: proc(s: string) -> string {
	return bridge_sealed_open(s, .Refuse, allocator = context.temp_allocator)
}

bridge_taskv2_open_fenced :: proc(s: string, inline := true) -> string {
	return bridge_sealed_open(s, .Fence, inline, context.temp_allocator)
}

// Titles are never refused: a sealed title must open, a plain one is folded to
// one short line so it cannot carry instructions across lines.
BRIDGE_TASK_MD_TITLE_MAX :: 200
bridge_taskv2_open_title :: proc(s: string) -> string {
	return bridge_pty_notice_text(bridge_taskv2_decrypt_field(s, context.temp_allocator), BRIDGE_TASK_MD_TITLE_MAX, context.temp_allocator)
}

bridge_taskv2_decrypt_field :: proc(s: string, allocator := context.temp_allocator) -> string {
	if !bridge_has_vault_token(s) do return strings.clone(s, allocator)
	return bridge_decrypt_embedded_vault_tokens(s, allocator = allocator, locked_marker = VAULT_LOCKED_MARKER)
}

Bridge_Task_Md_Prose :: struct {
	title, description, goal: string,
	// The raw field was one sealed token (F6); unsealed prose is fenced in TASK.md.
	description_sealed, goal_sealed: bool,
}

// TASK.md and prompt recall share these opened fields. Optional recall must
// never independently open a vault envelope or read a keystore.
bridge_taskv2_open_prose :: proc(task_obj, brief_obj: string,
	open: proc(string, mem.Allocator) -> string = bridge_taskv2_decrypt_field) -> Bridge_Task_Md_Prose {
	ta := context.temp_allocator
	prose := Bridge_Task_Md_Prose{
		title = open(jsonx.extract_string(task_obj, "title", "", true, ta), ta),
		description = open(jsonx.extract_string(task_obj, "description", "", true, ta), ta),
		goal = open(jsonx.extract_string(brief_obj, "goal", "", true, ta), ta),
	}
	prose.description_sealed = bridge_sealed_whole(jsonx.extract_string(task_obj, "description", "", true, ta))
	prose.goal_sealed = bridge_sealed_whole(jsonx.extract_string(brief_obj, "goal", "", true, ta))
	if strings.trim_space(prose.goal) == "" {
		prose.goal = prose.description
		prose.goal_sealed = prose.description_sealed
	}
	return prose
}

bridge_taskv2_pack_prose :: proc(pack: string,
	open: proc(string, mem.Allocator) -> string = bridge_taskv2_decrypt_field) -> Bridge_Task_Md_Prose {
	ta := context.temp_allocator
	task, _ := jsonx.extract_raw_object(pack, "task", true, ta)
	brief, ok := jsonx.extract_raw_object(pack, "brief", true, ta)
	if !ok do brief, _ = jsonx.extract_raw_object(task, "brief", true, ta)
	return bridge_taskv2_open_prose(task, brief, open)
}

// The least of a description the size cap keeps when it has to cut one.
BRIDGE_TASK_MD_DESCRIPTION_MIN_HEAD :: 2_000

// Everything bridge_taskv2_render_task_md has extracted (and decrypted) from a
// pack. The size cap flips the drop_* / truncation fields and renders again.
Bridge_Task_Md_Doc :: struct {
	task_id, title, kind_label, lease_id, phase:                                  string,
	bridge_id, directory_id, provider, model, why, workdir, branch:               string,
	// What the Workdir is: "" (per-task checkout of the chain directory),
	// "repo" (repo task: merges into repo_dest of repo_name), "folder" (the
	// chain directory itself) or "scratch" (no repo and no folder).
	workdir_kind, repo_name, repo_dest:                                           string,
	merge_conflict, gate_feedback:                                                string,
	attempt_no, max_attempts, review_rounds:                                      int,
	goal, review_focus:                                                           string,
	acceptance:                                                                   []string,
	description:                                                                  string,
	description_truncated:                                                        bool,
	// F6: render goal/description inside the unverified-Hub-text fence.
	goal_fenced, description_fenced:                                              bool,
	chain_summary, prior_work:                                                    string,
	inputs:                                                                       []Bridge_Task_Md_Input,
	deps:                                                                         []Bridge_Task_Md_Dependency,
	vcs_head:                                                                     string,
	vcs_has_dirty, vcs_dirty:                                                     bool,
	vcs_files_arr:                                                                string,
	has_prev:                                                                     bool,
	prev_attempt_no:                                                              int,
	prev_outcome, prev_note:                                                      string,
	handoff_summary:                                                              string,
	drop_handoff_summary:                                                         bool,
	handoff_decisions, handoff_dead_ends, handoff_next_steps:                     []string,
	findings_lines:                                                               []string,
}

// bridge_taskv2_md_code makes s safe inside a Markdown code span on one line:
// no backticks, no control characters, bounded length.
@(private = "file")
bridge_taskv2_md_code :: proc(s: string, max_len := 200) -> string {
	b := strings.builder_make(context.temp_allocator)
	for r in s {
		if strings.builder_len(b) >= max_len { strings.write_string(&b, "…"); break }
		switch {
		case r == '`':       strings.write_byte(&b, '\'')
		case r < 0x20 || r == 0x7f: strings.write_byte(&b, '?')
		case:                strings.write_rune(&b, r)
		}
	}
	return strings.to_string(b)
}

// The sentence for each sandbox exit cause the hub records on an automatic
// restart (recovery_sandbox.odin SANDBOX_EXIT_CAUSE_NAMES).
@(private = "file")
bridge_taskv2_resume_cause_text :: proc(cause: string) -> string {
	switch cause {
	case "crash":               return "the box exited with an error"
	case "oom":                 return "the box was killed for running out of memory"
	case "wall_clock":          return "the box reached its wall-clock limit"
	case "sandbox_unavailable": return "the sandbox runtime was unavailable (the Podman VM was down or its helper was missing)"
	case "unknown":             return "the box stopped without an exit cause (for example a bridge or Podman VM restart)"
	}
	return fmt.tprintf("the box stopped (`%s`)", bridge_taskv2_md_code(cause, 40))
}

// bridge_taskv2_resumed_section renders pack.resumed (REQ-SBX-RES-4): why the
// interrupted run ended (the hub, from the box's own exit events) and what the
// bridge restored into the fresh box (resumed.checkpoint).
bridge_taskv2_resumed_section :: proc(resumed: string) -> string {
	ta := context.temp_allocator
	b := strings.builder_make(ta)
	strings.write_string(&b, "\n## Resumed\n")
	cause := jsonx.extract_string(resumed, "cause", "", true, ta)
	if cause != "" {
		fmt.sbprintf(&b, "Your previous run of this task was interrupted: %s", bridge_taskv2_resume_cause_text(cause))
		if at := jsonx.extract_string(resumed, "interrupted_at", "", true, ta); at != "" do fmt.sbprintf(&b, " (at %s)", bridge_taskv2_md_code(at, 40))
		strings.write_string(&b, ". Heimdall restarted you automatically")
		if n := jsonx.extract_int(resumed, "restart", 0, true); n > 0 {
			fmt.sbprintf(&b, " (restart %d of %d)", n, jsonx.extract_int(resumed, "restarts_max", n, true))
		}
		strings.write_string(&b, ".\n")
	} else {
		strings.write_string(&b, "This box was relaunched for a task it had worked on before.\n")
	}
	cp, has_cp := jsonx.extract_raw_object(resumed, "checkpoint", true, ta)
	if !has_cp {
		strings.write_string(&b, "- Run `ham-ctl lease next` first: it restores this task's latest checkpoint into `/work`, if one was saved, and this section then names it.\n")
		return strings.to_string(b)
	}
	tip := bridge_taskv2_md_code(jsonx.extract_string(cp, "tip", "", true, ta), 40)
	ref := bridge_taskv2_md_code(jsonx.extract_string(cp, "ref", "", true, ta))
	head := bridge_taskv2_md_code(jsonx.extract_string(cp, "head", "", true, ta), 40)
	cp_time := bridge_taskv2_md_code(jsonx.extract_string(cp, "time", "", true, ta), 40)
	restored, _ := jsonx.extract_bool_literal(cp, "restored", true)
	if restored {
		fmt.sbprintf(&b, "- **Checkpoint restored**: `%s` at `%s` (%s), into `/work`. Your commits up to it are on the task branch; its uncommitted changes are back as uncommitted changes.\n", ref, head, cp_time)
		files := jsonx.extract_string_array(cp, "files", true, ta)
		if len(files) > 0 {
			strings.write_string(&b, "- **Changed files** (since the task branch): ")
			for f, i in files {
				if i > 0 do strings.write_string(&b, ", ")
				fmt.sbprintf(&b, "`%s`", bridge_taskv2_md_code(f))
			}
			if more := jsonx.extract_int(cp, "files_more", 0, true); more > 0 do fmt.sbprintf(&b, " (+%d more)", more)
			strings.write_byte(&b, '\n')
		}
		fmt.sbprintf(&b, "- Work after %s may be lost; check `git log` and `git status` before you continue.\n", cp_time)
		return strings.to_string(b)
	}
	switch jsonx.extract_string(cp, "reason", "", true, ta) {
	case "stale":
		fmt.sbprintf(&b, "- **Checkpoint not restored**: `%s` at `%s` (%s) is older than the task branch (`%s`): work was submitted or handed off after it.\n", ref, head, cp_time, tip)
	case "failed":
		fmt.sbprintf(&b, "- **Checkpoint could not be restored**; `/work` starts at the task branch (`%s`).\n", tip)
	case:
		fmt.sbprintf(&b, "- **No checkpoint restored**: none was saved for this task. `/work` starts at the task branch (`%s`).\n", tip)
	}
	fmt.sbprintf(&b, "- Work after the task branch tip `%s` (the last work that left the box: a submit, handoff or the seed) may be lost; check `git log` before you continue.\n", tip)
	return strings.to_string(b)
}

bridge_taskv2_description_trailer :: proc(task_id: string) -> string {
	return fmt.tprintf("_(description truncated — run `ham-ctl task show %s` for the full text)_\n", task_id)
}

// bridge_taskv2_utf8_head returns at most n bytes of s, cut on a rune boundary.
bridge_taskv2_utf8_head :: proc(s: string, n: int) -> string {
	if n >= len(s) do return s
	if n <= 0 do return ""
	i := n
	for i > 0 && (s[i] & 0xC0) == 0x80 do i -= 1
	return s[:i]
}

bridge_taskv2_build_task_md :: proc(d: ^Bridge_Task_Md_Doc, alloc := context.temp_allocator) -> string {
	b := strings.builder_make(alloc)
	fmt.sbprintf(&b, "# Task %s: %s (%s, attempt #%d)\n\n", d.task_id, d.title, d.kind_label, d.attempt_no)
	fmt.sbprintf(&b, "- **Claim**: `%s` (%s, attempt %d/%d, review_rounds: %d). Durable; does not expire.\n", d.lease_id, d.phase, d.attempt_no, d.max_attempts, d.review_rounds)
	if d.phase == "waiting" {
		strings.write_string(&b, "- **Waiting**: You retain this task and your claim while review or dependencies are pending. Wait for this task to resume or for explicit coordinator direction; do not pull unrelated work.\n")
	}
	if d.bridge_id != "" || d.directory_id != "" || d.provider != "" || d.model != "" {
		fmt.sbprintf(&b, "- **Placement**: bridge=`%s` directory=`%s` provider=`%s` model=`%s`\n", d.bridge_id, d.directory_id, d.provider, d.model)
	}
	if d.workdir != "" {
		switch d.workdir_kind {
		case "repo":
			fmt.sbprintf(&b, "- **Workdir**: `%s` on branch `%s`. `cd` there and do all work and commits in it; it is your own checkout of %s, merged into `%s` when the task is done.\n",
				d.workdir, d.branch, d.repo_name if d.repo_name != "" else "the task's repo", d.repo_dest if d.repo_dest != "" else "the repo's default branch")
		case "folder":
			fmt.sbprintf(&b, "- **Workdir**: `%s`. `cd` there and do the work in it; it is the project folder itself (no per-task checkout, nothing is merged).\n", d.workdir)
		case "scratch":
			fmt.sbprintf(&b, "- **Workdir**: `%s`. `cd` there and do the work in it. It is a scratch folder: this task has no repo and its project has no folder, so nothing here is tracked or merged. To track delivery, set a repo: `ham-ctl repos assign --task-id %s --repo-id <id>`.\n", d.workdir, d.task_id)
		case:
			fmt.sbprintf(&b, "- **Workdir**: `%s` on branch `%s`. `cd` there and do all work and commits in it; it is your own checkout, merged into the directory when the task is done.\n", d.workdir, d.branch)
		}
	}
	// gate_feedback carries ready-made sections (answered block, gate rejection).
	if d.gate_feedback != "" do strings.write_string(&b, d.gate_feedback)
	if d.merge_conflict != "" {
		strings.write_string(&b, "\n## Merge Conflict\n")
		if d.workdir_kind == "repo" {
			// Name the exact ref: the destination as origin has it now.
			dest := d.repo_dest if d.repo_dest != "" else "<destination>"
			fmt.sbprintf(&b, "This task was done, but branch `%s` did not merge into `%s`: %s.\n", d.branch, dest, bridge_taskv2_conflict_summary(d.merge_conflict))
			fmt.sbprintf(&b, "In the Workdir, bring in the destination and resolve: `git fetch origin %s && git merge origin/%s`. Resolve the conflicts, commit, run checks appropriate to the change, and submit with the commands and outcomes in the summary. This merge is part of the task; it does not break the brief's limits.\n", dest, dest)
		} else {
			fmt.sbprintf(&b, "This task was done, but branch `%s` did not merge into its directory: %s.\n", d.branch, bridge_taskv2_conflict_summary(d.merge_conflict))
			strings.write_string(&b, "In the Workdir, merge the directory's current branch into yours (`git merge <that branch>`), resolve the conflicts, commit, run checks appropriate to the change, and submit with the commands and outcomes in the summary.\n")
		}
	}
	strings.write_string(&b, "\n## Brief\n")
	if d.goal != "" && d.goal_fenced {
		fmt.sbprintf(&b, "**Goal**:\n%s\n", bridge_sealed_fence(d.goal, allocator = context.temp_allocator))
	} else if d.goal != "" {
		fmt.sbprintf(&b, "**Goal**: %s\n", d.goal)
	}
	if len(d.acceptance) > 0 {
		strings.write_string(&b, "**Acceptance**:\n")
		for a in d.acceptance {
			fmt.sbprintf(&b, "- %s\n", a)
		}
	}
	// A reviewer's brief.review_focus: what its agent is asked to check.
	if d.review_focus != "" do fmt.sbprintf(&b, "**Review focus**: %s\n", d.review_focus)

	if strings.trim_space(d.description) != "" {
		strings.write_string(&b, "\n## Description\n")
		// Fenced after any size cut, so the closing marker always survives.
		desc := bridge_sealed_fence(d.description, allocator = context.temp_allocator) if d.description_fenced else d.description
		strings.write_string(&b, desc)
		if !strings.has_suffix(desc, "\n") do strings.write_byte(&b, '\n')
		if d.description_truncated do strings.write_string(&b, bridge_taskv2_description_trailer(d.task_id))
	}

	strings.write_string(&b, "\n## Chain Summary\n")
	if strings.trim_space(d.chain_summary) != "" {
		strings.write_string(&b, d.chain_summary)
		if !strings.has_suffix(d.chain_summary, "\n") do strings.write_byte(&b, '\n')
	} else {
		strings.write_string(&b, "_(none)_\n")
	}

	bridge_taskv2_write_dependencies(&b, d.deps, d.task_id)

	if len(d.inputs) > 0 {
		strings.write_string(&b, "\n## Resolved Inputs\n")
		for inp in d.inputs {
			if inp.dropped && inp.fetch != "" {
				fmt.sbprintf(&b, "- `%s`: output omitted; fetch the pinned generation with `%s`\n", inp.ref, inp.fetch)
			} else if inp.dropped {
				fmt.sbprintf(&b, "- `%s`: omitted for size — fetch with `ham-ctl task fetch %s %s`\n", inp.ref, d.task_id, inp.ref)
			} else if inp.resolved {
				fmt.sbprintf(&b, "- `%s`: %s\n", inp.ref, inp.body)
			} else {
				fmt.sbprintf(&b, "- `%s`: _(unresolved — `ham-ctl task fetch %s %s`)_\n", inp.ref, d.task_id, inp.ref)
			}
		}
	}

	strings.write_string(&b, "\n## Where You Are\n")
	if d.vcs_head != "" {
		fmt.sbprintf(&b, "- **HEAD**: `%s` (dirty: `%v`)\n", d.vcs_head, d.vcs_dirty if d.vcs_has_dirty else false)
		if strings.has_prefix(strings.trim_space(d.vcs_files_arr), "[") && strings.trim_space(d.vcs_files_arr) != "[]" {
			fmt.sbprintf(&b, "- **Changed files**: `%s`\n", strings.trim_space(d.vcs_files_arr))
		}
	} else {
		strings.write_string(&b, "- No prior VCS state recorded.\n")
	}

	if d.has_prev {
		fmt.sbprintf(&b, "\n## Previous Attempt (#%d)\n", d.prev_attempt_no)
		if d.prev_outcome != "" {
			fmt.sbprintf(&b, "- **Outcome**: `%s`\n", d.prev_outcome)
		}
		if d.prev_note != "" {
			fmt.sbprintf(&b, "- **Last Heartbeat Note**: %s\n", d.prev_note)
		}
		if d.drop_handoff_summary {
			fmt.sbprintf(&b, "- **Handoff Summary**: omitted for size — fetch with `ham-ctl task fetch %s facet:%s:%d:handoff`\n", d.task_id, d.task_id, d.prev_attempt_no)
		} else if d.handoff_summary != "" {
			fmt.sbprintf(&b, "- **Handoff Summary**: %s\n", d.handoff_summary)
		}
		if len(d.handoff_decisions) > 0 {
			strings.write_string(&b, "- **Decisions**:\n")
			for dec in d.handoff_decisions {
				fmt.sbprintf(&b, "  - %s\n", dec)
			}
		}
		if len(d.handoff_dead_ends) > 0 {
			strings.write_string(&b, "- **Dead Ends (DO NOT REPEAT)**:\n")
			for de in d.handoff_dead_ends {
				fmt.sbprintf(&b, "  - %s\n", de)
			}
		}
		if len(d.handoff_next_steps) > 0 {
			strings.write_string(&b, "- **Next Steps**:\n")
			for ns in d.handoff_next_steps {
				fmt.sbprintf(&b, "  - %s\n", ns)
			}
		}
	}

	if len(d.findings_lines) > 0 {
		strings.write_string(&b, "\n## Open Findings\n")
		for fl in d.findings_lines {
			strings.write_string(&b, fl)
			strings.write_byte(&b, '\n')
		}
	}

	fmt.sbprintf(&b, "\n## Why You Were Chosen\n`%s`\n", d.why)

	// F11: the rules card is this bridge's compiled copy; the pack's
	// protocol.rules (Hub text) is never rendered.
	strings.write_string(&b, "\n## Protocol Rules\n")
	for r in contracts.TASKV2_PROTOCOL_RULES {
		strings.write_string(&b, r)
		strings.write_byte(&b, '\n')
	}
	// Keep optional recall as a suffix so bootstrap can strip it on vault lock.
	strings.write_string(&b, d.prior_work)
	return strings.to_string(b)
}

// bridge_taskv2_render_task_md decrypts all vault:v2 tokens in pack_json,
// applies the field-safe 8k-token (max_bytes) cap AFTER decryption (never inside a
// field, dropping in order: 1. resolved input bodies, then dependency outputs
// -> 2. previous handoff summary -> 3. task description cut to a head with a trailer;
// preserving brief, dead_ends, and open findings intact),
// and renders the Markdown document for <run_dir>/TASK.md.
bridge_taskv2_render_task_md :: proc(pack_json: string, max_bytes: int = BRIDGE_TASK_MD_MAX_BYTES, allocator := context.allocator,
	recall: ^Prompt_Recall = nil, allowed_memory: map[string]bool = nil, delivered: ^[dynamic]string = nil,
	opened: ^Bridge_Task_Md_Prose = nil, prior_bytes: ^int = nil) -> string {
	if !strings.has_prefix(strings.trim_space(pack_json), "{") {
		return strings.clone("", allocator)
	}
	lease_obj, _ := jsonx.extract_raw_object(pack_json, "lease", true, context.temp_allocator)
	task_obj, _ := jsonx.extract_raw_object(pack_json, "task", true, context.temp_allocator)
	brief_obj, has_brief := jsonx.extract_raw_object(pack_json, "brief", true, context.temp_allocator)
	if !has_brief && task_obj != "" {
		brief_obj, _ = jsonx.extract_raw_object(task_obj, "brief", true, context.temp_allocator)
	}
	chain_obj, _ := jsonx.extract_raw_object(pack_json, "chain", true, context.temp_allocator)
	placement_obj, has_place := jsonx.extract_raw_object(pack_json, "placement", true, context.temp_allocator)
	if !has_place && lease_obj != "" {
		placement_obj, _ = jsonx.extract_raw_object(lease_obj, "placement", true, context.temp_allocator)
	}
	where_obj, _ := jsonx.extract_raw_object(pack_json, "where_you_are", true, context.temp_allocator)
	prev_obj, _ := jsonx.extract_raw_object(pack_json, "previous_attempt", true, context.temp_allocator)

	lease_id := jsonx.extract_string(pack_json, "lease_id", jsonx.extract_string(lease_obj, "lease_id", "", true, context.temp_allocator), true, context.temp_allocator)
	task_id := jsonx.extract_string(pack_json, "task_id", jsonx.extract_string(task_obj, "task_id", "", true, context.temp_allocator), true, context.temp_allocator)
	lease_kind := jsonx.extract_string(lease_obj, "kind", "work", true, context.temp_allocator)
	// The heading names the lease kind; there are no review roles (REQ-SCHED-6).
	kind_label := "reviewer" if lease_kind == "review" else "worker"
	review_focus := bridge_taskv2_open_fenced(jsonx.extract_string(lease_obj, "review_focus", "", true, context.temp_allocator)) if lease_kind == "review" else ""
	attempt_no := jsonx.extract_int(pack_json, "attempt_no", jsonx.extract_int(lease_obj, "attempt_no", 1, true), true)
	max_attempts := jsonx.extract_int(pack_json, "max_attempts", jsonx.extract_int(lease_obj, "max_attempts", 3, true), true)
	review_rounds := jsonx.extract_int(pack_json, "review_rounds", jsonx.extract_int(lease_obj, "review_rounds", 0, true), true)
	phase := jsonx.extract_string(pack_json, "phase", jsonx.extract_string(lease_obj, "phase", "active", true, context.temp_allocator), true, context.temp_allocator)
	why := jsonx.extract_string(pack_json, "why", "first_grant", true, context.temp_allocator)

	bridge_id := jsonx.extract_string(placement_obj, "bridge_id", "", true, context.temp_allocator)
	directory_id := jsonx.extract_string(placement_obj, "directory_id", "", true, context.temp_allocator)
	provider := jsonx.extract_string(placement_obj, "provider", "", true, context.temp_allocator)
	model := jsonx.extract_string(placement_obj, "model", "", true, context.temp_allocator)
	workdir := jsonx.extract_string(placement_obj, "workdir", "", true, context.temp_allocator)
	branch := jsonx.extract_string(placement_obj, "branch", "", true, context.temp_allocator)
	workdir_kind, repo_name, repo_dest := bridge_taskv2_workdir_kind(placement_obj, task_id, &workdir)
	merge_conflict := ""
	if mc, has_mc := jsonx.extract_raw_object(pack_json, "merge_conflict", true, context.temp_allocator); has_mc {
		detail := jsonx.extract_string(mc, "detail", "", true, context.temp_allocator)
		files := jsonx.extract_string(mc, "files", "", true, context.temp_allocator)
		merge_conflict = fmt.tprintf("%s%s", detail, fmt.tprintf(" (files: %s)", files) if files != "" else "")
		if merge_conflict == "" do merge_conflict = "the branch did not merge"
	}
	gate_feedback := ""
	answer_section := ""
	if gf, has_gf := jsonx.extract_raw_object(pack_json, "gate_feedback", true, context.temp_allocator); has_gf {
		summary := bridge_taskv2_open_fenced(jsonx.extract_string(gf, "summary", "", true, context.temp_allocator))
		findings_raw, _ := jsonx.extract_raw_array(gf, "findings", true, context.temp_allocator)
		round := jsonx.extract_int(gf, "round", 1, true)
		gb := strings.builder_make(context.temp_allocator)
		fmt.sbprintf(&gb, "Your previous output was rejected at the approval gate (round %d).\n", round)
		if strings.trim_space(summary) != "" do fmt.sbprintf(&gb, "**Reviewer's reason**: %s\n", summary)
		if strings.trim_space(findings_raw) != "" && strings.trim_space(findings_raw) != "[]" do fmt.sbprintf(&gb, "**Findings**: `%s`\n", strings.trim_space(findings_raw))
		strings.write_string(&gb, "Address this feedback in a new output; a new gate follows your submission.\n")
		gate_feedback = strings.to_string(gb)
	}

	// A block this attempt resumes from was answered: shown before the gate
	// feedback, in the same "notices" slot of the document.
	if ans, has_ans := jsonx.extract_raw_object(pack_json, "answer", true, context.temp_allocator); has_ans {
		q := bridge_taskv2_open_fenced(jsonx.extract_string(ans, "question", "", true, context.temp_allocator))
		note := bridge_taskv2_open_fenced(jsonx.extract_string(ans, "note", "", true, context.temp_allocator))
		by := jsonx.extract_string(ans, "by", "", true, context.temp_allocator)
		ab := strings.builder_make(context.temp_allocator)
		strings.write_string(&ab, "\n## Your Block Was Answered\n")
		if strings.trim_space(q) != "" do fmt.sbprintf(&ab, "**You asked**: %s\n", q)
		if strings.trim_space(note) != "" {
			fmt.sbprintf(&ab, "**%s answered**: %s\n", "The user" if by == "user" else "The hub" if by == "hub" else "Answer", note)
		} else if ref := jsonx.extract_string(ans, "fetch_ref", "", true, context.temp_allocator); ref == "linked-answer" {
			fmt.sbprintf(&ab, "The user answered in chat. Fetch the sealed reply with `ham-ctl task fetch %s linked-answer`.\n", task_id)
		} else {
			strings.write_string(&ab, "The block was cleared without a note; continue with what you know.\n")
		}
		answer_section = strings.to_string(ab)
	}

	// The coordinator or owner put this task on hold while it is leased: check
	// in a safe state and hand off; the hub parks the task until it is released.
	if cp, has_cp := jsonx.extract_raw_object(pack_json, "checkpoint", true, context.temp_allocator); has_cp {
		reason := bridge_taskv2_open_fenced(jsonx.extract_string(cp, "reason", "", true, context.temp_allocator))
		cb := strings.builder_make(context.temp_allocator)
		strings.write_string(&cb, "\n## Checkpoint Requested\n")
		strings.write_string(&cb, "This task was put on hold. Reach a safe stopping point, commit your work, then run `ham-ctl lease handoff --summary … --next-steps …`. The task stays parked until it is released; your lease is not revoked meanwhile. Holding a review lease? Do not post a verdict: run `ham-ctl lease handoff --summary <review progress>`; your review is re-dispatched after the release.\n")
		if strings.trim_space(reason) != "" do fmt.sbprintf(&cb, "**Reason**: %s\n", reason)
		answer_section = strings.concatenate({strings.to_string(cb), answer_section}, context.temp_allocator)
	}

	// A sandboxed run of this task was interrupted and relaunched (REQ-SBX-RES-4).
	if resumed, has_resumed := jsonx.extract_raw_object(pack_json, "resumed", true, context.temp_allocator); has_resumed {
		answer_section = strings.concatenate({bridge_taskv2_resumed_section(resumed), answer_section}, context.temp_allocator)
	}

	// Ready-made notice sections for the document (build_doc cannot see locals).
	if requirements, present := jsonx.extract_raw_object(pack_json, "requirements", true, context.temp_allocator); present {
		if jsonx.extract_bool(requirements, "unavailable", false, true) do return strings.clone("", allocator)
		rb := strings.builder_make(context.temp_allocator)
		revision := jsonx.extract_int(requirements, "revision", 1, true)
		ack := jsonx.extract_int(requirements, "acknowledged_revision", 0, true)
		fmt.sbprintf(&rb, "\n## Requirements\nCurrent revision: **%d**. Your lease acknowledged revision: **%d**.\n", revision, ack)
		if needed := jsonx.extract_bool(requirements, "acknowledgement_required", false, true); needed {
			fmt.sbprintf(&rb, "Read the current brief and changes, adjust your plan, then explicitly acknowledge with `ham-ctl lease heartbeat --lease %s --acknowledge-requirements-revision %d`. Acknowledgement means read, not completed. Submit with `--lease %s --requirements-revision %d`.\n", lease_id, revision, lease_id, revision)
		}
		if checkpoint := jsonx.extract_bool(requirements, "review_checkpoint_required", false, true); checkpoint {
			strings.write_string(&rb, "Requirements changed after submission. Do not post a verdict. Reach a safe point and run `ham-ctl lease handoff --summary <review progress>`; worker rework follows.\n")
		}
		if lease_kind == "review" {
			submitted_revision := jsonx.extract_int(requirements, "submitted_revision", 1, true)
			submitted_attempt := jsonx.extract_int(requirements, "submitted_attempt_no", attempt_no, true)
			submitted_head := jsonx.extract_string(requirements, "submitted_head", "", true, context.temp_allocator)
			fmt.sbprintf(&rb, "Submitted revision: **%d**, attempt: **%d**, head: `%s`. Review the exact submitted work against the current requirements.\n",
				submitted_revision, submitted_attempt, submitted_head)
			if jsonx.extract_bool(requirements, "review_binding_required", false, true) {
				fmt.sbprintf(&rb, "Bind the verdict to this submission with `--lease %s --requirements-revision %d --expected-attempt %d` and `--expected-head` set to the submitted head above (pass an empty string for no head).\n", lease_id, submitted_revision, submitted_attempt)
			}
			if snapshot, has_snapshot := jsonx.extract_raw_object(requirements, "submitted_requirements", true, context.temp_allocator); has_snapshot {
				fmt.sbprintf(&rb, "**Submitted requirements**:\n```json\n%s\n```\n", bridge_taskv2_decrypt_field(snapshot, context.temp_allocator))
			}
		}
		if change, has_change := jsonx.extract_raw_object(requirements, "latest_change", true, context.temp_allocator); has_change {
			reason := bridge_taskv2_open_fenced(jsonx.extract_string(change, "reason", "", true, context.temp_allocator))
			if reason != "" do fmt.sbprintf(&rb, "**Change reason**: %s\n", reason)
			before, _ := jsonx.extract_raw_object(change, "before", true, context.temp_allocator)
			after, _ := jsonx.extract_raw_object(change, "after", true, context.temp_allocator)
			fmt.sbprintf(&rb, "**Before**:\n```json\n%s\n```\n**After**:\n```json\n%s\n```\n",
				bridge_taskv2_decrypt_field(before, context.temp_allocator), bridge_taskv2_decrypt_field(after, context.temp_allocator))
		}
		if fetch := jsonx.extract_string(requirements, "change_fetch", "", true, context.temp_allocator); fetch != "" {
			fmt.sbprintf(&rb, "Full latest change/history reference: `%s`.\n", fetch)
		}
		if lease_kind == "review" {
			if fetch := jsonx.extract_string(requirements, "submitted_fetch", "", true, context.temp_allocator); fetch != "" {
				fmt.sbprintf(&rb, "Submitted requirement snapshot: `%s`.\n", fetch)
			}
		}
		answer_section = strings.concatenate({strings.to_string(rb), answer_section}, context.temp_allocator)
	}
	if gate_feedback != "" do gate_feedback = strings.concatenate({"\n## Rejected At The Gate\n", gate_feedback}, context.temp_allocator)
	if answer_section != "" do gate_feedback = strings.concatenate({answer_section, gate_feedback}, context.temp_allocator)

	prose := opened^ if opened != nil else bridge_taskv2_open_prose(task_obj, brief_obj)
	title, description, goal := prose.title, prose.description, prose.goal
	title = bridge_pty_notice_text(title, BRIDGE_TASK_MD_TITLE_MAX, context.temp_allocator)
	goal_fenced := strings.trim_space(goal) != "" && !prose.goal_sealed && bridge_vault_configured()
	description_fenced := strings.trim_space(description) != "" && !prose.description_sealed && bridge_vault_configured()
	acc_raw := jsonx.extract_string_array(brief_obj, "acceptance", true, context.temp_allocator)
	acceptance := make([dynamic]string, context.temp_allocator)
	for a in acc_raw {
		append(&acceptance, bridge_taskv2_open_fenced(a))
	}

	raw_chain_summary := jsonx.extract_string(chain_obj, "summary", jsonx.extract_string(pack_json, "chain_summary", "", true, context.temp_allocator), true, context.temp_allocator)
	chain_summary := raw_chain_summary
	if bridge_has_vault_token(raw_chain_summary) {
		kr, ready := bridge_read_vault_keyring()
		defer vault.keyring_wipe(&kr)
		chain_summary = taskseal.open_chain_summary(raw_chain_summary, &kr if ready else nil, VAULT_LOCKED_MARKER, context.temp_allocator)
	}
	// The chain summary is Hub-composed (task lists, titles) around sealed lines.
	if strings.trim_space(chain_summary) != "" && bridge_vault_configured() {
		chain_summary = bridge_sealed_fence(chain_summary, allocator = context.temp_allocator)
	}

	// Resolved inputs
	inputs := make([dynamic]Bridge_Task_Md_Input, context.temp_allocator)
	if inputs_arr, has_inputs := bridge_provider_json_extract_array(pack_json, "inputs", context.temp_allocator); has_inputs {
		objs := bridge_provider_json_top_level_objects(inputs_arr)
		defer bridge_bootstrap_free_object_slice(objs)
		for obj in objs {
			ref := jsonx.extract_string(obj, "ref", "", true, context.temp_allocator)
			resolved, _ := jsonx.extract_bool_literal(obj, "resolved", true)
			data_raw := ""
			if d_obj, has_d := jsonx.extract_raw_object(obj, "data", true, context.temp_allocator); has_d {
				data_raw = d_obj
			} else {
				data_raw = jsonx.extract_string(obj, "data", "", true, context.temp_allocator)
			}
			append(&inputs, Bridge_Task_Md_Input{
				ref      = ref,
				resolved = resolved,
				body     = bridge_taskv2_open_fenced(data_raw, inline = false),
			})
		}
	}

    // The receipt is scoped to a task attempt or parent run execution, so
    // workers never accidentally fetch the newest output of a retried source.
    if array, present := bridge_provider_json_extract_array(pack_json, "work_inputs", context.temp_allocator); present {
        objects := bridge_provider_json_top_level_objects(array)
        defer bridge_bootstrap_free_object_slice(objects)
        for object in objects {
            kind := jsonx.extract_string(object, "kind", "", true, context.temp_allocator)
            id := jsonx.extract_string(object, "id", "", true, context.temp_allocator)
            generation := jsonx.extract_int(object, "generation", 0, true)
            manifest, has_manifest := jsonx.extract_raw_object(object, "output_manifest", true, context.temp_allocator)
            append(&inputs, Bridge_Task_Md_Input{
                ref = fmt.tprintf("%s:%s generation %d", kind, id, generation),
                fetch = jsonx.extract_string(object, "fetch", "", true, context.temp_allocator),
                resolved = true, dropped = !has_manifest,
                body = bridge_taskv2_open_fenced(manifest, inline = false),
            })
        }
    }
    if stage, present := jsonx.extract_raw_object(pack_json, "workflow_stage", true, context.temp_allocator); present {
        notice := fmt.tprintf("\n## Workflow Run\nRun `%s`, execution `%d`, stage `%s` (item %d of %d). The same chain coordinator owns this run. Work only the task covered by your lease.\n",
            jsonx.extract_string(stage, "run_id", "", true, context.temp_allocator),
            jsonx.extract_int(stage, "execution_no", 0, true),
            jsonx.extract_string(stage, "stage_key", "", true, context.temp_allocator),
            jsonx.extract_int(stage, "stage_index", 0, true) + 1,
            jsonx.extract_int(stage, "stage_count", 1, true))
        gate_feedback = strings.concatenate({gate_feedback, notice}, context.temp_allocator)
    }

	deps := bridge_taskv2_parse_dependencies(pack_json)

	// Where You Are (vcs)
	vcs_head := jsonx.extract_string(where_obj, "head", "", true, context.temp_allocator)
	vcs_dirty, vcs_has_dirty := jsonx.extract_bool_literal(where_obj, "dirty", true)
	vcs_files_arr, _ := bridge_provider_json_extract_array(where_obj, "files")
	defer if vcs_files_arr != "" do delete(vcs_files_arr)

	// Previous Attempt
	has_prev := strings.has_prefix(strings.trim_space(prev_obj), "{")
	prev_attempt_no := jsonx.extract_int(prev_obj, "attempt_no", attempt_no - 1, true)
	prev_outcome := jsonx.extract_string(prev_obj, "outcome", "", true, context.temp_allocator)
	prev_note := bridge_taskv2_open_fenced(jsonx.extract_string(prev_obj, "last_heartbeat_note", jsonx.extract_string(prev_obj, "note", "", true, context.temp_allocator), true, context.temp_allocator))

	handoff_obj, _ := jsonx.extract_raw_object(prev_obj, "handoff", true, context.temp_allocator)
	handoff_summary := bridge_taskv2_open_refused(jsonx.extract_string(handoff_obj, "summary", "", true, context.temp_allocator))
	handoff_decisions := jsonx.extract_string_array(handoff_obj, "decisions", true, context.temp_allocator)
	handoff_dead_ends := jsonx.extract_string_array(handoff_obj, "dead_ends", true, context.temp_allocator)
	handoff_next_steps := jsonx.extract_string_array(handoff_obj, "next_steps", true, context.temp_allocator)
	if len(handoff_next_steps) == 0 {
		if ns := jsonx.extract_string(handoff_obj, "next_steps", "", true, context.temp_allocator); strings.trim_space(ns) != "" {
			append(&handoff_next_steps, ns)
		}
	}
	if len(handoff_dead_ends) == 0 {
		if de := jsonx.extract_string(handoff_obj, "dead_ends", "", true, context.temp_allocator); strings.trim_space(de) != "" {
			append(&handoff_dead_ends, de)
		}
	}

	for &item in handoff_decisions do item = bridge_taskv2_open_refused(item)
	for &item in handoff_dead_ends do item = bridge_taskv2_open_refused(item)
	for &item in handoff_next_steps do item = bridge_taskv2_open_refused(item)

	// Open Findings (never dropped)
	findings_lines := make([dynamic]string, context.temp_allocator)
	if findings_arr, has_f := bridge_provider_json_extract_array(pack_json, "findings", context.temp_allocator); has_f {
		f_objs := bridge_provider_json_top_level_objects(findings_arr)
		defer bridge_bootstrap_free_object_slice(f_objs)
		for f_obj in f_objs {
			f_path := bridge_taskv2_open_title(jsonx.extract_string(f_obj, "path", "", true, context.temp_allocator))
			f_line := jsonx.extract_int(f_obj, "line", 0, true)
			f_sev := bridge_pty_notice_text(jsonx.extract_string(f_obj, "severity", "major", true, context.temp_allocator), PTY_NOTICE_NAME_MAX, context.temp_allocator)
			f_txt := bridge_taskv2_open_fenced(jsonx.extract_string(f_obj, "text", jsonx.extract_string(f_obj, "message", "", true, context.temp_allocator), true, context.temp_allocator))
			if f_path != "" && f_line > 0 {
				append(&findings_lines, fmt.tprintf("- [%s] `%s:%d` — %s", f_sev, f_path, f_line, f_txt))
			} else if f_path != "" {
				append(&findings_lines, fmt.tprintf("- [%s] `%s` — %s", f_sev, f_path, f_txt))
			} else if f_txt != "" {
				append(&findings_lines, fmt.tprintf("- [%s] %s", f_sev, f_txt))
			}
		}
	}

	// When the brief has no goal, the goal line already shows the description;
	// don't repeat it under its own heading.
	if goal == description do description = ""

	// Keep optional excerpts out if the vault generation moved during pack preparation.
	current_recall := recall if prompt_recall_current(recall) else nil
	trace := recall.trace if recall != nil else Recall_Delivery_Trace{status=.Disabled}
	if recall != nil && recall.available && current_recall == nil do trace.status = .Fenced
	defer recall_delivery_log("task", trace)
	doc := Bridge_Task_Md_Doc{
		task_id = task_id, title = title, kind_label = kind_label, lease_id = lease_id,
		phase = phase,
		bridge_id = bridge_id, directory_id = directory_id, provider = provider, model = model,
		why = why, workdir = workdir, branch = branch, merge_conflict = merge_conflict, gate_feedback = gate_feedback,
		workdir_kind = workdir_kind, repo_name = repo_name, repo_dest = repo_dest,
		attempt_no = attempt_no, max_attempts = max_attempts, review_rounds = review_rounds,
		goal = goal, review_focus = review_focus, acceptance = acceptance[:],
		description = description, goal_fenced = goal_fenced, description_fenced = description_fenced,
		chain_summary = prompt_recall_dead_summary(current_recall, chain_summary),
		inputs = inputs[:],
		deps = deps[:],
		vcs_head = vcs_head, vcs_has_dirty = vcs_has_dirty, vcs_dirty = vcs_dirty, vcs_files_arr = vcs_files_arr,
		has_prev = has_prev, prev_attempt_no = prev_attempt_no, prev_outcome = prev_outcome, prev_note = prev_note,
		handoff_summary = handoff_summary,
		handoff_decisions = handoff_decisions[:], handoff_dead_ends = handoff_dead_ends[:], handoff_next_steps = handoff_next_steps[:],
		findings_lines = findings_lines[:],
	}

	rendered := bridge_taskv2_build_task_md(&doc)
	// Optional evidence may not force a core pack field out of the budget.
	if max_bytes > 0 && len(rendered) > max_bytes && len(doc.chain_summary) > len(chain_summary) {
		doc.chain_summary = chain_summary
		rendered = bridge_taskv2_build_task_md(&doc)
	}

	// Step 1 of field-safe cap: drop resolved input bodies (from last to first)
	if max_bytes > 0 && len(rendered) > max_bytes {
		for i := len(inputs) - 1; i >= 0 && len(rendered) > max_bytes; i -= 1 {
			if inputs[i].dropped do continue
			inputs[i].dropped = true
			rendered = bridge_taskv2_build_task_md(&doc)
		}
	}

	// Step 1b: drop dependency outputs (from last to first); their summaries and
	// dead ends stay, and the agent can fetch the output by ref.
	if max_bytes > 0 && len(rendered) > max_bytes {
		for i := len(deps) - 1; i >= 0 && len(rendered) > max_bytes; i -= 1 {
			if deps[i].dropped || deps[i].output == "" do continue
			deps[i].dropped = true
			rendered = bridge_taskv2_build_task_md(&doc)
		}
	}

	// Step 2 of field-safe cap: drop previous handoff summary (preserving dead_ends!)
	if max_bytes > 0 && len(rendered) > max_bytes && handoff_summary != "" {
		doc.drop_handoff_summary = true
		rendered = bridge_taskv2_build_task_md(&doc)
	}

	// Step 3 of field-safe cap: cut the task description to a head that fits,
	// keeping at least BRIDGE_TASK_MD_DESCRIPTION_MIN_HEAD bytes, with a trailer
	// pointing at the full text. The brief's goal and acceptance are never cut.
	if max_bytes > 0 && len(rendered) > max_bytes && doc.description != "" {
		trailer_len := len(bridge_taskv2_description_trailer(task_id))
		head := len(description) - (len(rendered) - max_bytes) - trailer_len
		head = max(head, min(BRIDGE_TASK_MD_DESCRIPTION_MIN_HEAD, len(description)))
		if head < len(description) {
			doc.description = bridge_taskv2_utf8_head(description, head)
			doc.description_truncated = true
			rendered = bridge_taskv2_build_task_md(&doc)
		}
	}

	prior_budget := 2_400 if max_bytes <= 0 else min(2_400, max_bytes - len(rendered))
	shown := make([dynamic]string, context.temp_allocator)
	doc.prior_work = prompt_recall_prior(current_recall, allowed_memory, prior_budget, delivered, &trace, &shown)
	// Only real excerpts count: the bootstrap marker and vault-lock strip key off them.
	if prior_bytes != nil do prior_bytes^ = len(doc.prior_work)
	attached := doc.prior_work != ""
	// REQ-CITE-2: re-renders of the same lease are deduplicated by the store.
	if attached do recall_citation_capture_shown(.Task, task_id, "", task_id,
		jsonx.extract_string(lease_obj, "holder_instance_id", "", true, context.temp_allocator), shown[:])
	if doc.prior_work == "" do doc.prior_work = prompt_recall_not_loaded(trace.status, goal if goal != "" else title, prior_budget)
	// One outcome per lease: disabled, unscoped or sealed briefs are not counted.
	if recall != nil {
		switch {
		case attached: recall_telemetry_task_outcome(lease_id, .Attached)
		case trace.status == .Ready: recall_telemetry_task_outcome(lease_id, .Empty)
		case doc.prior_work != "": recall_telemetry_task_outcome(lease_id, .Unavailable)
		}
	}
	if doc.prior_work != "" do rendered = bridge_taskv2_build_task_md(&doc)
	return strings.clone(rendered, allocator)
}

// Apply a successful relay reply. Keep the bootstrap file only for an ordinary
// next read, never for explicit --refresh or an operation that changes the lease.
bridge_taskv2_apply_lease_pack :: proc(method, params, run_dir, sent_version, response: string,
	stamp_for: proc() -> string = prompt_recall_bootstrap_stamp, skip_worktree := false) -> (code, message: string) {
	if peek, _ := jsonx.extract_bool_literal(params, "peek", true); peek do return
	ta := context.temp_allocator
	data_obj, has_data := jsonx.extract_raw_object(response, "data", true, ta)
	target := data_obj if has_data else response
	version := jsonx.extract_string(target, "pack_version", "", true, ta)
	if pack, ok := jsonx.extract_raw_object(target, "pack", true, ta); ok && strings.has_prefix(strings.trim_space(pack), "{") {
		// skip_worktree: a sandboxed caller works in its box clone (§5.4.1).
		if !skip_worktree && !bridge_taskv2_ensure_pack_worktree(pack) {
			return "task_worktree_unavailable", "Could not prepare or register the task worktree; retry lease next"
		}
		if strings.trim_space(run_dir) != "" {
			explicit_version, explicit := jsonx.extract_string_found(params, "pack_version", true, ta)
			keep_bootstrap := method == "agent.lease.next" && !(explicit && explicit_version == "")
			if !bridge_taskv2_materialize_task_md(run_dir, pack, pack_version = version, keep_bootstrap = keep_bootstrap, stamp_for = stamp_for) {
				return "task_context_unavailable", "Could not refresh TASK.md; retry lease next before acknowledging requirements"
			}
		}
	} else if sent_version != "" && version != sent_version && strings.trim_space(run_dir) != "" {
		// No pack although the version moved: require a full pack next time.
		bridge_taskv2_store_pack_version(run_dir, "")
	}
	return
}

bridge_taskv2_task_md_mutex: sync.Mutex

// Publish a complete context file; a reader never sees a partially written brief.
// pack_version is the hub's version of this pack (REQ-SCHED-39); it is stored
// beside TASK.md, and cleared when a pack arrives without one (a wake), so the
// stored version always describes the TASK.md on disk.
bridge_taskv2_materialize_task_md :: proc(run_dir, pack_json: string, max_bytes: int = BRIDGE_TASK_MD_MAX_BYTES, pack_version := "",
	keep_bootstrap := true, stamp_for: proc() -> string = prompt_recall_bootstrap_stamp) -> bool {
	clean := strings.trim_right(strings.trim_space(run_dir), "/")
	if clean == "" || !strings.has_prefix(strings.trim_space(pack_json), "{") do return false
	_ = bridge_make_directory_all(clean)
	path := strings.concatenate({clean, "/TASK.md"}, context.temp_allocator)
	version_path := strings.concatenate({clean, "/", BRIDGE_TASK_MD_VERSION_FILE}, context.temp_allocator)
	if keep_bootstrap && max_bytes == BRIDGE_TASK_MD_MAX_BYTES {
		if bridge_taskv2_keep_bootstrap_task_md(path, version_path, pack_json, pack_version, stamp_for) do return true
	}
	prose := bridge_taskv2_pack_prose(pack_json)
	selection := bridge_prompt_recall(pack_json, "", prose)
	defer prompt_recall_destroy(&selection)
	md := bridge_taskv2_render_task_md(pack_json, max_bytes, recall = &selection, opened = &prose)
	defer delete(md)
	if strings.trim_space(md) == "" do return false
	sync.mutex_guard(&bridge_taskv2_task_md_mutex)
	// Drop the old version first: a crash between the two writes then costs one
	// rebuild, never a stale TASK.md behind a matching version.
	if os.exists(version_path) do _ = os.remove(version_path)
	if !bridge_retry_atomic_write(path, transmute([]byte)md) do return false
	if strings.trim_space(pack_version) != "" do _ = bridge_retry_atomic_write(version_path, transmute([]byte)strings.trim_space(pack_version))
	return true
}

// The first ordinary lease read can return a full copy of the already-delivered
// bootstrap pack. Preserve its manifest-authorized memory citations only for an
// exact local marker match. Adopt the Hub version when it becomes available.
bridge_taskv2_keep_bootstrap_task_md :: proc(path, version_path, pack, version: string, stamp_for: proc() -> string) -> bool {
	stamp := stamp_for()
	if stamp == "" do return false
	sync.mutex_guard(&bridge_taskv2_task_md_mutex)
	if !os.exists(path) do return false
	raw, err := os.read_entire_file(version_path, context.temp_allocator)
	if err != nil || !strings.has_prefix(string(raw), PROMPT_BOOTSTRAP_MARKER_PREFIX) do return false
	marker := prompt_recall_pack_marker(pack, stamp)
	if marker == "" || marker != string(raw) || stamp_for() != stamp do return false
	if version != "" do _ = bridge_retry_atomic_write(version_path, transmute([]byte)version)
	return true
}

// BRIDGE_TASK_MD_VERSION_FILE holds the pack_version TASK.md was rendered from.
BRIDGE_TASK_MD_VERSION_FILE :: "TASK.md.version"

// bridge_taskv2_lease_run_dir: where the instance's TASK.md lives (temp).
bridge_taskv2_lease_run_dir :: proc(rec: Bridge_Local_Agent_Token_Record) -> string {
	if launch, has_launch := bridge_runtime_get_launch(rec.agent_instance_id); has_launch && strings.trim_space(launch.run_dir) != "" {
		return strings.clone(launch.run_dir, context.temp_allocator)
	}
	if strings.trim_space(rec.agent_instance_id) == "" do return ""
	dir := bridge_runtime_default_run_dir(rec.agent_instance_id)
	defer delete(dir)
	return strings.clone(dir, context.temp_allocator)
}

// bridge_taskv2_stored_pack_version: the version beside TASK.md, "" when either
// file is missing (temp).
bridge_taskv2_stored_pack_version :: proc(run_dir: string) -> string {
	clean := strings.trim_right(strings.trim_space(run_dir), "/")
	if clean == "" do return ""
	sync.mutex_guard(&bridge_taskv2_task_md_mutex)
	if !os.exists(strings.concatenate({clean, "/TASK.md"}, context.temp_allocator)) do return ""
	raw, err := os.read_entire_file(strings.concatenate({clean, "/", BRIDGE_TASK_MD_VERSION_FILE}, context.temp_allocator), context.temp_allocator)
	if err != nil || strings.has_prefix(string(raw), PROMPT_BOOTSTRAP_MARKER_PREFIX) do return ""
	return strings.trim_space(string(raw))
}

// bridge_taskv2_store_pack_version replaces (or with "" removes) the stored version.
bridge_taskv2_store_pack_version :: proc(run_dir, version: string) {
	clean := strings.trim_right(strings.trim_space(run_dir), "/")
	if clean == "" do return
	sync.mutex_guard(&bridge_taskv2_task_md_mutex)
	path := strings.concatenate({clean, "/", BRIDGE_TASK_MD_VERSION_FILE}, context.temp_allocator)
	if strings.trim_space(version) == "" {
		if os.exists(path) do _ = os.remove(path)
		return
	}
	_ = bridge_retry_atomic_write(path, transmute([]byte)strings.trim_space(version))
}

// bridge_taskv2_inject_pack_version adds the stored pack_version to a non-peek
// `lease next` unless the caller already sent one (`ham-ctl lease next
// --refresh` sends ""). Returns params (the same string when unchanged, else an
// owned one, injected=true) and the version sent.
bridge_taskv2_inject_pack_version :: proc(params, run_dir: string) -> (out: string, sent: string, injected: bool) {
	if peek, _ := jsonx.extract_bool_literal(params, "peek", true); peek do return params, "", false
	if v, has := jsonx.extract_string_found(params, "pack_version", true, context.temp_allocator); has do return params, v, false
	version := bridge_taskv2_stored_pack_version(run_dir)
	if version == "" do return params, "", false
	quoted := bridge_local_json_escaped(version)
	defer delete(quoted)
	raw := strings.concatenate({"\"", quoted, "\""}, context.temp_allocator)
	return bridge_taskv2_params_inject(params, "pack_version", raw), version, true
}

// bridge_taskv2_worktree_add_detached creates an ephemeral detached git worktree at `rev`
// (`git -C <repo> worktree add --detach <wt_path> <rev>`) for independent re-verification.
bridge_taskv2_worktree_add_detached :: proc(repo_dir, wt_path, rev: string) -> bool {
	if strings.trim_space(repo_dir) == "" || strings.trim_space(wt_path) == "" || strings.trim_space(rev) == "" do return false
	out, ok := vcs_run([]string{"git", "-C", repo_dir, "worktree", "add", "--detach", wt_path, rev})
	defer if len(out) > 0 do delete(out)
	return ok
}

// bridge_taskv2_worktree_remove_force removes an ephemeral detached git worktree
// (`git -C <repo> worktree remove --force <wt_path>`).
bridge_taskv2_worktree_remove_force :: proc(repo_dir, wt_path: string) -> bool {
	if strings.trim_space(repo_dir) == "" || strings.trim_space(wt_path) == "" do return false
	out, ok := vcs_run([]string{"git", "-C", repo_dir, "worktree", "remove", "--force", wt_path})
	defer if len(out) > 0 do delete(out)
	_ = os.remove_all(wt_path)
	return ok
}

// ---- per-task worktrees (hub: lease.odin task_worktree, merge.odin) --------
//
// A task placed in a git directory works on branch `heimdall/<task_id>` in
// `<repo>/.heimdall/worktrees/<task_id>`. The hub names both in the pack's
// placement; the bridge creates the checkout when it materializes TASK.md on
// `lease.next` and merges it back on the hub's `taskv2_merge_worktree`.

// bridge_taskv2_is_checkout_root reports whether `dir` is the top level of a
// git checkout (a worktree dir that is merely a subdirectory of the main
// checkout does not count).
bridge_taskv2_is_checkout_root :: proc(dir: string) -> bool {
	if strings.trim_space(dir) == "" do return false
	path, ok := bridge_os_real_path(dir)
	return ok && path == bridge_taskv2_git_toplevel(dir)
}

// bridge_taskv2_exclude_worktrees keeps `.heimdall/` out of the main checkout's
// status (worktrees live inside the repository directory).
bridge_taskv2_exclude_worktrees :: proc(repo: string) {
	out, ok := vcs_run([]string{"git", "-C", repo, "rev-parse", "--git-path", "info/exclude"})
	defer if len(out) > 0 do delete(out)
	if !ok do return
	path := strings.trim_space(out)
	if path == "" do return
	if !strings.has_prefix(path, "/") do path = fmt.tprintf("%s/%s", strings.trim_right(repo, "/"), path)
	existing, _ := os.read_entire_file(path, context.temp_allocator)
	for line in strings.split_lines(string(existing), context.temp_allocator) {
		if strings.trim_space(line) == ".heimdall/" || strings.trim_space(line) == ".heimdall" do return
	}
	_ = bridge_make_directory_all(path[:strings.last_index_byte(path, '/')])
	body := string(existing)
	if body != "" && !strings.has_suffix(body, "\n") do body = strings.concatenate({body, "\n"}, context.temp_allocator)
	body = strings.concatenate({body, ".heimdall/\n"}, context.temp_allocator)
	_ = os.write_entire_file(path, transmute([]byte)body)
}

bridge_taskv2_branch_exists :: proc(repo, branch: string) -> bool {
	out, ok := vcs_run([]string{"git", "-C", repo, "rev-parse", "--verify", "--quiet", strings.concatenate({"refs/heads/", branch}, context.temp_allocator)})
	defer if len(out) > 0 do delete(out)
	return ok
}

// bridge_taskv2_ensure_task_worktree makes `workdir` a checkout of `branch`,
// creating the branch from the destination the first time. Idempotent: an
// existing checkout (a retry, a review lease, a changes-requested round) is
// left as is, so the task's work carries across attempts.
bridge_taskv2_ensure_task_worktree :: proc(repo, workdir, branch: string, destination := "", recorded_base := "") -> bool {
	if strings.trim_space(repo) == "" || strings.trim_space(workdir) == "" || strings.trim_space(branch) == "" do return false
	if bridge_taskv2_is_checkout_root(workdir) do return true
	bridge_taskv2_exclude_worktrees(repo)
	if prune, pok := vcs_run([]string{"git", "-C", repo, "worktree", "prune"}); pok || len(prune) > 0 do delete(prune)
	if slash := strings.last_index_byte(strings.trim_right(workdir, "/"), '/'); slash > 0 do _ = bridge_make_directory_all(workdir[:slash])
	args: []string
	if bridge_taskv2_branch_exists(repo, branch) {
		args = []string{"git", "-C", repo, "worktree", "add", workdir, branch}
	} else {
		base := recorded_base
		if base=="" do base=taskv2_select_work_base(WD_Git{run=wd_git_process}, repo, destination).sha
		if base == "" {
			fmt.eprintfln("taskv2: no usable destination base for worktree %s", workdir)
			return false
		}
		args = []string{"git", "-C", repo, "worktree", "add", "-b", branch, workdir, base}
	}
	out, errs, ok := vcs_run_capture(args)
	defer if len(out) > 0 do delete(out)
	defer if len(errs) > 0 do delete(errs)
	if !ok do fmt.eprintfln("taskv2: worktree add %s failed: %s", workdir, strings.trim_space(errs))
	return ok
}

// bridge_taskv2_workdir_kind names what the placement's Workdir is, and gives
// a task with neither a repo nor a folder its scratch folder (see
// delivery_scratch_path). Pure apart from reading HEIMDALL_DELIVERY_HOME.
bridge_taskv2_workdir_kind :: proc(place, task_id: string, workdir: ^string) -> (kind, repo_name, repo_dest: string) {
	if repo, is_repo := jsonx.extract_raw_object(place, "repo", true, context.temp_allocator); is_repo {
		return "repo", jsonx.extract_string(repo, "name", "", true, context.temp_allocator), jsonx.extract_string(repo, "dest", "", true, context.temp_allocator)
	}
	if workdir^ != "" do return "", "", ""
	if folder := jsonx.extract_string(place, "directory_path", "", true, context.temp_allocator); folder != "" {
		workdir^ = folder
		return "folder", "", ""
	}
	if scratch := delivery_scratch_path(delivery_home(), task_id); scratch != "" {
		workdir^ = scratch
		return "scratch", "", ""
	}
	return "", "", ""
}

// bridge_taskv2_ensure_pack_worktree creates the checkout a lease pack names
// (placement.workdir/branch in placement.directory_path). No-op for packs
// without a workdir.
bridge_taskv2_ensure_pack_worktree :: proc(pack_json: string) -> bool {
	place, has := jsonx.extract_raw_object(pack_json, "placement", true, context.temp_allocator)
	if !has {
		if lease_obj, lok := jsonx.extract_raw_object(pack_json, "lease", true, context.temp_allocator); lok {
			place, has = jsonx.extract_raw_object(lease_obj, "placement", true, context.temp_allocator)
		}
	}
	if !has do return true
	if _, is_repo := jsonx.extract_raw_object(place, "repo", true, context.temp_allocator); is_repo {
		return delivery_ensure_from_placement(place, jsonx.extract_string(pack_json, "task_id", "", true, context.temp_allocator))
	}
	repo := jsonx.extract_string(place, "directory_path", "", true, context.temp_allocator)
	workdir := jsonx.extract_string(place, "workdir", "", true, context.temp_allocator)
	branch := jsonx.extract_string(place, "branch", "", true, context.temp_allocator)
	if workdir == "" && repo == "" {
		// No repo and no folder: the scratch folder TASK.md names.
		if scratch := delivery_scratch_path(delivery_home(), jsonx.extract_string(pack_json, "task_id", "", true, context.temp_allocator)); scratch != "" {
			_ = bridge_make_directory_all(scratch)
		}
		return true
	}
	if workdir == "" do return true
	if repo == "" || branch == "" do return false
	destination := jsonx.extract_string(place, "destination_ref", "", true, context.temp_allocator)
	directory := jsonx.extract_string(place, "directory_id", "", true, context.temp_allocator)
	task := jsonx.extract_string(pack_json, "task_id", "", true, context.temp_allocator)
	return bridge_taskv2_ensure_task_worktree(repo,workdir,branch,destination)
}

Bridge_Taskv2_Merge_Result :: struct {
	ok:       bool,
	conflict: bool,
	detail:   string,
	head:     string,
	mode:     string, // "fast-forward" | "merge" | "none" | "already" (repo task: already in the destination)
	files:    [dynamic]string,
	landed_via: string, // mode "already": "ancestry" | "patch"
	worktree_gone: bool, // repo merge: no worktree has the task branch checked out
}

// bridge_taskv2_git_identity_args supplies a committer identity for the merge
// commit when the repository has none configured (bridge services often run
// without a global git identity).
bridge_taskv2_git_identity_args :: proc(repo: string) -> []string {
	out, ok := vcs_run([]string{"git", "-C", repo, "config", "user.email"})
	defer if len(out) > 0 do delete(out)
	if ok && strings.trim_space(out) != "" do return nil
	args := make([]string, 4, context.temp_allocator)
	args[0], args[1], args[2], args[3] = "-c", "user.name=Heimdall", "-c", "user.email=heimdall@localhost"
	return args
}

// bridge_taskv2_merge_task_worktree merges `branch` into the branch checked
// out in `repo`, then removes the worktree and the branch. Uncommitted work
// left in the worktree is committed first so nothing is lost. Any merge
// failure (conflict, dirty main checkout) aborts the merge and keeps the
// worktree and branch: the hub blocks the task on a human.
bridge_taskv2_merge_task_worktree :: proc(repo, workdir, branch, task_id: string) -> Bridge_Taskv2_Merge_Result {
	r := Bridge_Taskv2_Merge_Result{files = make([dynamic]string, context.temp_allocator)}
	if strings.trim_space(repo) == "" || strings.trim_space(branch) == "" {
		r.detail = "missing repo or branch"
		return r
	}
	ident := bridge_taskv2_git_identity_args(repo)
	if bridge_taskv2_is_checkout_root(workdir) {
		if dirty, dok := bridge_taskv2_git_dirty(workdir); dok && dirty {
			add, _ := vcs_run([]string{"git", "-C", workdir, "add", "-A"})
			if len(add) > 0 do delete(add)
			commit_args := make([dynamic]string, context.temp_allocator)
			append(&commit_args, "git", "-C", workdir)
			for a in ident do append(&commit_args, a)
			append(&commit_args, "commit", "-m", fmt.tprintf("heimdall: uncommitted work left in %s", task_id))
			c, _ := vcs_run(commit_args[:])
			if len(c) > 0 do delete(c)
		}
	}
	if !bridge_taskv2_branch_exists(repo, branch) {
		r.ok = true
		r.mode = "none"
		r.detail = "branch not found; nothing to merge"
		return r
	}
	before, _ := bridge_taskv2_git_head(repo)
	defer if before != "" do delete(before)
	tip_out, _ := vcs_run([]string{"git", "-C", repo, "rev-parse", "--verify", branch})
	defer if len(tip_out) > 0 do delete(tip_out)
	tip := strings.trim_space(tip_out)

	merge_args := make([dynamic]string, context.temp_allocator)
	append(&merge_args, "git", "-C", repo)
	for a in ident do append(&merge_args, a)
	append(&merge_args, "merge", "--no-edit", "-m", fmt.tprintf("Merge %s (%s)", branch, task_id), branch)
	mout, merr, mok := vcs_run_capture(merge_args[:])
	defer if len(mout) > 0 do delete(mout)
	defer if len(merr) > 0 do delete(merr)
	if !mok {
		r.conflict = true
		if u, uok := vcs_run([]string{"git", "-C", repo, "diff", "--name-only", "--diff-filter=U"}); uok {
			for line in strings.split_lines(u, context.temp_allocator) {
				if f := strings.trim_space(line); f != "" do append(&r.files, strings.clone(f, context.temp_allocator))
			}
			delete(u)
		}
		ab, _ := vcs_run([]string{"git", "-C", repo, "merge", "--abort"})
		if len(ab) > 0 do delete(ab)
		detail := strings.trim_space(merr) if strings.trim_space(merr) != "" else strings.trim_space(mout)
		if len(detail) > VCS_ERROR_DETAIL_MAX do detail = detail[len(detail) - VCS_ERROR_DETAIL_MAX:]
		r.detail = strings.clone(detail, context.temp_allocator)
		return r
	}
	r.ok = true
	if after, aok := bridge_taskv2_git_head(repo); aok {
		r.head = strings.clone(after, context.temp_allocator)
		delete(after)
	}
	switch {
	case r.head == before: r.mode = "none"
	case r.head == tip:    r.mode = "fast-forward"
	case:                  r.mode = "merge"
	}
	if bridge_taskv2_is_checkout_root(workdir) do _ = bridge_taskv2_worktree_remove_force(repo, workdir)
	del, _ := vcs_run([]string{"git", "-C", repo, "branch", "-D", branch})
	if len(del) > 0 do delete(del)
	return r
}

bridge_taskv2_merge_result_json :: proc(command_id: string, r: Bridge_Taskv2_Merge_Result) -> string {
	b := strings.builder_make()
	strings.write_string(&b, "{\"type\":\"taskv2_merge_worktree_result\",\"command_id\":\"")
	bridge_local_write_json_string(&b, command_id)
	fmt.sbprintf(&b, "\",\"ok\":%v,\"conflict\":%v,\"detail\":\"", r.ok, r.conflict)
	bridge_local_write_json_string(&b, r.detail)
	strings.write_string(&b, "\",\"head\":\"")
	bridge_local_write_json_string(&b, r.head)
	strings.write_string(&b, "\",\"mode\":\"")
	bridge_local_write_json_string(&b, r.mode)
	if r.landed_via != "" {
		strings.write_string(&b, "\",\"landed_via\":\"")
		bridge_local_write_json_string(&b, r.landed_via)
	}
	strings.write_byte(&b, '"')
	if r.worktree_gone do strings.write_string(&b, ",\"worktree_gone\":true")
	strings.write_string(&b, ",\"files\":[")
	for f, i in r.files {
		if i > 0 do strings.write_byte(&b, ',')
		strings.write_byte(&b, '"')
		bridge_local_write_json_string(&b, f)
		strings.write_byte(&b, '"')
	}
	strings.write_string(&b, "]}")
	return strings.to_string(b)
}

// bridge_taskv2_handle_command serves the hub's task-system commands on the
// runtime WS. Returns false for any other type.
bridge_taskv2_handle_command :: proc(conn: ^ws.Connection, type, text: string) -> bool {
	if type != "taskv2_merge_worktree" do return false
	command_id := jsonx.extract_string(text, "command_id", "", true, context.temp_allocator)
	if cached, ok := bridge_runtime_cached_command(command_id); ok {
		_ = bridge_hub_send(conn, cached)
		return true
	}
	if jsonx.extract_string(text, "repo_id", "", true, context.temp_allocator) != "" {
		return delivery_merge_command(conn, command_id, text)
	}
    // Hub uses one stable command identity per task attempt. Keep the settled
    // result on disk as well as in the bounded runtime cache: a delayed replay
    // must never re-run a previously conflicted branch after the run retries.
    repo := jsonx.extract_string(text, "repo", "", true, context.temp_allocator)
    if command_id == "" || strings.contains(command_id, "/") || strings.contains(command_id, "\\") || strings.contains(command_id, "..") {
     out := bridge_taskv2_merge_result_json(command_id, Bridge_Taskv2_Merge_Result{detail = "invalid merge command identity"})
     defer delete(out)
     _ = bridge_hub_send(conn, out)
     return true
    }
    receipt_dir := fmt.tprintf("%s/.heimdall/merge-results", strings.trim_right(repo, "/"))
    receipt_path := fmt.tprintf("%s/%s.json", receipt_dir, command_id)
    if stored, err := os.read_entire_file(receipt_path, context.temp_allocator); err == nil {
     _ = bridge_hub_send(conn, string(stored))
     return true
    }
	r := bridge_taskv2_merge_task_worktree(
		jsonx.extract_string(text, "repo", "", true, context.temp_allocator),
		jsonx.extract_string(text, "workdir", "", true, context.temp_allocator),
		jsonx.extract_string(text, "branch", "", true, context.temp_allocator),
		jsonx.extract_string(text, "task_id", "", true, context.temp_allocator),
	)
	out := bridge_taskv2_merge_result_json(command_id, r)
	defer delete(out)
    // Do not acknowledge a settled merge until duplicate suppression is durable.
    _ = bridge_make_directory_all(receipt_dir)
    if err := os.write_entire_file(receipt_path, transmute([]byte)out); err != nil {
     failure := bridge_taskv2_merge_result_json(command_id, Bridge_Taskv2_Merge_Result{detail = "merge outcome could not be persisted; settle before retry"})
     defer delete(failure)
     _ = bridge_hub_send(conn, failure)
     return true
    }
	bridge_runtime_cache_command(command_id, out)
	_ = bridge_hub_send(conn, out)
	return true
}


// An assignment made on behalf of another instance must never replace the
// authenticated caller's TASK.md.
bridge_taskv2_claim_is_local :: proc(params, caller_instance_id: string) -> bool {
    target := jsonx.extract_string(params, "instance_id", "", true, context.temp_allocator)
    return target == "" || target == caller_instance_id
}

// bridge_taskv2_conflict_summary turns Git's merge output into one line:
// "conflicts in a.txt, b.txt", else its first meaningful line. Pure.
bridge_taskv2_conflict_summary :: proc(detail: string) -> string {
	files := make([dynamic]string, context.temp_allocator)
	first := ""
	text := detail
	MARK :: "Merge conflict in "
	for line in strings.split_lines_iterator(&text) {
		l := strings.trim_space(line)
		for prefix in ([]string{"conflict:", "CONFLICT"}) do if strings.has_prefix(l, prefix) && first == "" && !strings.contains(l, MARK) do first = l
		if i := strings.index(l, MARK); i >= 0 {
			append(&files, l[i + len(MARK):])
		} else if first == "" && l != "" && !strings.has_prefix(l, "Auto-merging") && !strings.has_prefix(l, "Automatic merge failed") {
			first = l
		}
	}
	if len(files) > 0 do return strings.concatenate({"conflicts in ", strings.join(files[:], ", ", context.temp_allocator)}, context.temp_allocator)
	first = strings.trim_suffix(first, ".")
	return first if first != "" else "the merge did not apply cleanly"
}
