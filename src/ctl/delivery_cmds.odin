package main

import "core:fmt"
import httpc "odin_test:lib/httpc"

// Delivery records commands (hub mode):
//   ham-ctl hub repos list [--project-id <id>]
//   ham-ctl hub repos add (--url <remote> | --name <name>) [--name <name>] [--vcs git|jj] [--default-branch <b>] [--project-id <id>]
//   ham-ctl hub repos link --repo-id <id> --project-id <id>
//   ham-ctl hub repos assign --task-id <id> (--repo-id <id> [--dest <branch>] | --clear)
//   ham-ctl hub delivery task --task-id <id>
//   ham-ctl hub delivery chain --chain-id <id>

Ctl_Repo_Create_Body :: struct {
	name:           string `json:"name,omitempty"`,
	url:            string `json:"url,omitempty"`,
	vcs:            string `json:"vcs,omitempty"`,
	default_branch: string `json:"default_branch,omitempty"`,
	project_id:     string `json:"project_id,omitempty"`,
}

CTL_REPOS_USAGE :: `usage:
  ham-ctl hub repos list [--project-id <id>]
  ham-ctl hub repos add (--url <remote> | --name <name>) [--name <name>] [--vcs git|jj] [--default-branch <branch>] [--project-id <id>]
  ham-ctl hub repos link --repo-id <id> --project-id <id>
  ham-ctl hub repos assign --task-id <id> (--repo-id <id> [--dest <branch>] | --clear)`

CTL_DELIVERY_USAGE :: `usage:
  ham-ctl hub delivery task --task-id <id>
  ham-ctl hub delivery chain --chain-id <id>`

// ctl_repos_request builds the hub request for a repos action. Pure, so the
// flag handling is testable without a hub.
ctl_repos_request :: proc(action: string, args: []string) -> (Ctl_Request, bool) {
	switch action {
	case "", "list":
		query := ctl_query_make()
		ctl_query_add(&query, "project_id", option_value(args, "--project-id", ""))
		return {method = .GET, path = ctl_api("repos"), query = query[:]}, true
	case "add":
		body := Ctl_Repo_Create_Body{
			name = option_value(args, "--name", ""), url = option_value(args, "--url", ""),
			vcs = option_value(args, "--vcs", ""), default_branch = option_value(args, "--default-branch", ""),
			project_id = option_value(args, "--project-id", ""),
		}
		if body.name == "" && body.url == "" do return {}, false
		return {method = .POST, path = ctl_api("repos"), body = httpc.json_body(body)}, true
	case "link":
		repo, project := option_value(args, "--repo-id", ""), option_value(args, "--project-id", "")
		if repo == "" || project == "" do return {}, false
		return {method = .POST, path = ctl_api("repos", repo, "projects"), body = httpc.json_body(struct { project_id: string }{project})}, true
	case "assign":
		task := option_value(args, "--task-id", "")
		repo, dest := option_value(args, "--repo-id", ""), option_value(args, "--dest", "")
		clear := has_flag(args, "--clear")
		if task == "" || (clear == (repo != "")) || (clear && dest != "") do return {}, false
		return {method = .PUT, path = ctl_api("tasks", task, "repo"), body = httpc.json_body(struct { repo_id, dest_ref: string }{repo, dest})}, true
	}
	return {}, false
}

ctl_delivery_request :: proc(action: string, args: []string) -> (Ctl_Request, bool) {
	switch action {
	case "task":
		task := option_value(args, "--task-id", "")
		if task == "" do return {}, false
		return {method = .GET, path = ctl_api("delivery", "tasks", task)}, true
	case "chain":
		chain := option_value(args, "--chain-id", "")
		if chain == "" do return {}, false
		return {method = .GET, path = ctl_api("delivery", "chains", chain)}, true
	}
	return {}, false
}

ctl_hub_repos :: proc(hub: Ctl_Hub, action: string, args: []string) {
	req, ok := ctl_repos_request(action, args)
	if !ok { fmt.println(CTL_REPOS_USAGE); return }
	ctl_hub_request(hub, req)
}

ctl_hub_delivery :: proc(hub: Ctl_Hub, action: string, args: []string) {
	req, ok := ctl_delivery_request(action, args)
	if !ok { fmt.println(CTL_DELIVERY_USAGE); return }
	ctl_hub_request(hub, req)
}
