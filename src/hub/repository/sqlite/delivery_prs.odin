package sqlite

import "core:strings"
import domain "odin_test:hub/domain"

// Pull requests in a chain, and the repo edits that go with them. Every
// statement is owner-scoped; a foreign or missing row is Not_Found.

@(private="file")
dp_missing :: proc(what: string) -> domain.Domain_Error {
	return domain.domain_error(.Not_Found, what)
}

@(private="file")
dp_one :: proc(conn: ^Conn, sql: cstring, args: ..WD_Arg) -> (string, bool, domain.Domain_Error) {
	stmt, err := wd_prepare(conn, sql, args)
	if err.code != .None do return "", false, err
	defer sqlite3_finalize(stmt)
	rc := sqlite3_step(stmt)
	if rc == SQLITE_DONE do return "", false, {}
	if rc != SQLITE_ROW do return "", false, wd_error("could not read pull requests")
	return wd_column(stmt, 0), true, {}
}

// delivery_shown_state is the state to show for a row: "in_pr" while an
// open (or draft) PR carries work that has not landed, including work still
// in progress (a PR opened during the lease). Pure.
delivery_shown_state :: proc(state: string, pr: Maybe(domain.Task_PR_Ref)) -> string {
	ref, has := pr.?
	if !has || (ref.state != "open" && ref.state != "draft") do return state
	switch state {
	case "working", "not_pushed", "pushed", "attention": return "in_pr"
	}
	return state
}

// dr_attach_prs fills pr and shown_state on rows of one chain (or of the one
// task when task_id is set): open PRs first, then the newest.
dr_attach_prs :: proc(conn: ^Conn, owner, chain_id, task_id: string, rows: []domain.Task_Delivery) -> domain.Domain_Error {
	refs := make(map[string]domain.Task_PR_Ref, 16, context.temp_allocator)
	sql :: `SELECT tp.task_id, p.pr_id, p.number, p.url, p.title, p.state FROM task_prs tp
JOIN chain_prs p ON p.pr_id=tp.pr_id AND p.owner_user_id=tp.owner_user_id
WHERE tp.owner_user_id=? AND (?='' OR p.chain_id=?) AND (?='' OR tp.task_id=?)
ORDER BY CASE p.state WHEN 'open' THEN 0 WHEN 'draft' THEN 0 WHEN 'merged' THEN 1 ELSE 2 END, p.created_at DESC, p.pr_id`
	stmt, err := wd_prepare(conn, sql, []WD_Arg{owner, chain_id, chain_id, task_id, task_id})
	if err.code != .None do return err
	defer sqlite3_finalize(stmt)
	for {
		rc := sqlite3_step(stmt)
		if rc == SQLITE_DONE do break
		if rc != SQLITE_ROW do return wd_error("could not read task pull requests")
		task := wd_column(stmt, 0)
		if task in refs do continue
		refs[task] = {pr_id=wd_column(stmt,1), number=sqlite3_column_int64(stmt,2), url=wd_column(stmt,3), title=wd_column(stmt,4), state=wd_column(stmt,5)}
	}
	for &row in rows {
		if ref, ok := refs[row.task_id]; ok do row.pr = ref
		row.shown_state = delivery_shown_state(row.state, row.pr)
	}
	return {}
}

@(private="file")
DP_COLUMNS :: `pr_id, chain_id, repo_id, number, url, title, head_branch, base_branch, state, merge_sha, source, created_at, updated_at, head_sha`

@(private="file")
dp_read :: proc(stmt: sqlite3_stmt) -> domain.Chain_PR {
	return {pr_id=wd_column(stmt,0), chain_id=wd_column(stmt,1), repo_id=wd_column(stmt,2), number=sqlite3_column_int64(stmt,3),
		url=wd_column(stmt,4), title=wd_column(stmt,5), head_branch=wd_column(stmt,6), base_branch=wd_column(stmt,7),
		state=wd_column(stmt,8), merge_sha=wd_column(stmt,9), source=wd_column(stmt,10),
		created_at=sqlite3_column_int64(stmt,11), updated_at=sqlite3_column_int64(stmt,12), head_sha=wd_column(stmt,13)}
}

