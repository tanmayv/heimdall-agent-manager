package sqlite

import "core:slice"
import "core:strings"
import domain "odin_test:hub/domain"
import libvcs "odin_test:lib/vcs"
import iface "odin_test:hub/repository/iface"

// Delivery records: repos, a task's repo and destination, and the one
// task_delivery row per task with a repo. Every statement is owner-scoped.

new_delivery_records_repository :: proc(conn: ^Conn) -> iface.Delivery_Records_Repository {
	return {ctx=conn, create_repo=dr_create_repo, list_repos=dr_list_repos, link_project=dr_link_project,
		set_task_repo=dr_set_task_repo, task_delivery=dr_task_delivery, chain_delivery=dr_chain_delivery,
		record_submit=dr_record_submit, task_repo=dr_task_repo, record_worktree=dr_record_worktree, record_merge=dr_record_merge,
		record_refresh=dr_record_refresh, record_machine_repo=dr_record_machine_repo, list_machine_repos=dr_list_machine_repos,
		forget_machine_repo=dr_forget_machine_repo, add_pr=dr_add_pr, list_prs=dr_list_prs, pr_chains=dr_pr_chains, update_pr=dr_update_pr,
		remove_pr=dr_remove_pr, link_pr_task=dr_link_pr_task, unlink_pr_task=dr_unlink_pr_task,
		update_repo=dr_update_repo, unlink_project=dr_unlink_project, remove_repo=dr_remove_repo,
		chains_delivery_counts=dr_chains_delivery_counts, adopt_folder=dr_adopt_folder}
}

@(private="file")
dr_missing :: proc(what: string) -> domain.Domain_Error {
	return domain.domain_error(.Not_Found, what)
}

// dr_exists runs a SELECT 1 query and reports whether it returned a row.
@(private="file")
dr_exists :: proc(conn: ^Conn, sql: cstring, args: ..WD_Arg) -> (bool, domain.Domain_Error) {
	stmt, err := wd_prepare(conn, sql, args)
	if err.code != .None do return false, err
	defer sqlite3_finalize(stmt)
	rc := sqlite3_step(stmt)
	if rc == SQLITE_ROW do return true, {}
	if rc == SQLITE_DONE do return false, {}
	return false, wd_error("could not read delivery records")
}

@(private="file")
DR_REPO_COLUMNS :: `r.repo_id, r.name, r.vcs, r.remote_url_norm, r.default_branch, r.created_at, r.updated_at,
coalesce((SELECT group_concat(pr.project_id, ',') FROM project_repos pr WHERE pr.repo_id=r.repo_id AND pr.owner_user_id=r.owner_user_id), ''), r.clone_url`

@(private="file")
dr_read_repo :: proc(stmt: sqlite3_stmt, owner: string) -> domain.Repo {
	projects := wd_column(stmt, 7)
	ids := []string{}
	if projects != "" do ids = strings.split(projects, ",", context.temp_allocator)
	return {repo_id=wd_column(stmt,0), owner_user_id=owner, name=wd_column(stmt,1), vcs=wd_column(stmt,2),
		remote_url_norm=wd_column(stmt,3), default_branch=wd_column(stmt,4),
		created_at=sqlite3_column_int64(stmt,5), updated_at=sqlite3_column_int64(stmt,6), project_ids=ids, clone_url=wd_column(stmt,8)}
}

@(private="file")
dr_get_repo :: proc(conn: ^Conn, owner, repo_id: string) -> (domain.Repo, domain.Domain_Error) {
	sql :: "SELECT " + DR_REPO_COLUMNS + " FROM repos r WHERE r.repo_id=? AND r.owner_user_id=?"
	stmt, err := wd_prepare(conn, sql, []WD_Arg{repo_id, owner})
	if err.code != .None do return {}, err
	defer sqlite3_finalize(stmt)
	rc := sqlite3_step(stmt)
	if rc == SQLITE_DONE do return {}, dr_missing("repo not found")
	if rc != SQLITE_ROW do return {}, wd_error("could not read repo")
	return dr_read_repo(stmt, owner), {}
}

@(private="file")
dr_project_owned :: proc(conn: ^Conn, owner, project_id: string) -> domain.Domain_Error {
	found, err := dr_exists(conn, "SELECT 1 FROM projects WHERE project_id=? AND owner_user_id=?", project_id, owner)
	if err.code != .None do return err
	if !found do return dr_missing("project not found")
	return {}
}

