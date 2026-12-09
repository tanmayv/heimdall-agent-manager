package taskv2

import "core:encoding/json"
import domain "odin_test:hub/domain"

// delivery_record_submit writes the task's delivery row from an accepted
// submit's vcs facet, inside the submit's unit of work. Tasks without a repo
// have no row; the repository makes that a no-op.
delivery_record_submit :: proc(svc: ^Service, task: domain.Task, bridge, vcs: string) -> domain.Domain_Error {
	repo := svc.delivery_records
	if repo == nil || repo.record_submit == nil || vcs == "" do return {}
	facts, ok := delivery_submit_facts(vcs)
	if !ok do return {}
	facts.owner, facts.task, facts.bridge = string(task.owner_user_id), string(task.task_id), bridge
	facts.attempt, facts.at = i64(task.attempt_no), now_ms(svc.clock)
	return repo.record_submit(repo.ctx, facts)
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