@(private="file")
dp_tasks :: proc(conn: ^Conn, owner, pr_id: string) -> ([]domain.Chain_PR_Task, domain.Domain_Error) {
	stmt, err := wd_prepare(conn, "SELECT task_id, how FROM task_prs WHERE pr_id=? AND owner_user_id=? ORDER BY created_at, task_id", []WD_Arg{pr_id, owner})
	if err.code != .None do return nil, err
	defer sqlite3_finalize(stmt)
	out := make([dynamic]domain.Chain_PR_Task, context.temp_allocator)
	for {
		rc := sqlite3_step(stmt)
		if rc == SQLITE_DONE do break
		if rc != SQLITE_ROW do return nil, wd_error("could not read pull request tasks")
		append(&out, domain.Chain_PR_Task{task_id=wd_column(stmt,0), how=wd_column(stmt,1)})
	}
	return out[:], {}
}

@(private="file")
dp_get :: proc(conn: ^Conn, owner, pr_id: string) -> (domain.Chain_PR, domain.Domain_Error) {
	sql :: "SELECT " + DP_COLUMNS + " FROM chain_prs WHERE pr_id=? AND owner_user_id=?"
	stmt, err := wd_prepare(conn, sql, []WD_Arg{pr_id, owner})
	if err.code != .None do return {}, err
	rc := sqlite3_step(stmt)
	if rc != SQLITE_ROW {
		sqlite3_finalize(stmt)
		if rc == SQLITE_DONE do return {}, dp_missing("pull request not found")
		return {}, wd_error("could not read pull request")
	}
	pr := dp_read(stmt)
	sqlite3_finalize(stmt)
	tasks, terr := dp_tasks(conn, owner, pr_id)
	if terr.code != .None do return {}, terr
	pr.tasks = tasks
	return pr, {}
}

@(private="file")
dp_task_ids :: proc(pr: domain.Chain_PR, extra: ..string) -> []string {
	out := make([dynamic]string, context.temp_allocator)
	for t in pr.tasks do append(&out, t.task_id)
	outer: for e in extra {
		if e == "" do continue
		for t in out do if t == e do continue outer
		append(&out, e)
	}
	return out[:]
}

// dp_land_merged lands the work of a merged PR's tasks (landed_via pr).
// Landed and no-changes rows keep what they say.
@(private="file")
dp_land_merged :: proc(conn: ^Conn, owner: string, pr: domain.Chain_PR, at: i64) -> domain.Domain_Error {
	if pr.state != "merged" do return {}
	_, err := wd_exec(conn, `UPDATE task_delivery SET state='landed', landed_via='pr', landed_sha=?, landed_at=?, note='',
  worktree=CASE WHEN worktree IN ('ready','missing') THEN 'none' ELSE worktree END, source='pr', observed_at=?, updated_at=?
WHERE owner_user_id=? AND state NOT IN ('landed','no_changes')
  AND task_id IN (SELECT task_id FROM task_prs WHERE pr_id=? AND owner_user_id=?)`,
		pr.merge_sha, at, at, at, owner, pr.pr_id, owner)
	return err
}

@(private="file")
dp_task_in_chain :: proc(conn: ^Conn, owner, chain_id, task_id: string) -> domain.Domain_Error {
	_, found, err := dp_one(conn, "SELECT 1 FROM tasks WHERE task_id=? AND owner_user_id=? AND chain_id=?", task_id, owner, chain_id)
	if err.code != .None do return err
	if !found do return dp_missing("task not found in this chain")
	return {}
}

