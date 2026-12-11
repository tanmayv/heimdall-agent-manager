package domain

import "core:encoding/json"
import "core:strings"

// A project with no folder is launched in a checkout of its primary repo. The
// instance's project_path then carries the repo instead of a folder:
// PROJECT_REPO_PATH_PREFIX followed by Project_Repo_Path as JSON. The Bridge
// turns it into a real folder at launch: the machine's own checkout of the
// repo if one is linked, else a worktree of its managed clone.
PROJECT_REPO_PATH_PREFIX :: "heimdall-repo:"

Project_Repo_Path :: struct {
	repo_id:    string `json:"repo_id"`,
	name:       string `json:"name"`,
	vcs:        string `json:"vcs"`,
	remote_url: string `json:"remote_url"`,
	clone_url:  string `json:"clone_url"`,
	dest:       string `json:"dest"`,
}

project_repo_launch_path :: proc(repo: Repo, allocator := context.allocator) -> string {
	body, err := json.marshal(Project_Repo_Path{repo_id = repo.repo_id, name = repo.name, vcs = repo.vcs,
		remote_url = repo.remote_url_norm, clone_url = repo.clone_url, dest = repo.default_branch}, allocator = context.temp_allocator)
	if err != nil do return ""
	return strings.concatenate({PROJECT_REPO_PATH_PREFIX, string(body)}, allocator)
}

project_path_is_repo :: proc(path: string) -> bool {
	return strings.has_prefix(path, PROJECT_REPO_PATH_PREFIX)
}

// project_path_display: a folder as it is; a repo path as "a checkout of <name>".
project_path_display :: proc(path: string, allocator := context.temp_allocator) -> string {
	if !project_path_is_repo(path) do return path
	r: Project_Repo_Path
	if json.unmarshal(transmute([]u8)path[len(PROJECT_REPO_PATH_PREFIX):], &r, allocator = context.temp_allocator) != nil || r.name == "" do return ""
	return strings.concatenate({"a checkout of ", r.name}, allocator)
}
