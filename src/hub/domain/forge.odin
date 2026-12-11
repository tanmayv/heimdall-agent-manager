package domain

// Forge_GitHub_Installation is one GitHub App installation a user linked.
// The same installation may be linked by several users; each sees only
// their own repos' PRs move.
Forge_GitHub_Installation :: struct {
	owner_user_id:        string,
	installation_id:      i64,
	account_login:        string,
	account_type:         string,
	repository_selection: string,
	created_at:           i64,
	updated_at:           i64,
}

// Forge_PR_Event is a pull_request webhook reduced to what delivery uses.
Forge_PR_Event :: struct {
	installation_id: i64,
	action:          string, // opened | reopened | closed | edited | synchronize | converted_to_draft | ready_for_review
	repo_urls:       [3]string, // html, clone (https) and ssh URLs of the base repo
	number:          i64,
	url:             string, // the PR's html_url
	title:           string,
	head_branch:     string,
	head_sha:        string, // the head branch commit (lowercase hex), "" when invalid
	head_repo_is_base: bool, // a fork's branch is never a task branch
	base_branch:     string,
	state:           string, // open | draft | merged | closed (Chain_PR states)
	merge_sha:       string,
}