// dr_add_pr adds a PR to a chain, or updates the one with the same URL.
// Tasks named are linked by hand; tasks whose branch is the PR's head branch
// are linked by branch.
dr_add_pr :: proc(ctx: rawptr, owner: string, pr: domain.Chain_PR, task_ids: []string, at: i64) -> (domain.Chain_PR_Change, domain.Domain_Error) {
	conn := (^Conn)(ctx)
	guard := tx_repository_enter(.Write)
	defer tx_repository_leave(guard)
	if _, found, err := dp_one(conn, "SELECT 1 FROM task_chains WHERE chain_id=? AND owner_user_id=?", pr.chain_id, owner); err.code != .None || !found {
		return {}, err if err.code != .None else dp_missing("task chain not found")
	}
	for t in task_ids {
		if err := dp_task_in_chain(conn, owner, pr.chain_id, t); err.code != .None do return {}, err
	}
	if pr.repo_id != "" {
		if _, found, err := dp_one(conn, "SELECT 1 FROM repos WHERE repo_id=? AND owner_user_id=?", pr.repo_id, owner); err.code != .None || !found {
			return {}, err if err.code != .None else dp_missing("repo not found")
		}
	}
	state := pr.state if pr.state != "" else "open"
	upsert :: `INSERT INTO chain_prs(pr_id, owner_user_id, chain_id, repo_id, number, url, title, head_branch, base_branch, state, merge_sha, source, created_at, updated_at, head_sha)
VALUES('pr_' || lower(hex(randomblob(8))), ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, CASE WHEN ?='forge' THEN 'forge' ELSE 'manual' END, ?, ?, ?)
ON CONFLICT(owner_user_id, chain_id, url) DO UPDATE SET
  repo_id=CASE WHEN excluded.repo_id<>'' THEN excluded.repo_id ELSE chain_prs.repo_id END,
  number=CASE WHEN excluded.number>0 THEN excluded.number ELSE chain_prs.number END,
  title=CASE WHEN excluded.title<>'' THEN excluded.title ELSE chain_prs.title END,
  head_branch=CASE WHEN excluded.head_branch<>'' THEN excluded.head_branch ELSE chain_prs.head_branch END,
  base_branch=CASE WHEN excluded.base_branch<>'' THEN excluded.base_branch ELSE chain_prs.base_branch END,
  merge_sha=CASE WHEN excluded.merge_sha<>'' THEN excluded.merge_sha ELSE chain_prs.merge_sha END,
  head_sha=CASE WHEN excluded.head_sha<>'' THEN excluded.head_sha ELSE chain_prs.head_sha END,
  state=CASE WHEN ?<>'' THEN excluded.state ELSE chain_prs.state END,
  updated_at=excluded.updated_at
RETURNING pr_id`
	stmt, err := wd_prepare(conn, upsert, []WD_Arg{owner, pr.chain_id, pr.repo_id, pr.number, pr.url, pr.title, pr.head_branch,
		pr.base_branch, state, pr.merge_sha, pr.source, at, at, pr.head_sha, pr.state})
	if err.code != .None do return {}, err
	pr_id := ""
	rc := sqlite3_step(stmt)
	if rc == SQLITE_ROW {
		pr_id = wd_column(stmt, 0)
		rc = sqlite3_step(stmt)
	}
	sqlite3_finalize(stmt)
	if rc != SQLITE_DONE || pr_id == "" do return {}, wd_error("could not add pull request")
	if pr.head_branch != "" {
		branch := strings.trim_prefix(pr.head_branch, "refs/heads/")
		// A PR opened from a task's branch before the task reported a worktree
		// or submitted (no row yet): start its row, so the PR links now.
		if _, rerr := wd_exec(conn, `INSERT OR IGNORE INTO task_delivery(task_id, owner_user_id, chain_id, project_id, repo_id, dest_ref,
  state, branch, source, observed_at, updated_at)
SELECT t.task_id, t.owner_user_id, t.chain_id, coalesce(ch.work_project_id,''), t.repo_id,
  CASE WHEN t.dest_ref<>'' THEN t.dest_ref ELSE coalesce(r.default_branch,'') END, 'working', 'heimdall/' || t.task_id, 'forge', ?, ?
FROM tasks t JOIN task_chains ch ON ch.chain_id=t.chain_id AND ch.owner_user_id=t.owner_user_id
LEFT JOIN repos r ON r.repo_id=t.repo_id AND r.owner_user_id=t.owner_user_id
WHERE t.owner_user_id=? AND t.chain_id=? AND t.repo_id<>'' AND t.repo_id=? AND t.task_id=CASE WHEN substr(?,1,9)='heimdall/' THEN substr(?,10) ELSE '' END`, at, at, owner, pr.chain_id, pr.repo_id, branch, branch); rerr.code != .None {
			return {}, rerr
		}
		if _, lerr := wd_exec(conn, `INSERT OR IGNORE INTO task_prs(pr_id, task_id, owner_user_id, how, created_at)
SELECT ?, d.task_id, d.owner_user_id, 'branch', ? FROM task_delivery d
WHERE d.owner_user_id=? AND d.chain_id=? AND d.branch=?`, pr_id, at, owner, pr.chain_id, branch); lerr.code != .None {
			return {}, lerr
		}
	}
	for t in task_ids {
		if _, lerr := wd_exec(conn, "INSERT OR IGNORE INTO task_prs(pr_id, task_id, owner_user_id, how, created_at) VALUES(?,?,?,'hand',?)", pr_id, t, owner, at); lerr.code != .None {
			return {}, lerr
		}
	}
	// Facts the link did not give, from the tasks: the repo, the base (their
	// destination) and, for a PR of one task, its branch.
	if _, ferr := wd_exec(conn, `UPDATE chain_prs SET
  repo_id=CASE WHEN repo_id='' THEN coalesce((SELECT d.repo_id FROM task_prs tp JOIN task_delivery d ON d.task_id=tp.task_id AND d.owner_user_id=tp.owner_user_id
    WHERE tp.pr_id=chain_prs.pr_id ORDER BY tp.created_at LIMIT 1), '') ELSE repo_id END,
  base_branch=CASE WHEN base_branch='' THEN coalesce((SELECT CASE WHEN d.dest_ref<>'' THEN d.dest_ref ELSE coalesce(r.default_branch,'') END
    FROM task_prs tp JOIN task_delivery d ON d.task_id=tp.task_id AND d.owner_user_id=tp.owner_user_id
    LEFT JOIN repos r ON r.repo_id=d.repo_id AND r.owner_user_id=d.owner_user_id
    WHERE tp.pr_id=chain_prs.pr_id AND (d.dest_ref<>'' OR coalesce(r.default_branch,'')<>'') ORDER BY tp.created_at LIMIT 1), '') ELSE base_branch END,
  head_branch=CASE WHEN head_branch='' AND (SELECT count(*) FROM task_prs tp WHERE tp.pr_id=chain_prs.pr_id)=1
    THEN coalesce((SELECT d.branch FROM task_prs tp JOIN task_delivery d ON d.task_id=tp.task_id AND d.owner_user_id=tp.owner_user_id
      WHERE tp.pr_id=chain_prs.pr_id LIMIT 1), '') ELSE head_branch END
WHERE pr_id=? AND owner_user_id=?`, pr_id, owner); ferr.code != .None {
		return {}, ferr
	}
	saved, gerr := dp_get(conn, owner, pr_id)
	if gerr.code != .None do return {}, gerr
	if herr := dp_follow_head(conn, owner, saved, at); herr.code != .None do return {}, herr
	if lerr := dp_land_merged(conn, owner, saved, at); lerr.code != .None do return {}, lerr
	return {pr=saved, tasks=dp_task_ids(saved)}, {}
}

