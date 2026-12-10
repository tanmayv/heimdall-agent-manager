package taskv2

import "core:encoding/json"
import "core:fmt"
import "core:strings"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import jsonx "odin_test:lib/jsonx"

// delivery_record_submit writes the task's delivery row from an accepted
// submit's vcs facet, inside the submit's unit of work. Tasks without a repo
// have no row; the repository makes that a no-op.
delivery_record_submit :: proc(svc: ^Service, u: ^Uow, task: domain.Task, bridge, vcs: string) -> domain.Domain_Error {
	repo := svc.delivery_records
	if repo == nil || repo.record_submit == nil || vcs == "" do return {}
	facts, ok := delivery_submit_facts(vcs)
	if !ok do return {}
	facts.owner, facts.task, facts.bridge = string(task.owner_user_id), string(task.task_id), bridge
	facts.attempt, facts.at = i64(task.attempt_no), now_ms(svc.clock)
	if err := repo.record_submit(repo.ctx, facts); err.code != .None do return err
	effect_publish_delivery(u, task)
	return {}
}

// effect_publish_delivery announces a delivery row write after commit:
// task/delivery_changed, so the UI refetches that task's delivery only.
effect_publish_delivery :: proc(u: ^Uow, task: domain.Task) {
	if u == nil do return
	append(&u.effects.publishes, Publish_Effect{owner = string(task.owner_user_id), resource = "task", resource_id = string(task.task_id), change = "delivery_changed", chain_id = string(task.chain_id)})
}

// delivery_submit_facts parses the bridge's vcs facet. Pure.
delivery_submit_facts :: proc(vcs: string) -> (domain.Delivery_Submit_Facts, bool) {
	Facet_File :: struct { path, status: string, add, del: i64 }
	Facet_Commits :: struct { base_sha, state: string, commits: []string }
	Facet :: struct {
		head, branch, workdir, clone_path: string,
		dirty: bool,
		pushed: Maybe(bool),
		files: []Facet_File,
		submitted_commits: Maybe(Facet_Commits),
	}
	f: Facet
	if json.unmarshal_string(vcs, &f, allocator = context.temp_allocator) != nil do return {}, false
	if !work_checkpoint_oid(f.head) do return {}, false
	out := domain.Delivery_Submit_Facts{head = f.head, branch = f.branch, dirty = f.dirty}
	out.worktree_path = f.clone_path if f.clone_path != "" else f.workdir
	if pushed, known := f.pushed.?; known do out.pushed, out.pushed_known = pushed, true
	// A file both committed and still modified is listed twice; count it once.
	seen := make(map[string]bool, len(f.files), context.temp_allocator)
	for file in f.files {
		if !(file.path in seen) do out.files_n += 1
		seen[file.path] = true
		out.adds += max(file.add, 0)
		out.dels += max(file.del, 0)
	}
	if c, has := f.submitted_commits.?; has {
		if work_checkpoint_oid(c.base_sha) do out.base = c.base_sha
		if c.state == "complete" do out.commits_n = i64(len(c.commits))
	}
	return out, true
}

// delivery_task_repo returns the task's repo, if it has one.
// delivery_task_head is the task's submitted head ("" before a submit).
delivery_task_head :: proc(svc: ^Service, task: domain.Task) -> string {
	repo := svc.delivery_records
	if repo == nil || repo.task_delivery == nil do return ""
	row, found, err := repo.task_delivery(repo.ctx, string(task.owner_user_id), string(task.task_id))
	if !found || err.code != .None do return ""
	return row.head_sha
}

delivery_task_repo :: proc(svc: ^Service, task: domain.Task) -> (domain.Task_Repo_Info, bool) {
	repo := svc.delivery_records
	if repo == nil || repo.task_repo == nil do return {}, false
	info, found, err := repo.task_repo(repo.ctx, string(task.owner_user_id), string(task.task_id))
	return info, found && err.code == .None
}

// delivery_repo_placement_json is the pack's placement.repo object. Pure.
// The task branch is fixed (heimdall/<task>); the bridge picks the paths.
delivery_repo_placement_json :: proc(info: domain.Task_Repo_Info, task_id: string) -> string {
	o := json_begin()
	json_str(&o, "repo_id", info.repo_id)
	json_str(&o, "name", info.name)
	json_str(&o, "vcs", info.vcs)
	json_str(&o, "remote_url", info.remote_url)
	json_str(&o, "clone_url", info.clone_url)
	json_str(&o, "dest", info.dest)
	json_str(&o, "branch", strings.concatenate({TASK_BRANCH_PREFIX, task_id}, context.temp_allocator))
	return json_end(&o)
}

