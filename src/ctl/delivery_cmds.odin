package main

import "core:fmt"
import "core:encoding/json"
import "core:os"
import "core:path/filepath"
import "core:strconv"
import "core:strings"
import cfg_lib "odin_test:lib/config"
import httpc "odin_test:lib/httpc"

// Delivery records commands (hub mode):
//   ham-ctl hub repos list [--project-id <id>]
//   ham-ctl hub repos add (--url <remote> | --name <name>) [--name <name>] [--vcs git|jj] [--default-branch <b>] [--project-id <id>]
//   ham-ctl hub repos link --repo-id <id> --project-id <id>
//   ham-ctl hub repos assign --task-id <id> (--repo-id <id> [--dest <branch>] | --clear)
//   ham-ctl hub delivery task --task-id <id>
//   ham-ctl hub delivery chain --chain-id <id>
//   ham-ctl hub delivery commits (--task-id <id> | --chain-id <id>)
//   ham-ctl hub delivery files|refresh|doctor|branches --task-id <id> [--bridge-id <id>]
//   ham-ctl hub delivery diff --task-id <id> --path <file>
//   ham-ctl hub repos machines --repo-id <id>
//   ham-ctl hub repos update --repo-id <id> [--name <n>] [--default-branch <b>] [--url <remote>]
//   ham-ctl hub repos unlink --repo-id <id> --project-id <id>
//   ham-ctl hub repos remove --repo-id <id>
//   ham-ctl hub delivery pr list --chain-id <id>
//   ham-ctl hub delivery pr add --chain-id <id> --url <pr link> [--task-ids a,b] [--title t] [--head b] [--base b] [--state s] [--repo-id id]
//   ham-ctl hub delivery pr link|unlink --pr-id <id> --task-id <id>
//   ham-ctl hub delivery pr set --pr-id <id> [--state open|draft|merged|closed] [--merge-sha <sha>] [--title t] [--number n]
//   ham-ctl hub delivery pr remove --pr-id <id>
//   ham-ctl hub delivery pr open --task-id <id>    the link that opens a PR for the task's branch
// Agents run the same commands without "hub" (relayed with their instance token).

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
  ham-ctl hub repos assign --task-id <id> (--repo-id <id> [--dest <branch>] | --clear)
  ham-ctl hub repos machines --repo-id <id>
  ham-ctl hub repos update --repo-id <id> [--name <name>] [--default-branch <branch>] [--url <remote>]
  ham-ctl hub repos unlink --repo-id <id> --project-id <id>
  ham-ctl hub repos remove --repo-id <id>`

CTL_DELIVERY_USAGE :: `usage:
  ham-ctl hub delivery task --task-id <id>
  ham-ctl hub delivery chain --chain-id <id>
  ham-ctl hub delivery commits (--task-id <id> | --chain-id <id>)
  ham-ctl hub delivery files|refresh|doctor|branches --task-id <id> [--bridge-id <id>]
  ham-ctl hub delivery diff --task-id <id> --path <file>
  ham-ctl hub delivery pr list --chain-id <id>
  ham-ctl hub delivery pr add --chain-id <id> --url <pr link> [--task-ids <a,b>] [--title <t>] [--head <branch>] [--base <branch>] [--state open|draft|merged|closed] [--repo-id <id>]
  ham-ctl hub delivery pr link|unlink --pr-id <id> --task-id <id>
  ham-ctl hub delivery pr set --pr-id <id> [--state open|draft|merged|closed] [--merge-sha <sha>] [--title <t>] [--number <n>]
  ham-ctl hub delivery pr remove --pr-id <id>
  ham-ctl hub delivery pr open --task-id <id>