// dp_follow_head moves the head of the tasks an open PR carries from its
// branch to the commit the forge reports, so pushes to the PR (during the
// lease or after a submit) show without a resubmit. Landed and hand-linked
// rows keep theirs; the merge still uses the reviewed submit head.
@(private="file")
dp_follow_head :: proc(conn: ^Conn, owner: string, pr: domain.Chain_PR, at: i64) -> domain.Domain_Error {
	if pr.head_sha == "" || (pr.state != "open" && pr.state != "draft") do return {}
	_, err := wd_exec(conn, `UPDATE task_delivery SET head_sha=?, updated_at=?
WHERE owner_user_id=? AND state NOT IN ('landed','no_changes') AND head_sha<>?
  AND task_id IN (SELECT task_id FROM task_prs WHERE pr_id=? AND owner_user_id=? AND how='branch')`, pr.head_sha, at, owner, pr.head_sha, pr.pr_id, owner)
	return err
}

dr_pr_chains :: proc(ctx: rawptr, owner, url, repo_id, head_branch: string) -> ([]string, domain.Domain_Error) {
	conn := (^Conn)(ctx)
	guard := tx_repository_enter()
	defer tx_repository_leave(guard)
	stmt, err := wd_prepare(conn, `SELECT chain_id FROM chain_prs WHERE owner_user_id=?1 AND url=?2
UNION SELECT d.chain_id FROM task_delivery d WHERE d.owner_user_id=?1 AND ?3<>'' AND ?4<>'' AND d.repo_id=?3 AND d.branch=?4
UNION SELECT t.chain_id FROM tasks t WHERE t.owner_user_id=?1 AND ?3<>'' AND t.repo_id=?3 AND t.task_id=CASE WHEN substr(?4,1,9)='heimdall/' THEN substr(?4,10) ELSE '' END
LIMIT 50`, []WD_Arg{owner, url, repo_id, head_branch})
	if err.code != .None do return nil, err
	defer sqlite3_finalize(stmt)
	out := make([dynamic]string, context.temp_allocator)
	for {
		rc := sqlite3_step(stmt)
		if rc == SQLITE_DONE do break
		if rc != SQLITE_ROW do return nil, wd_error("could not find the PR's chains")
		append(&out, wd_column(stmt, 0))
	}
	return out[:], {}
}