dr_create_repo :: proc(ctx: rawptr, repo: domain.Repo, project_id: string) -> (domain.Repo, domain.Domain_Error) {
	conn := (^Conn)(ctx)
	guard := tx_repository_enter(.Write)
	defer tx_repository_leave(guard)
	owner := repo.owner_user_id
	if project_id != "" {
		if err := dr_project_owned(conn, owner, project_id); err.code != .None do return {}, err
	}
	insert :: `INSERT INTO repos(repo_id, owner_user_id, name, vcs, remote_url_norm, default_branch, created_at, updated_at, clone_url)
VALUES('repo_' || lower(hex(randomblob(8))), ?, ?, ?, ?, ?, ?, ?, ?) ON CONFLICT DO NOTHING RETURNING repo_id`
	stmt, err := wd_prepare(conn, insert, []WD_Arg{owner, repo.name, repo.vcs, repo.remote_url_norm, repo.default_branch, repo.created_at, repo.created_at, repo.clone_url})
	if err.code != .None do return {}, err
	repo_id := ""
	rc := sqlite3_step(stmt)
	if rc == SQLITE_ROW {
		repo_id = wd_column(stmt, 0)
		rc = sqlite3_step(stmt)
	}
	sqlite3_finalize(stmt)
	if rc != SQLITE_DONE do return {}, wd_error("could not create repo")
	if repo_id == "" {
		// The URL is already a repo of this owner: adding it again is a no-op.
		lookup, lerr := wd_prepare(conn, "SELECT repo_id FROM repos WHERE owner_user_id=? AND remote_url_norm=? AND remote_url_norm<>''", []WD_Arg{owner, repo.remote_url_norm})
		if lerr.code != .None do return {}, lerr
		if sqlite3_step(lookup) == SQLITE_ROW do repo_id = wd_column(lookup, 0)
		sqlite3_finalize(lookup)
		if repo_id == "" do return {}, wd_error("could not create repo")
	}
	if project_id != "" {
		if _, lerr := wd_exec(conn, "INSERT OR IGNORE INTO project_repos(owner_user_id, project_id, repo_id, created_at) VALUES(?,?,?,?)", owner, project_id, repo_id, repo.created_at); lerr.code != .None do return {}, lerr
	}
	return dr_get_repo(conn, owner, repo_id)
}

dr_list_repos :: proc(ctx: rawptr, owner, project_id: string) -> ([]domain.Repo, domain.Domain_Error) {
	conn := (^Conn)(ctx)
	guard := tx_repository_enter()
	defer tx_repository_leave(guard)
	sql :: "SELECT " + DR_REPO_COLUMNS + ` FROM repos r WHERE r.owner_user_id=?
AND (?='' OR EXISTS(SELECT 1 FROM project_repos pr WHERE pr.repo_id=r.repo_id AND pr.project_id=? AND pr.owner_user_id=r.owner_user_id))
ORDER BY r.name, r.repo_id LIMIT 500`
	stmt, err := wd_prepare(conn, sql, []WD_Arg{owner, project_id, project_id})
	if err.code != .None do return nil, err
	defer sqlite3_finalize(stmt)
	out := make([dynamic]domain.Repo, context.temp_allocator)
	for {
		rc := sqlite3_step(stmt)
		if rc == SQLITE_DONE do break
		if rc != SQLITE_ROW do return nil, wd_error("could not list repos")
		append(&out, dr_read_repo(stmt, owner))
	}
	return out[:], {}
}

dr_link_project :: proc(ctx: rawptr, owner, repo_id, project_id: string, at: i64) -> domain.Domain_Error {
	conn := (^Conn)(ctx)
	guard := tx_repository_enter(.Write)
	defer tx_repository_leave(guard)
	if _, err := dr_get_repo(conn, owner, repo_id); err.code != .None do return err
	if err := dr_project_owned(conn, owner, project_id); err.code != .None do return err
	_, err := wd_exec(conn, "INSERT OR IGNORE INTO project_repos(owner_user_id, project_id, repo_id, created_at) VALUES(?,?,?,?)", owner, project_id, repo_id, at)
	return err
}

dr_set_task_repo :: proc(ctx: rawptr, owner, task_id, repo_id, dest_ref: string) -> (domain.Task_Repo, domain.Domain_Error) {
	conn := (^Conn)(ctx)
	guard := tx_repository_enter(.Write)
	defer tx_repository_leave(guard)
	found, err := dr_exists(conn, "SELECT 1 FROM tasks WHERE task_id=? AND owner_user_id=?", task_id, owner)
	if err.code != .None do return {}, err
	if !found do return {}, dr_missing("task not found")
	// Submitted work names a commit of its repo: the review and merge are of
	// that commit, so the repo stays until the review ends. A task in progress
	// may move: its worker is told and continues in a worktree of the new repo
	// (the old worktree and branch stay on the machine).
	moving, merr := dr_exists(conn, "SELECT 1 FROM tasks WHERE task_id=? AND owner_user_id=? AND state='in_review' AND coalesce(repo_id,'')<>?", task_id, owner, repo_id)
	if merr.code != .None do return {}, merr
	if moving do return {}, domain.domain_error(.Conflict, "the task is in review: its repo can change once the review ends", `{"code":"task_in_review"}`)
	resolved := ""
	if repo_id != "" {
		repo, rerr := dr_get_repo(conn, owner, repo_id)
		if rerr.code != .None do return {}, rerr
		resolved = dest_ref if dest_ref != "" else repo.default_branch
	}
	stored := dest_ref if repo_id != "" else ""
	if _, uerr := wd_exec(conn, "UPDATE tasks SET repo_id=?, dest_ref=? WHERE task_id=? AND owner_user_id=?", repo_id, stored, task_id, owner); uerr.code != .None do return {}, uerr
	// No repo, or another repo: the old row describes nothing we track now.
	if _, derr := wd_exec(conn, "DELETE FROM task_delivery WHERE task_id=? AND owner_user_id=? AND (?='' OR repo_id<>?)", task_id, owner, repo_id, repo_id); derr.code != .None do return {}, derr
	// Same repo, new destination: landed was judged against the old one.
	moved :: `UPDATE task_delivery SET dest_ref=?, landed_sha='', landed_via='', landed_at=0,
state=CASE WHEN state='landed' THEN 'pushed' ELSE state END
WHERE task_id=? AND owner_user_id=? AND repo_id=? AND dest_ref<>?`
	if repo_id != "" {
		if _, merr := wd_exec(conn, moved, resolved, task_id, owner, repo_id, resolved); merr.code != .None do return {}, merr
	}
	chain := ""
	if stmt, cerr := wd_prepare(conn, "SELECT chain_id FROM tasks WHERE task_id=? AND owner_user_id=?", []WD_Arg{task_id, owner}); cerr.code == .None {
		if sqlite3_step(stmt) == SQLITE_ROW do chain = wd_column(stmt, 0)
		sqlite3_finalize(stmt)
	}
	return {task_id=task_id, chain_id=chain, repo_id=repo_id, dest_ref=stored}, {}
}