A PR marked merged lands its tasks. While a PR is open, its pushed tasks show "In PR".`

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
	case "machines":
		repo := option_value(args, "--repo-id", "")
		if repo == "" do return {}, false
		return {method = .GET, path = ctl_api("repos", repo, "machines")}, true
	case "assign":
		task := option_value(args, "--task-id", "")
		repo, dest := option_value(args, "--repo-id", ""), option_value(args, "--dest", "")
		clear := has_flag(args, "--clear")
		if task == "" || (clear == (repo != "")) || (clear && dest != "") do return {}, false
		return {method = .PUT, path = ctl_api("tasks", task, "repo"), body = httpc.json_body(struct { repo_id, dest_ref: string }{repo, dest})}, true
	case "update":
		repo := option_value(args, "--repo-id", "")
		body := Ctl_Repo_Update_Body{name = option_value(args, "--name", ""), default_branch = option_value(args, "--default-branch", ""), url = option_value(args, "--url", "")}
		if repo == "" || (body.name == "" && body.default_branch == "" && body.url == "") do return {}, false
		return {method = .PATCH, path = ctl_api("repos", repo), body = httpc.json_body(body)}, true
	case "unlink":
		repo, project := option_value(args, "--repo-id", ""), option_value(args, "--project-id", "")
		if repo == "" || project == "" do return {}, false
		return {method = .DELETE, path = ctl_api("repos", repo, "projects", project)}, true
	case "remove":
		repo := option_value(args, "--repo-id", "")
		if repo == "" do return {}, false
		return {method = .DELETE, path = ctl_api("repos", repo)}, true
	}
	return {}, false
}

Ctl_Repo_Update_Body :: struct {
	name:           string `json:"name,omitempty"`,
	default_branch: string `json:"default_branch,omitempty"`,
	url:            string `json:"url,omitempty"`,
}

Ctl_Pr_Add_Body :: struct {
	url:         string `json:"url"`,
	title:       string `json:"title,omitempty"`,
	repo_id:     string `json:"repo_id,omitempty"`,
	head_branch: string `json:"head_branch,omitempty"`,
	base_branch: string `json:"base_branch,omitempty"`,
	state:       string `json:"state,omitempty"`,
	task_ids:    []string `json:"task_ids,omitempty"`,
}

Ctl_Pr_Set_Body :: struct {
	title:     string `json:"title,omitempty"`,
	state:     string `json:"state,omitempty"`,
	merge_sha: string `json:"merge_sha,omitempty"`,
	number:    i64 `json:"number,omitempty"`,
}

// ctl_delivery_pr_request builds the request for "delivery pr <sub>". Pure.
ctl_delivery_pr_request :: proc(sub: string, args: []string) -> (Ctl_Request, bool) {
	pr, task := option_value(args, "--pr-id", ""), option_value(args, "--task-id", "")
	switch sub {
	case "list":
		chain := option_value(args, "--chain-id", "")
		if chain == "" do return {}, false
		return {method = .GET, path = ctl_api("delivery", "chains", chain, "prs")}, true
	case "add":
		chain := option_value(args, "--chain-id", "")
		body := Ctl_Pr_Add_Body{url = option_value(args, "--url", ""), title = option_value(args, "--title", ""),
			repo_id = option_value(args, "--repo-id", ""), head_branch = option_value(args, "--head", ""),
			base_branch = option_value(args, "--base", ""), state = option_value(args, "--state", "")}
		if chain == "" || body.url == "" do return {}, false
		if ids := option_value(args, "--task-ids", ""); ids != "" {
			list := make([dynamic]string, context.temp_allocator)
			for id in strings.split(ids, ",", context.temp_allocator) do if strings.trim_space(id) != "" do append(&list, strings.trim_space(id))
			body.task_ids = list[:]
		}
		return {method = .POST, path = ctl_api("delivery", "chains", chain, "prs"), body = httpc.json_body(body)}, true
	case "link":
		if pr == "" || task == "" do return {}, false
		return {method = .POST, path = ctl_api("delivery", "prs", pr, "tasks"), body = httpc.json_body(struct { task_id: string }{task})}, true
	case "unlink":
		if pr == "" || task == "" do return {}, false
		return {method = .DELETE, path = ctl_api("delivery", "prs", pr, "tasks", task)}, true
	case "set":
		body := Ctl_Pr_Set_Body{title = option_value(args, "--title", ""), state = option_value(args, "--state", ""), merge_sha = option_value(args, "--merge-sha", "")}
		if n := option_value(args, "--number", ""); n != "" {
			v, ok := strconv.parse_i64(n)
			if !ok || v <= 0 do return {}, false
			body.number = v
		}
		if pr == "" || (body.title == "" && body.state == "" && body.merge_sha == "" && body.number == 0) do return {}, false
		return {method = .PATCH, path = ctl_api("delivery", "prs", pr), body = httpc.json_body(body)}, true
	case "remove":
		if pr == "" do return {}, false
		return {method = .DELETE, path = ctl_api("delivery", "prs", pr)}, true
	case "open":
		if task == "" do return {}, false
		return {method = .GET, path = ctl_api("delivery", "tasks", task, "pr-link")}, true
	}
	return {}, false
}

ctl_delivery_request :: proc(action: string, args: []string, sub := "") -> (Ctl_Request, bool) {
	switch action {
	case "pr", "prs":
		return ctl_delivery_pr_request(sub, args)
	case "task":
		task := option_value(args, "--task-id", "")
		if task == "" do return {}, false
		return {method = .GET, path = ctl_api("delivery", "tasks", task)}, true
	case "chain":
		chain := option_value(args, "--chain-id", "")
		if chain == "" do return {}, false
		return {method = .GET, path = ctl_api("delivery", "chains", chain)}, true
	case "commits":
		task, chain := option_value(args, "--task-id", ""), option_value(args, "--chain-id", "")
		if (task == "") == (chain == "") do return {}, false
		if chain != "" do return {method = .GET, path = ctl_api("delivery", "chains", chain, "commits")}, true
		return {method = .GET, path = ctl_api("delivery", "tasks", task, "commits")}, true
	case "files", "branches", "doctor", "refresh", "diff":
		task := option_value(args, "--task-id", "")
		if task == "" do return {}, false
		query := ctl_query_make()
		ctl_query_add(&query, "bridge_id", option_value(args, "--bridge-id", ""))
		if action == "diff" {
			file := option_value(args, "--path", "")
			if file == "" do return {}, false
			ctl_query_add(&query, "path", file)
		}
		method: httpc.Method = .POST if action == "refresh" else .GET
		return {method = method, path = ctl_api("delivery", "tasks", task, action), query = query[:]}, true
	}
	return {}, false
}

// ctl_agent_repos and ctl_agent_delivery: the same commands for an agent,
// relayed through its bridge with the instance token.
ctl_agent_repos :: proc(endpoint, token: string, tokens, args: []string) {
	req, ok := ctl_repos_request(pos(tokens, 0), args)
	if !ok { usage, _ := strings.replace_all(CTL_REPOS_USAGE, "ham-ctl hub ", "ham-ctl ", context.temp_allocator); fmt.println(usage); return }
	ctl_agent_rest(endpoint, token, req)
}

ctl_agent_delivery :: proc(endpoint, token: string, tokens, args: []string) {
	req, ok := ctl_delivery_request(pos(tokens, 0), args, pos(tokens, 1))
	if !ok { usage, _ := strings.replace_all(CTL_DELIVERY_USAGE, "ham-ctl hub ", "ham-ctl ", context.temp_allocator); fmt.println(usage); return }
	ctl_agent_rest(endpoint, token, req)
}

ctl_hub_repos :: proc(hub: Ctl_Hub, action: string, args: []string) {
	req, ok := ctl_repos_request(action, args)
	if !ok { fmt.println(CTL_REPOS_USAGE); return }
	ctl_hub_request(hub, req)
}

ctl_hub_delivery :: proc(hub: Ctl_Hub, action: string, args: []string, sub := "") {
	req, ok := ctl_delivery_request(action, args, sub)
	if !ok { fmt.println(CTL_DELIVERY_USAGE); return }
	ctl_hub_request(hub, req)
}

// ham-ctl repo link <repo-id> <folder>: tells this machine's bridge to use
// your own clone for the repo's tasks (~/.heimdall/repos.json). The bridge
// still checks that the clone's origin matches the repo before using it.
Ctl_Delivery_Links :: struct { links: map[string]string }

ctl_delivery_home :: proc() -> string {
	if v := os.get_env("HEIMDALL_DELIVERY_HOME", context.temp_allocator); strings.trim_space(v) != "" do return strings.trim_right(v, "/")
	expanded := cfg_lib.expand_home("~/.heimdall")
	return strings.trim_right(expanded, "/")
}

ctl_repo_link_local :: proc(args: []string) {
	positional := make([dynamic]string, context.temp_allocator)
	for a in args do if !strings.has_prefix(a, "--") do append(&positional, a)
	if len(positional) != 2 { fmt.println("usage: ham-ctl repo link <repo-id> <folder>"); os.exit(2) }
	repo_id := positional[0]
	abs, aerr := filepath.abs(positional[1], context.temp_allocator)
	if aerr != nil || !os.is_dir(abs) { fmt.println(ctl_error_json(strings.concatenate({"not a folder: ", positional[1]}, context.temp_allocator))); os.exit(1) }
	if err, ok := ctl_repo_link_write(ctl_delivery_home(), repo_id, abs); !ok { fmt.println(ctl_error_json(err)); os.exit(1) }
	fmt.println(json_object(json_kv_raw("ok", "true"), json_kv("repo_id", repo_id), json_kv("path", abs)))
}

ctl_repo_link_write :: proc(home, repo_id, path: string) -> (string, bool) {
	if len(repo_id) == 0 || len(repo_id) > 128 do return "invalid repo id", false
	for b in transmute([]u8)repo_id {
		ok := (b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z') || (b >= '0' && b <= '9') || b == '_' || b == '-'
		if !ok do return "invalid repo id", false
	}
	file := strings.concatenate({home, "/repos.json"}, context.temp_allocator)
	v: Ctl_Delivery_Links
	if data, err := os.read_entire_file(file, context.temp_allocator); err == nil {
		_ = json.unmarshal(data, &v, allocator = context.temp_allocator)
	}
	if v.links == nil do v.links = make(map[string]string, 4, context.temp_allocator)
	v.links[repo_id] = path
	body, merr := json.marshal(v, {pretty = true}, context.temp_allocator)
	if merr != nil do return "could not encode repos.json", false
	_ = os.make_directory_all(home)
	tmp := strings.concatenate({file, ".tmp"}, context.temp_allocator)
	if os.write_entire_file(tmp, body) != nil || os.rename(tmp, file) != nil do return "could not write repos.json", false
	return "", true
}