dr_list_prs :: proc(ctx: rawptr, owner, chain_id: string) -> ([]domain.Chain_PR, domain.Domain_Error) {
	conn := (^Conn)(ctx)
	guard := tx_repository_enter()
	defer tx_repository_leave(guard)
	if _, found, err := dp_one(conn, "SELECT 1 FROM task_chains WHERE chain_id=? AND owner_user_id=?", chain_id, owner); err.code != .None || !found {
		return nil, err if err.code != .None else dp_missing("task chain not found")
	}
	sql :: "SELECT " + DP_COLUMNS + " FROM chain_prs WHERE owner_user_id=? AND chain_id=? ORDER BY created_at, pr_id LIMIT 500"
	stmt, err := wd_prepare(conn, sql, []WD_Arg{owner, chain_id})
	if err.code != .None do return nil, err
	out := make([dynamic]domain.Chain_PR, context.temp_allocator)
	for {
		rc := sqlite3_step(stmt)
		if rc == SQLITE_DONE do break
		if rc != SQLITE_ROW { sqlite3_finalize(stmt); return nil, wd_error("could not list pull requests") }
		append(&out, dp_read(stmt))
	}
	sqlite3_finalize(stmt)
	for &pr in out {
		tasks, terr := dp_tasks(conn, owner, pr.pr_id)
		if terr.code != .None do return nil, terr
		pr.tasks = tasks
	}
	return out[:], {}
}

dr_update_pr :: proc(ctx: rawptr, owner, pr_id: string, u: domain.Chain_PR_Update, at: i64) -> (domain.Chain_PR_Change, domain.Domain_Error) {
	conn := (^Conn)(ctx)
	guard := tx_repository_enter(.Write)
	defer tx_repository_leave(guard)
	if _, err := dp_get(conn, owner, pr_id); err.code != .None do return {}, err
	_, err := wd_exec(conn, `UPDATE chain_prs SET
  title=CASE WHEN ?<>'' THEN ? ELSE title END, state=CASE WHEN ?<>'' THEN ? ELSE state END,
  merge_sha=CASE WHEN ?<>'' THEN ? ELSE merge_sha END, head_branch=CASE WHEN ?<>'' THEN ? ELSE head_branch END,
  base_branch=CASE WHEN ?<>'' THEN ? ELSE base_branch END, number=CASE WHEN ?>0 THEN ? ELSE number END, updated_at=?
WHERE pr_id=? AND owner_user_id=?`, u.title, u.title, u.state, u.state, u.merge_sha, u.merge_sha, u.head_branch, u.head_branch,
		u.base_branch, u.base_branch, u.number, u.number, at, pr_id, owner)
	if err.code != .None do return {}, err
	saved, gerr := dp_get(conn, owner, pr_id)
	if gerr.code != .None do return {}, gerr
	if lerr := dp_land_merged(conn, owner, saved, at); lerr.code != .None do return {}, lerr
	return {pr=saved, tasks=dp_task_ids(saved)}, {}
}

dr_remove_pr :: proc(ctx: rawptr, owner, pr_id: string) -> (domain.Chain_PR_Change, domain.Domain_Error) {
	conn := (^Conn)(ctx)
	guard := tx_repository_enter(.Write)
	defer tx_repository_leave(guard)
	pr, err := dp_get(conn, owner, pr_id)
	if err.code != .None do return {}, err
	if _, derr := wd_exec(conn, "DELETE FROM task_prs WHERE pr_id=? AND owner_user_id=?", pr_id, owner); derr.code != .None do return {}, derr
	if _, derr := wd_exec(conn, "DELETE FROM chain_prs WHERE pr_id=? AND owner_user_id=?", pr_id, owner); derr.code != .None do return {}, derr
	return {pr=pr, tasks=dp_task_ids(pr)}, {}
}

dr_link_pr_task :: proc(ctx: rawptr, owner, pr_id, task_id: string, at: i64) -> (domain.Chain_PR_Change, domain.Domain_Error) {
	conn := (^Conn)(ctx)
	guard := tx_repository_enter(.Write)
	defer tx_repository_leave(guard)
	pr, err := dp_get(conn, owner, pr_id)
	if err.code != .None do return {}, err
	if terr := dp_task_in_chain(conn, owner, pr.chain_id, task_id); terr.code != .None do return {}, terr
	if _, lerr := wd_exec(conn, "INSERT OR IGNORE INTO task_prs(pr_id, task_id, owner_user_id, how, created_at) VALUES(?,?,?,'hand',?)", pr_id, task_id, owner, at); lerr.code != .None {
		return {}, lerr
	}
	saved, gerr := dp_get(conn, owner, pr_id)
	if gerr.code != .None do return {}, gerr
	if lerr := dp_land_merged(conn, owner, saved, at); lerr.code != .None do return {}, lerr
	return {pr=saved, tasks=dp_task_ids(saved)}, {}
}