@(private="file")
DR_DELIVERY_COLUMNS :: `task_id, chain_id, project_id, repo_id, dest_ref, bridge_id, attempt, worktree, worktree_path, branch, state,
base_sha, head_sha, commits_n, files_n, adds, dels, landed_sha, landed_via, landed_at, source, observed_at, note, updated_at`

@(private="file")
dr_read_delivery :: proc(stmt: sqlite3_stmt) -> domain.Task_Delivery {
	return {task_id=wd_column(stmt,0), chain_id=wd_column(stmt,1), project_id=wd_column(stmt,2), repo_id=wd_column(stmt,3),
		dest_ref=wd_column(stmt,4), bridge_id=wd_column(stmt,5), attempt=sqlite3_column_int64(stmt,6), worktree=wd_column(stmt,7),
		worktree_path=wd_column(stmt,8), branch=wd_column(stmt,9), state=wd_column(stmt,10), base_sha=wd_column(stmt,11),
		head_sha=wd_column(stmt,12), commits_n=sqlite3_column_int64(stmt,13), files_n=sqlite3_column_int64(stmt,14),
		adds=sqlite3_column_int64(stmt,15), dels=sqlite3_column_int64(stmt,16), landed_sha=wd_column(stmt,17),
		landed_via=wd_column(stmt,18), landed_at=sqlite3_column_int64(stmt,19), source=wd_column(stmt,20),
		observed_at=sqlite3_column_int64(stmt,21), note=wd_column(stmt,22), updated_at=sqlite3_column_int64(stmt,23)}
}

dr_task_delivery :: proc(ctx: rawptr, owner, task_id: string) -> (domain.Task_Delivery, bool, domain.Domain_Error) {
	conn := (^Conn)(ctx)
	guard := tx_repository_enter()
	defer tx_repository_leave(guard)
	found, err := dr_exists(conn, "SELECT 1 FROM tasks WHERE task_id=? AND owner_user_id=?", task_id, owner)
	if err.code != .None do return {}, false, err
	if !found do return {}, false, dr_missing("task not found")
	sql :: "SELECT " + DR_DELIVERY_COLUMNS + " FROM task_delivery WHERE task_id=? AND owner_user_id=?"
	stmt, perr := wd_prepare(conn, sql, []WD_Arg{task_id, owner})
	if perr.code != .None do return {}, false, perr
	defer sqlite3_finalize(stmt)
	rc := sqlite3_step(stmt)
	if rc == SQLITE_DONE do return {}, false, {}
	if rc != SQLITE_ROW do return {}, false, wd_error("could not read task delivery")
	rows := []domain.Task_Delivery{dr_read_delivery(stmt)}
	if aerr := dr_attach_prs(conn, owner, "", task_id, rows); aerr.code != .None do return {}, false, aerr
	return rows[0], true, {}
}

dr_chain_delivery :: proc(ctx: rawptr, owner, chain_id: string) -> (domain.Chain_Delivery_Rows, domain.Domain_Error) {
	conn := (^Conn)(ctx)
	guard := tx_repository_enter()
	defer tx_repository_leave(guard)
	found, err := dr_exists(conn, "SELECT 1 FROM task_chains WHERE chain_id=? AND owner_user_id=?", chain_id, owner)
	if err.code != .None do return {}, err
	if !found do return {}, dr_missing("task chain not found")
	out := domain.Chain_Delivery_Rows{chain_id=chain_id}
	rows := make([dynamic]domain.Task_Delivery, context.temp_allocator)
	sql :: "SELECT " + DR_DELIVERY_COLUMNS + " FROM task_delivery WHERE owner_user_id=? AND chain_id=? ORDER BY repo_id, dest_ref, updated_at DESC, task_id LIMIT 1000"
	stmt, serr := wd_prepare(conn, sql, []WD_Arg{owner, chain_id})
	if serr.code != .None do return {}, serr
	defer sqlite3_finalize(stmt)
	for {
		rc := sqlite3_step(stmt)
		if rc == SQLITE_DONE do break
		if rc != SQLITE_ROW do return {}, wd_error("could not read chain delivery")
		append(&rows, dr_read_delivery(stmt))
	}
	if aerr := dr_attach_prs(conn, owner, chain_id, "", rows[:]); aerr.code != .None do return {}, aerr
	// Counts follow the shown state, so "in_pr" is counted on its own.
	counts := make([dynamic]domain.Delivery_State_Count, context.temp_allocator)
	outer: for row in rows {
		for &c in counts {
			if c.state == row.shown_state { c.tasks += 1; continue outer }
		}
		append(&counts, domain.Delivery_State_Count{state=row.shown_state, tasks=1})
	}
	slice.sort_by(counts[:], proc(a, b: domain.Delivery_State_Count) -> bool { return a.state < b.state })
	out.counts, out.tasks = counts[:], rows[:]
	return out, {}
}