// delivery_record_merge records the outcome of the hub's own merge on the
// task's delivery row, in the merge's unit of work.
delivery_record_merge :: proc(svc: ^Service, u: ^Uow, task: domain.Task, outcome: Merge_Outcome, head, detail: string, landed_via := "", bridge_id := "", worktree_gone := false) -> domain.Domain_Error {
	repo := svc.delivery_records
	if repo == nil || repo.record_merge == nil do return {}
	kind := "failed"
	note := strings.concatenate({"merge failed: ", detail}, context.temp_allocator)
	switch outcome {
	case .Merged:
		kind, note = "merged", ""
		// Already in the destination before the merge ran (merged or
		// cherry-picked by hand): no merge commit was made.
		if landed_via == "ancestry" || landed_via == "patch" || landed_via == "pr" do kind = strings.concatenate({"landed_", landed_via}, context.temp_allocator)
	case .Conflict: kind, note = "conflict", strings.concatenate({"conflict: ", detail}, context.temp_allocator)
	case .Failed:
	}
	if len(note) > 500 do note = note[:500]
	if err := repo.record_merge(repo.ctx, string(task.owner_user_id), string(task.task_id), bridge_id, kind, head, note, now_ms(svc.clock), worktree_gone); err.code != .None do return err
	effect_publish_delivery(u, task)
	return {}
}

// delivery_task_row is the task's delivery row (with its PR), if it has one.
delivery_task_row :: proc(svc: ^Service, task: domain.Task) -> (domain.Task_Delivery, bool) {
	repo := svc.delivery_records
	if repo == nil || repo.task_delivery == nil do return {}, false
	row, found, err := repo.task_delivery(repo.ctx, string(task.owner_user_id), string(task.task_id))
	return row, found && err.code == .None
}

// delivery_task_open_pr: the task's work is in an open (or draft) PR, so the
// PR lands it, not the hub's own merge.
delivery_task_open_pr :: proc(svc: ^Service, task: domain.Task) -> bool {
	row, found := delivery_task_row(svc, task)
	if !found do return false
	ref, has := row.pr.?
	return has && (ref.state == "open" || ref.state == "draft")
}

// delivery_closed_pr_note is what a held task says. Pure.
delivery_closed_pr_note :: proc(ref: domain.Task_PR_Ref) -> string {
	name := fmt.tprintf("PR #%d", ref.number) if ref.number > 0 else "Its PR"
	return fmt.tprintf("%s was closed without merging, so nothing was merged. Retry merge to merge it with the hub, or reopen the PR.", name)
}

// delivery_hold_closed_pr: the task's work was in a PR that was closed
// without merging (and no open or merged PR carries it), so the hub's merge
// does not run on its own. The row says why and needs attention; Retry merge
// (recheck) merges it anyway. Returns whether the task is held.
delivery_hold_closed_pr :: proc(svc: ^Service, u: ^Uow, task: domain.Task) -> bool {
	row, found := delivery_task_row(svc, task)
	if !found do return false
	ref, has := row.pr.?
	if !has || ref.state != "closed" || row.state == "landed" || row.state == "no_changes" do return false
	note := delivery_closed_pr_note(ref)
	if row.state == "attention" && row.note == note do return true
	repo := svc.delivery_records
	if repo == nil || repo.record_merge == nil do return true
	if err := repo.record_merge(repo.ctx, string(task.owner_user_id), string(task.task_id), "", "held", "", note, now_ms(svc.clock)); err.code == .None {
		effect_publish_delivery(u, task)
	}
	return true
}

// delivery_landed_by_pr: a merged PR already landed the task's work.
delivery_landed_by_pr :: proc(svc: ^Service, task: domain.Task) -> (domain.Task_Delivery, bool) {
	row, found := delivery_task_row(svc, task)
	return row, found && row.state == "landed" && row.landed_via == "pr"
}