dr_unlink_pr_task :: proc(ctx: rawptr, owner, pr_id, task_id: string) -> (domain.Chain_PR_Change, domain.Domain_Error) {
	conn := (^Conn)(ctx)
	guard := tx_repository_enter(.Write)
	defer tx_repository_leave(guard)
	if _, err := dp_get(conn, owner, pr_id); err.code != .None do return {}, err
	n, derr := wd_exec(conn, "DELETE FROM task_prs WHERE pr_id=? AND task_id=? AND owner_user_id=?", pr_id, task_id, owner)
	if derr.code != .None do return {}, derr
	if n == 0 do return {}, dp_missing("the task is not in this pull request")
	saved, gerr := dp_get(conn, owner, pr_id)
	if gerr.code != .None do return {}, gerr
	return {pr=saved, tasks=dp_task_ids(saved, task_id)}, {}
}

// dr_update_repo edits a repo's name, default branch or URL. A URL another
// repo of the owner already has is a conflict.
dr_update_repo :: proc(ctx: rawptr, owner, repo_id: string, u: domain.Repo_Update, at: i64) -> (domain.Repo, domain.Domain_Error) {
	conn := (^Conn)(ctx)
	guard := tx_repository_enter(.Write)
	defer tx_repository_leave(guard)
	if _, found, err := dp_one(conn, "SELECT 1 FROM repos WHERE repo_id=? AND owner_user_id=?", repo_id, owner); err.code != .None || !found {
		return {}, err if err.code != .None else dp_missing("repo not found")
	}
	if u.url_norm != "" {
		_, taken, err := dp_one(conn, "SELECT 1 FROM repos WHERE owner_user_id=? AND remote_url_norm=? AND repo_id<>?", owner, u.url_norm, repo_id)
		if err.code != .None do return {}, err
		if taken do return {}, domain.domain_error(.Conflict, "another repo already has this URL")
	}
	_, err := wd_exec(conn, `UPDATE repos SET name=CASE WHEN ?<>'' THEN ? ELSE name END,
  default_branch=CASE WHEN ?<>'' THEN ? ELSE default_branch END,
  remote_url_norm=CASE WHEN ?<>'' THEN ? ELSE remote_url_norm END,
  clone_url=CASE WHEN ?<>'' THEN ? ELSE clone_url END, updated_at=?
WHERE repo_id=? AND owner_user_id=?`, u.name, u.name, u.default_branch, u.default_branch, u.url_norm, u.url_norm,
		u.clone_url, u.clone_url, at, repo_id, owner)
	if err.code != .None do return {}, err
	repos, lerr := dr_list_repos_locked(conn, owner, repo_id)
	if lerr.code != .None do return {}, lerr
	if len(repos) == 0 do return {}, dp_missing("repo not found")
	return repos[0], {}
}

@(private="file")
dr_list_repos_locked :: proc(conn: ^Conn, owner, repo_id: string) -> ([]domain.Repo, domain.Domain_Error) {
	sql :: `SELECT r.repo_id, r.name, r.vcs, r.remote_url_norm, r.default_branch, r.created_at, r.updated_at,
coalesce((SELECT group_concat(pr.project_id, ',') FROM project_repos pr WHERE pr.repo_id=r.repo_id AND pr.owner_user_id=r.owner_user_id), ''), r.clone_url
FROM repos r WHERE r.owner_user_id=? AND r.repo_id=?`
	stmt, err := wd_prepare(conn, sql, []WD_Arg{owner, repo_id})
	if err.code != .None do return nil, err
	defer sqlite3_finalize(stmt)
	out := make([dynamic]domain.Repo, context.temp_allocator)
	for sqlite3_step(stmt) == SQLITE_ROW {
		projects := wd_column(stmt, 7)
		ids := []string{}
		if projects != "" do ids = strings.split(projects, ",", context.temp_allocator)
		append(&out, domain.Repo{repo_id=wd_column(stmt,0), owner_user_id=owner, name=wd_column(stmt,1), vcs=wd_column(stmt,2),
			remote_url_norm=wd_column(stmt,3), default_branch=wd_column(stmt,4), created_at=sqlite3_column_int64(stmt,5),
			updated_at=sqlite3_column_int64(stmt,6), project_ids=ids, clone_url=wd_column(stmt,8)})
	}
	return out[:], {}
}