// delivery_submit_state turns submit facts into the row's state.
delivery_submit_state :: proc(f: domain.Delivery_Submit_Facts) -> string {
	switch {
	case f.dirty: return "uncommitted"
	case f.commits_n == 0 && f.files_n == 0: return "no_changes"
	case f.pushed: return "pushed"
	}
	return "not_pushed"
}

dr_record_submit :: proc(ctx: rawptr, f: domain.Delivery_Submit_Facts) -> domain.Domain_Error {
	conn := (^Conn)(ctx)
	if !outbox_uow_owns(conn) do return wd_error("delivery submit requires a unit of work")
	lookup :: `SELECT t.repo_id, t.dest_ref, t.chain_id, coalesce(ch.work_project_id,''), coalesce(r.default_branch,'')
FROM tasks t JOIN task_chains ch ON ch.chain_id=t.chain_id AND ch.owner_user_id=t.owner_user_id
LEFT JOIN repos r ON r.repo_id=t.repo_id AND r.owner_user_id=t.owner_user_id
WHERE t.task_id=? AND t.owner_user_id=?`
	stmt, err := wd_prepare(conn, lookup, []WD_Arg{f.task, f.owner})
	if err.code != .None do return err
	rc := sqlite3_step(stmt)
	if rc != SQLITE_ROW {
		sqlite3_finalize(stmt)
		if rc == SQLITE_DONE do return {}
		return wd_error("could not read task repo")
	}
	repo_id, dest, chain, project, default_branch := wd_column(stmt,0), wd_column(stmt,1), wd_column(stmt,2), wd_column(stmt,3), wd_column(stmt,4)
	sqlite3_finalize(stmt)
	if repo_id == "" do return {} // no repo, no tracking
	if dest == "" do dest = default_branch
	worktree := "ready" if f.worktree_path != "" else "none"
	// A resubmit of the same head to the same destination keeps a landed verdict.
	upsert :: `INSERT INTO task_delivery(task_id, owner_user_id, chain_id, project_id, repo_id, dest_ref, bridge_id, attempt,
  worktree, worktree_path, branch, state, base_sha, head_sha, commits_n, files_n, adds, dels, source, observed_at, updated_at)
VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,'submit',?,?)
ON CONFLICT(task_id) DO UPDATE SET chain_id=excluded.chain_id, project_id=excluded.project_id, repo_id=excluded.repo_id,
  bridge_id=excluded.bridge_id, attempt=excluded.attempt, worktree=excluded.worktree, worktree_path=excluded.worktree_path,
  branch=excluded.branch, base_sha=excluded.base_sha, commits_n=excluded.commits_n, files_n=excluded.files_n,
  adds=excluded.adds, dels=excluded.dels, source=excluded.source, observed_at=excluded.observed_at, note='',
  state=CASE WHEN task_delivery.state='landed' AND task_delivery.head_sha=excluded.head_sha AND task_delivery.dest_ref=excluded.dest_ref
             THEN 'landed' ELSE excluded.state END,
  landed_sha=CASE WHEN task_delivery.head_sha=excluded.head_sha AND task_delivery.dest_ref=excluded.dest_ref THEN task_delivery.landed_sha ELSE '' END,
  landed_via=CASE WHEN task_delivery.head_sha=excluded.head_sha AND task_delivery.dest_ref=excluded.dest_ref THEN task_delivery.landed_via ELSE '' END,
  landed_at=CASE WHEN task_delivery.head_sha=excluded.head_sha AND task_delivery.dest_ref=excluded.dest_ref THEN task_delivery.landed_at ELSE 0 END,
  head_sha=excluded.head_sha, dest_ref=excluded.dest_ref, updated_at=excluded.updated_at
WHERE task_delivery.owner_user_id=excluded.owner_user_id`
	_, uerr := wd_exec(conn, upsert, f.task, f.owner, chain, project, repo_id, dest, f.bridge, f.attempt,
		worktree, f.worktree_path, strings.trim_prefix(f.branch, "refs/heads/"), delivery_submit_state(f),
		f.base, f.head, f.commits_n, f.files_n, f.adds, f.dels, f.at, f.at)
	return uerr
}

dr_task_repo :: proc(ctx: rawptr, owner, task_id: string) -> (domain.Task_Repo_Info, bool, domain.Domain_Error) {
	conn := (^Conn)(ctx)
	guard := tx_repository_enter()
	defer tx_repository_leave(guard)
	sql :: `SELECT r.repo_id, r.name, r.vcs, r.remote_url_norm, r.clone_url, CASE WHEN t.dest_ref<>'' THEN t.dest_ref ELSE r.default_branch END
FROM tasks t JOIN repos r ON r.repo_id=t.repo_id AND r.owner_user_id=t.owner_user_id
WHERE t.task_id=? AND t.owner_user_id=? AND t.repo_id<>''`
	stmt, err := wd_prepare(conn, sql, []WD_Arg{task_id, owner})
	if err.code != .None do return {}, false, err
	defer sqlite3_finalize(stmt)
	rc := sqlite3_step(stmt)
	if rc == SQLITE_DONE do return {}, false, {}
	if rc != SQLITE_ROW do return {}, false, wd_error("could not read task repo")
	return {repo_id=wd_column(stmt,0), name=wd_column(stmt,1), vcs=wd_column(stmt,2), remote_url=wd_column(stmt,3),
		clone_url=wd_column(stmt,4), dest=wd_column(stmt,5)}, true, {}
}