// delivery_prs_changed runs after a PR was added, changed or lost tasks. For
// each done task whose merge is still pending: a merged PR that landed it
// records the merge (its dependents may go on); a task no longer in an open
// PR goes back to the hub's own merge. Tasks in an open PR keep waiting.
delivery_prs_changed :: proc(svc: ^Service, owner: string, task_ids: []string) -> domain.Domain_Error {
	if svc == nil || svc.uow_factory == nil || svc.repo == nil do return {}
	for id in task_ids {
		u, ok, err := begin_uow(svc)
		if !ok do return err
		task, found, _ := iface.taskchain_get_task(svc.repo, domain.Task_ID(id))
		if !found || string(task.owner_user_id) != owner || task.state != .Done { _, _ = end_uow(svc, &u, false); continue }
		evs, eerr := iface.taskchain_list_events_by_task(svc.repo, task.task_id, task.owner_user_id)
		if eerr.code != .None || !merge_pending(evs) || !workflow_merge_allowed(svc, task) { _, _ = end_uow(svc, &u, false); continue }
		if row, landed := delivery_landed_by_pr(svc, task); landed {
			p := json_begin()
			json_str(&p, "branch", row.branch)
			json_str(&p, "into", row.dest_ref)
			json_str(&p, "head", row.landed_sha)
			json_str(&p, "mode", "pr")
			if ref, has := row.pr.?; has do json_str(&p, "detail", ref.url)
			saved, _, rok, _ := record_event(svc, &u, task, hub_actor(), EV_MERGED, json_end(&p))
			if rok do rok, _ = after_chain_change(svc, &u, saved.chain_id, saved.owner_user_id, .Task_Updated)
			_, _ = end_uow(svc, &u, rok)
			continue
		}
		if !delivery_task_open_pr(svc, task) {
			effect_merge_worktree(svc, &u, task, evs)
			_, _ = end_uow(svc, &u, true)
			continue
		}
		_, _ = end_uow(svc, &u, false)
	}
	return {}
}

// delivery_clone_hint is where the machine last held the repo: the clone it
// reported (machine_repos), else the chain's folder on that machine.
delivery_clone_hint :: proc(svc: ^Service, task: domain.Task, repo_id, bridge_id: string) -> string {
	if repo := svc.delivery_records; repo != nil && repo.list_machine_repos != nil {
		if rows, err := repo.list_machine_repos(repo.ctx, string(task.owner_user_id), repo_id); err.code == .None {
			for r in rows do if r.bridge_id == bridge_id && r.path != "" do return r.path
		}
	}
	if svc.repo == nil do return ""
	dirs, derr := iface.taskchain_list_directories_by_chain(svc.repo, task.chain_id, task.owner_user_id)
	if derr.code != .None do return ""
	for d in dirs do if d.bridge_id == bridge_id do return strings.trim_right(strings.trim_space(d.path), "/")
	return ""
}

// delivery_known_head is the task's work as the hub recorded it: the head of
// its submission, else the head its last merge reported ("" when neither).
// Machine queries use it when the task's branch is gone (R4-1).
delivery_known_head :: proc(svc: ^Service, owner, task_id: string) -> string {
	if svc == nil || svc.repo == nil do return ""
	task, found, _ := iface.taskchain_get_task(svc.repo, domain.Task_ID(task_id))
	if !found || string(task.owner_user_id) != owner do return ""
	evs, err := iface.taskchain_list_events_by_task(svc.repo, task.task_id, task.owner_user_id)
	if err.code != .None do return ""
	if head := requirements_submission(evs, task.attempt_no).head; head != "" do return head
	#reverse for ev in evs {
		if ev.kind != EV_MERGED do continue
		if head := jsonx.extract_string(ev.payload_json, "head", "", true, context.temp_allocator); head != "" do return head
	}
	return ""
}

// delivery_repo_moved tells the worker of an in-progress task that its repo
// changed: its next `lease next` places it in a worktree of the new repo.
// The old worktree and branch stay on its machine; nothing is carried over.
// No worker holding the task (or a task not in progress): nothing to say.
delivery_repo_moved :: proc(svc: ^Service, owner, task_id, from_name, to_name: string) -> domain.Domain_Error {
	if svc == nil || svc.uow_factory == nil || svc.repo == nil do return {}
	u, ok, err := begin_uow(svc)
	if !ok do return err
	task, found, _ := iface.taskchain_get_task(svc.repo, domain.Task_ID(task_id))
	if !found || string(task.owner_user_id) != owner || task.state != .In_Progress {
		_, _ = end_uow(svc, &u, false)
		return {}
	}
	leases, lerr := iface.taskchain_list_leases_by_task(svc.repo, task.task_id)
	if lerr.code != .None {
		_, _ = end_uow(svc, &u, false)
		return lerr
	}
	to := to_name if to_name != "" else "no repo"
	from := from_name if from_name != "" else "no repo"
	line := fmt.tprintf("[taskv2] repo changed: task %s now delivers to %s (was %s). Run ham-ctl lease next and read TASK.md: continue in the new Workdir; commits in the old worktree stay there and are not carried over.", task.task_id, to, from)
	for lease in leases {
		if lease.kind != domain.LEASE_KIND_WORK || lease.phase == domain.LEASE_PHASE_WAITING do continue
		effect_nudge_instance(&u, lease.holder_instance_id, lease.bridge_id, line)
	}
	_, cerr := end_uow(svc, &u, true)
	return cerr
}