dr_unlink_project :: proc(ctx: rawptr, owner, repo_id, project_id: string) -> domain.Domain_Error {
	conn := (^Conn)(ctx)
	guard := tx_repository_enter(.Write)
	defer tx_repository_leave(guard)
	n, err := wd_exec(conn, "DELETE FROM project_repos WHERE owner_user_id=? AND repo_id=? AND project_id=?", owner, repo_id, project_id)
	if err.code != .None do return err
	if n == 0 do return dp_missing("the repo is not linked to this project")
	return {}
}

// dr_remove_repo deletes a repo no task uses. Tasks keep their repo until
// they are moved, so a repo in use is a conflict.
dr_remove_repo :: proc(ctx: rawptr, owner, repo_id: string) -> domain.Domain_Error {
	conn := (^Conn)(ctx)
	guard := tx_repository_enter(.Write)
	defer tx_repository_leave(guard)
	if _, found, err := dp_one(conn, "SELECT 1 FROM repos WHERE repo_id=? AND owner_user_id=?", repo_id, owner); err.code != .None || !found {
		return err if err.code != .None else dp_missing("repo not found")
	}
	used, found, err := dp_one(conn, "SELECT count(*) FROM tasks WHERE owner_user_id=? AND repo_id=?", owner, repo_id)
	if err.code != .None do return err
	if found && used != "0" do return domain.domain_error(.Conflict, strings.concatenate({used, " task(s) use this repo: move them to another repo first"}, context.temp_allocator))
	if _, derr := wd_exec(conn, "DELETE FROM machine_repos WHERE owner_user_id=? AND repo_id=?", owner, repo_id); derr.code != .None do return derr
	if _, derr := wd_exec(conn, "UPDATE chain_prs SET repo_id='' WHERE owner_user_id=? AND repo_id=?", owner, repo_id); derr.code != .None do return derr
	_, derr := wd_exec(conn, "DELETE FROM repos WHERE repo_id=? AND owner_user_id=?", repo_id, owner)
	return derr
}

// dr_chains_delivery_counts counts each chain's rows by shown state (in_pr
// while an open or draft PR carries a not-landed row), for list views.
dr_chains_delivery_counts :: proc(ctx: rawptr, owner: string, chain_ids: []string) -> (map[string][]domain.Delivery_State_Count, domain.Domain_Error) {
	conn := (^Conn)(ctx)
	out := make(map[string][]domain.Delivery_State_Count, len(chain_ids), context.temp_allocator)
	if len(chain_ids) == 0 do return out, {}
	guard := tx_repository_enter()
	defer tx_repository_leave(guard)
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, `SELECT d.chain_id,
  CASE WHEN d.state IN ('working','not_pushed','pushed','attention') AND EXISTS(SELECT 1 FROM task_prs tp
    JOIN chain_prs p ON p.pr_id=tp.pr_id AND p.owner_user_id=tp.owner_user_id
    WHERE tp.task_id=d.task_id AND tp.owner_user_id=d.owner_user_id AND p.state IN ('open','draft')) THEN 'in_pr' ELSE d.state END AS shown,
  count(*) FROM task_delivery d WHERE d.owner_user_id=? AND d.chain_id IN (`)
	args := make([dynamic]WD_Arg, 0, len(chain_ids) + 1, context.temp_allocator)
	append(&args, owner)
	for id, i in chain_ids {
		if i > 0 do strings.write_byte(&b, ',')
		strings.write_byte(&b, '?')
		append(&args, id)
	}
	strings.write_string(&b, ") GROUP BY 1, 2 ORDER BY 1, 2")
	sql := strings.clone_to_cstring(strings.to_string(b), context.temp_allocator)
	stmt, err := wd_prepare(conn, sql, args[:])
	if err.code != .None do return out, err
	defer sqlite3_finalize(stmt)
	lists := make(map[string][dynamic]domain.Delivery_State_Count, len(chain_ids), context.temp_allocator)
	for {
		rc := sqlite3_step(stmt)
		if rc == SQLITE_DONE do break
		if rc != SQLITE_ROW do return out, wd_error("could not count chain delivery")
		chain := wd_column(stmt, 0)
		list := lists[chain] or_else make([dynamic]domain.Delivery_State_Count, context.temp_allocator)
		append(&list, domain.Delivery_State_Count{state=wd_column(stmt,1), tasks=sqlite3_column_int64(stmt,2)})
		lists[chain] = list
	}
	for chain, list in lists do out[chain] = list[:]
	return out, {}
}