dr_record_worktree :: proc(ctx: rawptr, owner, bridge_id: string, r: domain.Delivery_Worktree_Report, at: i64) -> (string, domain.Domain_Error) {
	conn := (^Conn)(ctx)
	guard := tx_repository_enter(.Write)
	defer tx_repository_leave(guard)
	info, found, err := dr_task_repo(ctx, owner, r.task_id)
	if err.code != .None do return "", err
	if !found do return "", dr_missing("task has no repo")
	upsert :: `INSERT INTO task_delivery(task_id, owner_user_id, chain_id, project_id, repo_id, dest_ref, bridge_id, worktree,
  worktree_path, branch, state, base_sha, source, observed_at, note, updated_at)
SELECT t.task_id, t.owner_user_id, t.chain_id, coalesce(ch.work_project_id,''), ?, ?, ?, ?, ?, ?, 'working', ?, ?, ?, ?, ?
FROM tasks t JOIN task_chains ch ON ch.chain_id=t.chain_id AND ch.owner_user_id=t.owner_user_id
WHERE t.task_id=? AND t.owner_user_id=?
ON CONFLICT(task_id) DO UPDATE SET bridge_id=excluded.bridge_id, worktree=excluded.worktree,
  worktree_path=CASE WHEN excluded.worktree_path<>'' THEN excluded.worktree_path ELSE task_delivery.worktree_path END,
  branch=CASE WHEN excluded.branch<>'' THEN excluded.branch ELSE task_delivery.branch END,
  base_sha=CASE WHEN task_delivery.base_sha='' THEN excluded.base_sha ELSE task_delivery.base_sha END,
  note=excluded.note, updated_at=excluded.updated_at
WHERE task_delivery.owner_user_id=excluded.owner_user_id`
	_, uerr := wd_exec(conn, upsert, info.repo_id, info.dest, bridge_id, r.state, r.path, strings.trim_prefix(r.branch, "refs/heads/"),
		r.base_sha, "worktree", at, r.detail, at, r.task_id, owner)
	if uerr.code != .None do return "", uerr
	if r.state == "ready" && r.clone_path != "" {
		if merr := dr_upsert_machine_repo(conn, owner, bridge_id, info.repo_id, r.clone_path, r.clone_kind, at); merr.code != .None do return "", merr
		if lerr := dr_learn_remote(conn, owner, info.repo_id, r.clone_origin_url, r.clone_path, r.default_branch, at); lerr.code != .None do return "", lerr
	}
	chain := ""
	if stmt, cerr := wd_prepare(conn, "SELECT chain_id FROM tasks WHERE task_id=? AND owner_user_id=?", []WD_Arg{r.task_id, owner}); cerr.code == .None {
		if sqlite3_step(stmt) == SQLITE_ROW do chain = wd_column(stmt, 0)
		sqlite3_finalize(stmt)
	}
	return chain, {}
}

