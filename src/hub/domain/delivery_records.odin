package domain

// Delivery records: a repo the hub knows about, a task's chosen repo and
// destination, and one row of delivery facts per task with a repo.

DELIVERY_STATES :: [?]string{"working", "no_changes", "uncommitted", "not_pushed", "pushed", "landed", "attention"}

Repo :: struct {
	repo_id:         string `json:"repo_id"`,
	owner_user_id:   string `json:"-"`,
	name:            string `json:"name"`,
	vcs:             string `json:"vcs"`,
	remote_url_norm: string `json:"remote_url"`,
	clone_url:       string `json:"clone_url"`,
	default_branch:  string `json:"default_branch"`,
	project_ids:     []string `json:"project_ids"`,
	created_at:      i64 `json:"created_at"`,
	updated_at:      i64 `json:"updated_at"`,
}

Task_Repo :: struct {
	task_id:  string `json:"task_id"`,
	chain_id: string `json:"chain_id"`,
	repo_id:  string `json:"repo_id"`,
	dest_ref: string `json:"dest_ref"`,
}

Task_Delivery :: struct {
	task_id:       string `json:"task_id"`,
	chain_id:      string `json:"chain_id"`,
	project_id:    string `json:"project_id"`,
	repo_id:       string `json:"repo_id"`,
	dest_ref:      string `json:"dest_ref"`,
	bridge_id:     string `json:"bridge_id"`,
	attempt:       i64 `json:"attempt"`,
	worktree:      string `json:"worktree"`,
	worktree_path: string `json:"worktree_path"`,
	branch:        string `json:"branch"`,
	state:         string `json:"state"`,
	base_sha:      string `json:"base_sha"`,
	head_sha:      string `json:"head_sha"`,
	commits_n:     i64 `json:"commits"`,
	files_n:       i64 `json:"files"`,
	adds:          i64 `json:"adds"`,
	dels:          i64 `json:"dels"`,
	landed_sha:    string `json:"landed_sha"`,
	landed_via:    string `json:"landed_via"`,
	landed_at:     i64 `json:"landed_at"`,
	source:        string `json:"source"`,
	observed_at:   i64 `json:"observed_at"`,
	note:          string `json:"note"`,
	updated_at:    i64 `json:"updated_at"`,
	// Read-time facts: the PR that carries the task (open first, then the
	// latest), and the state to show ("in_pr" while that PR is open and the
	// work is not landed yet; otherwise state).
	pr:            Maybe(Task_PR_Ref) `json:"pr"`,
	shown_state:   string `json:"shown_state"`,
}

DELIVERY_PR_STATES :: [?]string{"open", "draft", "merged", "closed"}

// Task_PR_Ref is the PR shown on a task.
Task_PR_Ref :: struct {
	pr_id:  string `json:"pr_id"`,
	number: i64 `json:"number"`,
	url:    string `json:"url"`,
	title:  string `json:"title"`,
	state:  string `json:"state"`,
}

Chain_PR_Task :: struct {
	task_id: string `json:"task_id"`,
	how:     string `json:"how"`, // hand | branch
}

// Chain_PR is a pull request added to a chain.
Chain_PR :: struct {
	pr_id:       string `json:"pr_id"`,
	chain_id:    string `json:"chain_id"`,
	repo_id:     string `json:"repo_id"`,
	number:      i64 `json:"number"`,
	url:         string `json:"url"`,
	title:       string `json:"title"`,
	head_branch: string `json:"head_branch"`,
	base_branch: string `json:"base_branch"`,
	state:       string `json:"state"`,
	merge_sha:   string `json:"merge_sha"`,
	head_sha:    string `json:"head_sha"`, // the head branch commit the forge last reported
	source:      string `json:"source"`,
	tasks:       []Chain_PR_Task `json:"tasks"`,
	created_at:  i64 `json:"created_at"`,
	updated_at:  i64 `json:"updated_at"`,
}

// Chain_PR_Update changes a PR; empty fields keep their value.
Chain_PR_Update :: struct {
	title, state, merge_sha, head_branch, base_branch: string,
	number: i64,
}

