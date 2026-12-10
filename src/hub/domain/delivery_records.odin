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
