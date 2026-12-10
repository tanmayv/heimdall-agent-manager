package iface

import domain "odin_test:hub/domain"

// Every call is scoped to the owner; a missing or foreign row is Not_Found.
Delivery_Records_Repository :: struct {
	ctx: rawptr,
	create_repo:    proc(ctx: rawptr, repo: domain.Repo, project_id: string) -> (domain.Repo, domain.Domain_Error),
	list_repos:     proc(ctx: rawptr, owner, project_id: string) -> ([]domain.Repo, domain.Domain_Error),
	link_project:   proc(ctx: rawptr, owner, repo_id, project_id: string, at: i64) -> domain.Domain_Error,
	set_task_repo:  proc(ctx: rawptr, owner, task_id, repo_id, dest_ref: string) -> (domain.Task_Repo, domain.Domain_Error),
	task_delivery:  proc(ctx: rawptr, owner, task_id: string) -> (domain.Task_Delivery, bool, domain.Domain_Error),
	chain_delivery: proc(ctx: rawptr, owner, chain_id: string) -> (domain.Chain_Delivery_Rows, domain.Domain_Error),
	// Runs inside the submit's unit of work. A task without a repo is a no-op.
	record_submit:  proc(ctx: rawptr, facts: domain.Delivery_Submit_Facts) -> domain.Domain_Error,
	// The repo and resolved destination of a task; found=false without one.
	task_repo:      proc(ctx: rawptr, owner, task_id: string) -> (domain.Task_Repo_Info, bool, domain.Domain_Error),
	// The task machine's worktree state. Creates the row (state working) if needed.
	record_worktree: proc(ctx: rawptr, owner, bridge_id: string, report: domain.Delivery_Worktree_Report, at: i64) -> (chain_id: string, err: domain.Domain_Error),
	// Merge outcome from the hub's own merge: landed, or attention with a note.
	record_merge:   proc(ctx: rawptr, owner, task_id, bridge_id, outcome, sha, note: string, at: i64, worktree_gone := false) -> domain.Domain_Error,
	// What the task's machine sees now. Never moves a landed row back for the
	// same head, and keeps an attention note until the work lands.
	record_refresh: proc(ctx: rawptr, owner, bridge_id: string, facts: domain.Delivery_Refresh_Facts, at: i64) -> (chain_id: string, err: domain.Domain_Error),
	// A machine reported holding a clone of the repo (information only).
	record_machine_repo: proc(ctx: rawptr, owner, bridge_id, repo_id, path, kind: string, at: i64) -> domain.Domain_Error,
	list_machine_repos:  proc(ctx: rawptr, owner, repo_id: string) -> ([]domain.Machine_Repo, domain.Domain_Error),
	// The machine reported it holds no clone of the repo any more.
	forget_machine_repo: proc(ctx: rawptr, owner, bridge_id, repo_id: string) -> domain.Domain_Error,
	// Pull requests in a chain. Every write returns the PR and the tasks whose
	// delivery view changed; a PR marked merged lands its tasks (via pr).
	add_pr:         proc(ctx: rawptr, owner: string, pr: domain.Chain_PR, task_ids: []string, at: i64) -> (domain.Chain_PR_Change, domain.Domain_Error),
	list_prs:       proc(ctx: rawptr, owner, chain_id: string) -> ([]domain.Chain_PR, domain.Domain_Error),
	// The chains a forge PR belongs to: those already listing its URL, and those
	// with a task on its head branch in the repo.
	pr_chains:      proc(ctx: rawptr, owner, url, repo_id, head_branch: string) -> ([]string, domain.Domain_Error),
	update_pr:      proc(ctx: rawptr, owner, pr_id: string, u: domain.Chain_PR_Update, at: i64) -> (domain.Chain_PR_Change, domain.Domain_Error),
	remove_pr:      proc(ctx: rawptr, owner, pr_id: string) -> (domain.Chain_PR_Change, domain.Domain_Error),
	link_pr_task:   proc(ctx: rawptr, owner, pr_id, task_id: string, at: i64) -> (domain.Chain_PR_Change, domain.Domain_Error),
	unlink_pr_task: proc(ctx: rawptr, owner, pr_id, task_id: string) -> (domain.Chain_PR_Change, domain.Domain_Error),
	// Repo edits.
	update_repo:    proc(ctx: rawptr, owner, repo_id: string, u: domain.Repo_Update, at: i64) -> (domain.Repo, domain.Domain_Error),
	unlink_project: proc(ctx: rawptr, owner, repo_id, project_id: string) -> domain.Domain_Error,
	remove_repo:    proc(ctx: rawptr, owner, repo_id: string) -> domain.Domain_Error,
	// Counts by shown state for each of the chains (list views).
	// A Git chain folder becomes a repo (see migration 372); returns its repo.
	adopt_folder: proc(ctx: rawptr, owner, chain_id, bridge_id, path, destination_ref, remote_norm, clone_url: string, at: i64) -> (string, domain.Domain_Error),
	chains_delivery_counts: proc(ctx: rawptr, owner: string, chain_ids: []string) -> (map[string][]domain.Delivery_State_Count, domain.Domain_Error),
}