dr_record_merge :: proc(ctx: rawptr, owner, task_id, bridge_id, outcome, sha, note: string, at: i64, worktree_gone := false) -> domain.Domain_Error {
	conn := (^Conn)(ctx)
	// A task that never reported a worktree or submitted on this hub (merged
	// on bridge hello after an upgrade) has no row yet: make it, so the merge
	// is recorded and the task is counted.
	if _, err := wd_exec(conn, `INSERT OR IGNORE INTO task_delivery(task_id, owner_user_id, chain_id, project_id, repo_id, dest_ref, bridge_id,
  state, branch, source, observed_at, updated_at)
SELECT t.task_id, t.owner_user_id, t.chain_id, coalesce(ch.work_project_id,''), t.repo_id,
  CASE WHEN t.dest_ref<>'' THEN t.dest_ref ELSE coalesce(r.default_branch,'') END, ?, 'working', 'heimdall/' || t.task_id, 'merge', ?, ?
FROM tasks t JOIN task_chains ch ON ch.chain_id=t.chain_id AND ch.owner_user_id=t.owner_user_id
LEFT JOIN repos r ON r.repo_id=t.repo_id AND r.owner_user_id=t.owner_user_id
WHERE t.task_id=? AND t.owner_user_id=? AND t.repo_id<>''`, bridge_id, at, at, task_id, owner); err.code != .None {
		return err
	}
	if bridge_id != "" {
		if _, err := wd_exec(conn, "UPDATE task_delivery SET bridge_id=? WHERE task_id=? AND owner_user_id=? AND bridge_id=''", bridge_id, task_id, owner); err.code != .None do return err
	}
	switch outcome {
	case "merged":
		// A merge that names no commit (the bridge found no task branch to
		// merge) proves nothing landed. A task that never submitted work is
		// done with no changes; otherwise keep the row's state and say why.
		if sha == "" {
			_, err := wd_exec(conn, `UPDATE task_delivery SET source='merge', observed_at=?,
  state=CASE WHEN state='working' THEN 'no_changes' ELSE state END,
  worktree=CASE WHEN state='working' AND worktree IN ('failed','preparing') THEN 'none' ELSE worktree END,
  note=CASE WHEN state IN ('working','no_changes') THEN 'Done with no commits: nothing to merge.' ELSE ? END, updated_at=?
WHERE task_id=? AND owner_user_id=?`,
				at, note if note != "" else "merge reported no commit: nothing was merged", at, task_id, owner)
			return err
		}
		// A task submitted with no commits (head == base) merges as a no-op:
		// it stays no_changes rather than claiming it landed something.
		// (The hub sends no merge for it; see run_merge.)
		_, err := wd_exec(conn, `UPDATE task_delivery SET
  state=CASE WHEN state='no_changes' AND base_sha<>'' AND head_sha=base_sha THEN state ELSE 'landed' END,
  landed_sha=CASE WHEN state='no_changes' AND base_sha<>'' AND head_sha=base_sha THEN landed_sha ELSE ? END,
  landed_via=CASE WHEN state='no_changes' AND base_sha<>'' AND head_sha=base_sha THEN landed_via ELSE 'merge' END,
  landed_at=CASE WHEN state='no_changes' AND base_sha<>'' AND head_sha=base_sha THEN landed_at ELSE ? END,
  worktree=CASE WHEN worktree IN ('ready','missing') THEN 'none' ELSE worktree END, source='merge', observed_at=?, note=?, updated_at=?
WHERE task_id=? AND owner_user_id=?`, sha, at, at, note, at, task_id, owner)
		return err
	case "landed_ancestry", "landed_patch", "landed_pr":
		// Already in the destination before the merge: keep an earlier landing
		// record (from a refresh) as it is; otherwise record how it got there.
		// A no-changes task stays no_changes.
		via := outcome[len("landed_"):]
		_, err := wd_exec(conn, `UPDATE task_delivery SET
  state=CASE WHEN state='landed' OR (state='no_changes' AND base_sha<>'' AND head_sha=base_sha) THEN state ELSE 'landed' END,
  landed_via=CASE WHEN state='landed' AND landed_via<>'' THEN landed_via WHEN state='no_changes' AND base_sha<>'' AND head_sha=base_sha THEN landed_via ELSE ? END,
  landed_sha=CASE WHEN state='landed' AND landed_sha<>'' THEN landed_sha WHEN state='no_changes' AND base_sha<>'' AND head_sha=base_sha THEN landed_sha ELSE ? END,
  landed_at=CASE WHEN state='landed' AND landed_at>0 THEN landed_at WHEN state='no_changes' AND base_sha<>'' AND head_sha=base_sha THEN landed_at ELSE ? END,
  worktree=CASE WHEN worktree IN ('ready','missing') THEN 'none' ELSE worktree END, source='merge', observed_at=?, note='', updated_at=?
WHERE task_id=? AND owner_user_id=?`, via, sha, at, at, at, task_id, owner)
		return err
	case "held":
		// The task's PR was closed without merging: the hub's merge waits for
		// an explicit Retry merge. Nothing was merged; say why.
		_, err := wd_exec(conn, `UPDATE task_delivery SET state=CASE WHEN state IN ('landed','no_changes') THEN state ELSE 'attention' END,
  source='merge', observed_at=?, note=?, updated_at=? WHERE task_id=? AND owner_user_id=?`, at, note, at, task_id, owner)
		return err
	case "conflict", "failed":
		// The machine found no worktree on the task branch: a row that still
		// says ready names a folder that is gone (R8-3).
		_, err := wd_exec(conn, `UPDATE task_delivery SET state=CASE WHEN state='landed' THEN state ELSE 'attention' END,
  worktree=CASE WHEN ?=1 AND worktree='ready' THEN 'missing' ELSE worktree END,
  source='merge', observed_at=?, note=?, updated_at=? WHERE task_id=? AND owner_user_id=?`, 1 if worktree_gone else 0, at, note, at, task_id, owner)
		return err
	}
	return {}
}

DELIVERY_REFRESH_STATES :: []string{"working", "no_changes", "uncommitted", "not_pushed", "pushed", "landed"}