// delivery_folder_dest is a chain folder's destination as a branch name.
delivery_folder_dest :: proc(ref: string) -> string {
	r := strings.trim_space(ref)
	for p in ([]string{"refs/heads/", "refs/remotes/origin/", "origin/"}) {
		if strings.has_prefix(r, p) do return r[len(p):]
	}
	return r
}

// dr_adopt_folder makes a Git chain folder a repo, as migration 372 did for
// folders that existed then: the repo with the folder's remote when it is
// known, else a local-only repo whose clone_url is the folder. The folder is
// recorded as the machine's linked clone, the chain's project gets the repo,
// and the chain's tasks without a repo take it and the folder's destination.
dr_adopt_folder :: proc(ctx: rawptr, owner, chain_id, bridge_id, path, destination_ref, remote_norm, clone_url: string, at: i64) -> (string, domain.Domain_Error) {
	conn := (^Conn)(ctx)
	guard := tx_repository_enter(.Write)
	defer tx_repository_leave(guard)
	folder := strings.trim_right(strings.trim_space(path), "/")
	if folder == "" do return "", wd_error("empty folder")
	repo_id := ""
	found := false
	err: domain.Domain_Error
	if remote_norm != "" {
		repo_id, found, err = dp_one(conn, "SELECT repo_id FROM repos WHERE owner_user_id=? AND remote_url_norm=?", owner, remote_norm)
	} else {
		repo_id, found, err = dp_one(conn, "SELECT repo_id FROM repos WHERE owner_user_id=? AND remote_url_norm='' AND clone_url=? ORDER BY created_at, repo_id LIMIT 1", owner, folder)
	}
	if err.code != .None do return "", err
	if !found {
		name := folder[strings.last_index_byte(folder, '/') + 1:]
		clone := folder
		if remote_norm != "" {
			rest := remote_norm[strings.index(remote_norm, "://") + 3:]
			name = rest[strings.index_byte(rest, '/') + 1:]
			clone = clone_url if clone_url != "" else remote_norm
		}
		if name == "" do name = folder
		repo_id, found, err = dp_one(conn, `INSERT INTO repos(repo_id, owner_user_id, name, vcs, remote_url_norm, default_branch, created_at, updated_at, clone_url)
VALUES('repo_' || lower(hex(randomblob(8))), ?, ?, 'git', ?, '', ?, ?, ?) RETURNING repo_id`, owner, name, remote_norm, at, at, clone)
		if err.code != .None || !found do return "", err if err.code != .None else wd_error("could not add the folder's repo")
	}
	if bridge_id != "" {
		if _, merr := wd_exec(conn, `INSERT INTO machine_repos(owner_user_id, bridge_id, repo_id, path, kind, seen_at) VALUES(?,?,?,?,'linked',?)
ON CONFLICT(owner_user_id, bridge_id, repo_id) DO UPDATE SET path=excluded.path, kind='linked', seen_at=excluded.seen_at`, owner, bridge_id, repo_id, folder, at); merr.code != .None {
			return "", merr
		}
	}
	if _, perr := wd_exec(conn, `INSERT OR IGNORE INTO project_repos(owner_user_id, project_id, repo_id, created_at)
SELECT ch.owner_user_id, ch.work_project_id, ?, ? FROM task_chains ch
WHERE ch.chain_id=? AND ch.owner_user_id=? AND ch.work_project_id<>''
  AND EXISTS(SELECT 1 FROM projects p WHERE p.project_id=ch.work_project_id AND p.owner_user_id=ch.owner_user_id)`, repo_id, at, chain_id, owner); perr.code != .None {
		return "", perr
	}
	// Finished tasks keep no repo: their work ran before the folder was there.
	_, terr := wd_exec(conn, "UPDATE tasks SET repo_id=?, dest_ref=? WHERE chain_id=? AND owner_user_id=? AND repo_id='' AND state NOT IN ('done','cancelled')",
		repo_id, delivery_folder_dest(destination_ref), chain_id, owner)
	return repo_id, terr
}