// Chain_PR_Change is what a PR write touched: the PR and every task whose
// delivery view changed (for delivery_changed events).
Chain_PR_Change :: struct {
	pr:    Chain_PR,
	tasks: []string,
}

// Repo_Update changes a repo's record; empty fields keep their value.
Repo_Update :: struct {
	name, default_branch, url_norm, clone_url: string,
}

Delivery_State_Count :: struct {
	state: string `json:"state"`,
	tasks: i64 `json:"tasks"`,
}

Chain_Delivery_Rows :: struct {
	chain_id: string `json:"chain_id"`,
	counts:   []Delivery_State_Count `json:"counts"`,
	tasks:    []Task_Delivery `json:"tasks"`,
}

// Delivery_Submit_Facts is what an accepted submit tells the hub, parsed
// from the bridge's vcs facet.
Delivery_Submit_Facts :: struct {
	owner, task, bridge: string,
	attempt:             i64,
	head, base, branch, worktree_path: string,
	dirty, pushed, pushed_known: bool,
	commits_n, files_n, adds, dels: i64,
	at:                  i64,
}

// Task_Repo_Info is what a lease needs to place a repo task: the repo and
// the destination already resolved (task override, else repo default).
Task_Repo_Info :: struct {
	repo_id:    string `json:"repo_id"`,
	name:       string `json:"name"`,
	vcs:        string `json:"vcs"`,
	remote_url: string `json:"remote_url"`,
	clone_url:  string `json:"clone_url"`,
	dest:       string `json:"dest"`,
}

// Delivery_Worktree_Report is the task machine's report on the worktree.
Delivery_Worktree_Report :: struct {
	task_id:  string `json:"task_id"`,
	state:    string `json:"state"`, // preparing | ready | failed | missing
	path:     string `json:"path"`,
	branch:   string `json:"branch"`,
	base_sha: string `json:"base_sha"`,
	detail:   string `json:"detail"`,
	// The clone the worktree was made from, for machine_repos (information only).
	clone_path: string `json:"clone_path"`,
	clone_kind: string `json:"clone_kind"`, // managed | linked
	clone_origin_url: string `json:"clone_origin_url"`,
	// The clone's default branch (origin's HEAD), so a repo known only as a
	// folder learns where tasks land by default.
	default_branch: string `json:"default_branch"`,
}

// Delivery_Refresh_Facts is what the task's machine sees now (delivery_probe
// refresh); the hub folds it into the task's row.
Delivery_Refresh_Facts :: struct {
	task_id:       string `json:"task_id"`,
	state:         string `json:"state"`,
	head:          string `json:"head"`,
	base:          string `json:"base"`,
	dest_tip:      string `json:"dest_tip"`,
	commits:       i64 `json:"commits"`,
	files:         i64 `json:"files"`,
	adds:          i64 `json:"adds"`,
	dels:          i64 `json:"dels"`,
	dirty:         bool `json:"dirty"`,
	worktree:      string `json:"worktree"`, // ready | missing | none
	worktree_path: string `json:"worktree_path"`,
	landed_sha:    string `json:"landed_sha"`,
	landed_via:    string `json:"landed_via"`, // ancestry | patch
	pushed:        bool `json:"pushed"`,
	note:          string `json:"note"`,
	clone_path:    string `json:"clone_path"`,
	clone_kind:    string `json:"clone_kind"`,
	clone_origin_url: string `json:"clone_origin_url"`,
	// The clone's default branch (origin's HEAD), so a repo known only as a
	// folder learns where tasks land by default.
	default_branch: string `json:"default_branch"`,
}

// Machine_Repo: a machine reported holding a clone of the repo. Information
// for choosing where to run work; never used for decisions.
Machine_Repo :: struct {
	bridge_id: string `json:"bridge_id"`,
	repo_id:   string `json:"repo_id"`,
	path:      string `json:"path"`,
	kind:      string `json:"kind"`,
	seen_at:   i64 `json:"seen_at"`,
}