dr_record_refresh :: proc(ctx: rawptr, owner, bridge_id: string, f: domain.Delivery_Refresh_Facts, at: i64) -> (string, domain.Domain_Error) {
	conn := (^Conn)(ctx)
	known := false
	for s in DELIVERY_REFRESH_STATES do if s == f.state do known = true
	if !known do return "", wd_error("unknown refreshed delivery state")
	guard := tx_repository_enter(.Write)
	defer tx_repository_leave(guard)
	info, found, err := dr_task_repo(ctx, owner, f.task_id)
	if err.code != .None do return "", err
	if !found do return "", dr_missing("task has no repo")
	f := f
	// The machine found no commit at all where the hub knows one: that is a
	// missing commit, not a task with no changes (R4-1).
	if f.state == "no_changes" && f.head == "" && f.commits == 0 {
		if prev, kfound, _ := dr_task_delivery(ctx, owner, f.task_id); kfound && prev.head_sha != "" {
			f.state = "attention"
			f.note = strings.concatenate({"this machine cannot find the task's commit ", prev.head_sha[:min(7, len(prev.head_sha))], ": refresh on the machine that has it"}, context.temp_allocator)
		}
	}
	worktree := f.worktree if f.worktree == "ready" || f.worktree == "missing" else "none"
	landed := f.state == "landed"
	// A landed row stays landed for the same head; an attention note stays
	// until the work lands; the machine that holds the row keeps it.
	upsert :: `INSERT INTO task_delivery(task_id, owner_user_id, chain_id, project_id, repo_id, dest_ref, bridge_id, worktree,
  worktree_path, branch, state, base_sha, head_sha, commits_n, files_n, adds, dels, landed_sha, landed_via, landed_at,
  source, observed_at, note, updated_at)
SELECT t.task_id, t.owner_user_id, t.chain_id, coalesce(ch.work_project_id,''), ?, ?, ?, ?, ?, '', ?, ?, ?, ?, ?, ?, ?, ?, ?, ?,
  'refresh', ?, ?, ?
FROM tasks t JOIN task_chains ch ON ch.chain_id=t.chain_id AND ch.owner_user_id=t.owner_user_id
WHERE t.task_id=? AND t.owner_user_id=?
ON CONFLICT(task_id) DO UPDATE SET
  state=CASE
    WHEN excluded.state='landed' THEN 'landed'
    WHEN task_delivery.state='landed' AND task_delivery.source<>'migrated' AND (excluded.head_sha='' OR excluded.head_sha=task_delivery.head_sha) THEN 'landed'
    WHEN task_delivery.state='attention' AND task_delivery.source<>'migrated' THEN 'attention'
    ELSE excluded.state END,
  note=CASE WHEN task_delivery.state='attention' AND task_delivery.source<>'migrated' AND excluded.state<>'landed' THEN task_delivery.note ELSE excluded.note END,
  landed_sha=CASE WHEN task_delivery.source='migrated' AND excluded.state<>'landed' THEN ''
                  WHEN excluded.state='landed' AND task_delivery.state='landed' AND task_delivery.landed_sha<>'' AND task_delivery.source<>'migrated' THEN task_delivery.landed_sha
                  WHEN excluded.state='landed' THEN excluded.landed_sha ELSE task_delivery.landed_sha END,
  landed_via=CASE WHEN task_delivery.source='migrated' AND excluded.state<>'landed' THEN ''
                  WHEN excluded.state='landed' AND task_delivery.state='landed' AND task_delivery.landed_via<>'' AND task_delivery.source<>'migrated' THEN task_delivery.landed_via
                  WHEN excluded.state='landed' THEN excluded.landed_via ELSE task_delivery.landed_via END,
  landed_at=CASE WHEN task_delivery.source='migrated' AND excluded.state<>'landed' THEN 0
                 WHEN excluded.state='landed' AND task_delivery.landed_at>0 AND task_delivery.source<>'migrated' THEN task_delivery.landed_at
                 WHEN excluded.state='landed' THEN excluded.landed_at ELSE task_delivery.landed_at END,
  head_sha=CASE WHEN excluded.head_sha<>'' THEN excluded.head_sha ELSE task_delivery.head_sha END,
  base_sha=CASE WHEN excluded.base_sha<>'' THEN excluded.base_sha ELSE task_delivery.base_sha END,
  commits_n=CASE WHEN excluded.head_sha<>'' THEN excluded.commits_n ELSE task_delivery.commits_n END,
  files_n=CASE WHEN excluded.head_sha<>'' THEN excluded.files_n ELSE task_delivery.files_n END,
  adds=CASE WHEN excluded.head_sha<>'' THEN excluded.adds ELSE task_delivery.adds END,
  dels=CASE WHEN excluded.head_sha<>'' THEN excluded.dels ELSE task_delivery.dels END,
  worktree=CASE WHEN excluded.worktree IN ('ready','missing') THEN excluded.worktree
                WHEN task_delivery.worktree IN ('ready','missing') THEN 'none' ELSE task_delivery.worktree END,
  worktree_path=CASE WHEN excluded.worktree_path<>'' THEN excluded.worktree_path ELSE task_delivery.worktree_path END,
  bridge_id=CASE WHEN task_delivery.bridge_id='' THEN excluded.bridge_id ELSE task_delivery.bridge_id END,
  source='refresh', observed_at=excluded.observed_at, updated_at=excluded.updated_at
WHERE task_delivery.owner_user_id=excluded.owner_user_id`
	_, uerr := wd_exec(conn, upsert, info.repo_id, info.dest, bridge_id, worktree, f.worktree_path, f.state, f.base, f.head,
		f.commits, f.files, f.adds, f.dels, f.landed_sha if landed else "", f.landed_via if landed else "", at if landed else 0,
		at, f.note, at, f.task_id, owner)
	if uerr.code != .None do return "", uerr
	if f.clone_path != "" {
		if merr := dr_upsert_machine_repo(conn, owner, bridge_id, info.repo_id, f.clone_path, f.clone_kind, at); merr.code != .None do return "", merr
		if lerr := dr_learn_remote(conn, owner, info.repo_id, f.clone_origin_url, f.clone_path, f.default_branch, at); lerr.code != .None do return "", lerr
	}
	chain := ""
	if stmt, cerr := wd_prepare(conn, "SELECT chain_id FROM tasks WHERE task_id=? AND owner_user_id=?", []WD_Arg{f.task_id, owner}); cerr.code == .None {
		if sqlite3_step(stmt) == SQLITE_ROW do chain = wd_column(stmt, 0)
		sqlite3_finalize(stmt)
	}
	return chain, {}
}

@(private="file")
dr_repo_clone_url :: proc(conn: ^Conn, owner, repo_id: string) -> (string, bool, domain.Domain_Error) {
	stmt, err := wd_prepare(conn, "SELECT clone_url FROM repos WHERE repo_id=? AND owner_user_id=? AND remote_url_norm=''", []WD_Arg{repo_id, owner})
	if err.code != .None do return "", false, err
	defer sqlite3_finalize(stmt)
	if sqlite3_step(stmt) != SQLITE_ROW do return "", false, {}
	return wd_column(stmt, 0), true, {}
}

// dr_learn_remote gives a repo known only as a folder (no remote) the remote
// its clone reports, unless another repo of the owner already has it (then
// the two stay separate; the folder still works). R3-1.
dr_learn_remote :: proc(conn: ^Conn, owner, repo_id, origin_url, clone_path, default_branch: string, at: i64) -> domain.Domain_Error {
	// A repo without a default branch takes the clone's (R4-3).
	if default_branch != "" && len(default_branch) <= 255 && !strings.contains_any(default_branch, " ~^:?*[\\") {
		if _, derr := wd_exec(conn, "UPDATE repos SET default_branch=?, updated_at=? WHERE repo_id=? AND owner_user_id=? AND default_branch=''",
			default_branch, at, repo_id, owner); derr.code != .None do return derr
	}
	if origin_url == "" do return {}
	norm := libvcs.normalize_repo_url(origin_url)
	if norm == "" do return {}
	// A folder is never its own remote (R4-2): not the clone that reported,
	// and not the folder a local-only repo is (a managed clone made from that
	// folder reports it as its origin, R5-2).
	if clone_path != "" && norm == libvcs.normalize_repo_url(clone_path) do return {}
	if own, found, _ := dr_repo_clone_url(conn, owner, repo_id); found && own != "" && norm == libvcs.normalize_repo_url(own) do return {}
	_, err := wd_exec(conn, `UPDATE repos SET remote_url_norm=?, clone_url=?, updated_at=?
WHERE repo_id=? AND owner_user_id=? AND remote_url_norm=''
  AND NOT EXISTS(SELECT 1 FROM repos x WHERE x.owner_user_id=repos.owner_user_id AND x.remote_url_norm=? AND x.repo_id<>repos.repo_id)`,
		norm, strings.trim_space(origin_url), at, repo_id, owner, norm)
	return err
}

@(private="file")
dr_upsert_machine_repo :: proc(conn: ^Conn, owner, bridge_id, repo_id, path, kind: string, at: i64) -> domain.Domain_Error {
	if bridge_id == "" || repo_id == "" || len(path) > 4096 do return wd_error("invalid machine repo")
	k := kind if kind == "linked" else "managed"
	_, err := wd_exec(conn, `INSERT INTO machine_repos(owner_user_id, bridge_id, repo_id, path, kind, seen_at)
SELECT ?, ?, r.repo_id, ?, ?, ? FROM repos r WHERE r.repo_id=? AND r.owner_user_id=?
ON CONFLICT(owner_user_id, bridge_id, repo_id) DO UPDATE SET path=excluded.path, kind=excluded.kind, seen_at=excluded.seen_at`,
		owner, bridge_id, path, k, at, repo_id, owner)
	return err
}

dr_record_machine_repo :: proc(ctx: rawptr, owner, bridge_id, repo_id, path, kind: string, at: i64) -> domain.Domain_Error {
	conn := (^Conn)(ctx)
	guard := tx_repository_enter(.Write)
	defer tx_repository_leave(guard)
	return dr_upsert_machine_repo(conn, owner, bridge_id, repo_id, path, kind, at)
}

dr_list_machine_repos :: proc(ctx: rawptr, owner, repo_id: string) -> ([]domain.Machine_Repo, domain.Domain_Error) {
	conn := (^Conn)(ctx)
	guard := tx_repository_enter()
	defer tx_repository_leave(guard)
	stmt, err := wd_prepare(conn, `SELECT bridge_id, repo_id, path, kind, seen_at FROM machine_repos
WHERE owner_user_id=? AND (?='' OR repo_id=?) ORDER BY seen_at DESC, bridge_id`, []WD_Arg{owner, repo_id, repo_id})
	if err.code != .None do return nil, err
	defer sqlite3_finalize(stmt)
	out := make([dynamic]domain.Machine_Repo, context.temp_allocator)
	for sqlite3_step(stmt) == SQLITE_ROW {
		append(&out, domain.Machine_Repo{bridge_id=wd_column(stmt,0), repo_id=wd_column(stmt,1), path=wd_column(stmt,2),
			kind=wd_column(stmt,3), seen_at=sqlite3_column_int64(stmt,4)})
	}
	return out[:], {}
}

dr_forget_machine_repo :: proc(ctx: rawptr, owner, bridge_id, repo_id: string) -> domain.Domain_Error {
	conn := (^Conn)(ctx)
	guard := tx_repository_enter(.Write)
	defer tx_repository_leave(guard)
	// A linked folder (yours, or a chain folder) stays until it is unlinked:
	// a machine that cannot see it now does not prove it is gone.
	_, err := wd_exec(conn, "DELETE FROM machine_repos WHERE owner_user_id=? AND bridge_id=? AND repo_id=? AND kind<>'linked'", owner, bridge_id, repo_id)
	return err
}
