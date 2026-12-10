package http

import "core:encoding/json"
import "core:strconv"
import "core:strings"
import domain "odin_test:hub/domain"
import events "odin_test:hub/service/events"
import taskv2 "odin_test:hub/service/taskv2"
import libvcs "odin_test:lib/vcs"

// Pull requests in a chain, and repo edits:
//   GET    /api/v1/delivery/chains/{id}/prs          the chain's PRs and their tasks
//   POST   /api/v1/delivery/chains/{id}/prs          add a PR {url, number?, title?, repo_id?, head_branch?, base_branch?, state?, task_ids?}
//   PATCH  /api/v1/delivery/prs/{id}                 change a PR {title?, state?, merge_sha?, number?, head_branch?, base_branch?}
//   DELETE /api/v1/delivery/prs/{id}                 remove a PR from the chain
//   POST   /api/v1/delivery/prs/{id}/tasks           add a task {task_id}
//   DELETE /api/v1/delivery/prs/{id}/tasks/{task}    take a task out
//   PATCH  /api/v1/repos/{id}                        edit a repo {name?, default_branch?, url?}
//   DELETE /api/v1/repos/{id}                        delete a repo no task uses
//   DELETE /api/v1/repos/{id}/projects/{project}     unlink a project
// A PR marked merged lands its tasks (landed via pr). Without a forge, a PR's
// state is what people set; a refresh still sees work reach the destination.

Pr_Add_Request :: struct {
	url, title, repo_id, head_branch, base_branch, state, merge_sha: string,
	number:   i64,
	task_ids: []string,
}

Pr_Update_Request :: struct {
	title, state, merge_sha, head_branch, base_branch: string,
	number: i64,
}

// pr_url_parts reads a PR's number and repo URL from its web URL:
// .../pull/N, .../pulls/N or .../-/merge_requests/N. Pure.
pr_url_parts :: proc(url: string) -> (repo_url: string, number: i64, ok: bool) {
	u := strings.trim_right(strings.trim_space(url), "/")
	if i := strings.index_any(u, "?#"); i >= 0 do u = u[:i]
	for marker in ([]string{"/-/merge_requests/", "/pull/", "/pulls/"}) {
		i := strings.last_index(u, marker)
		if i <= 0 do continue
		rest := u[i + len(marker):]
		if j := strings.index_byte(rest, '/'); j >= 0 do rest = rest[:j]
		n, nok := strconv.parse_i64(rest)
		if !nok || n <= 0 do return "", 0, false
		return u[:i], n, true
	}
	return "", 0, false
}

pr_url_ok :: proc(url: string) -> bool {
	u := strings.trim_space(url)
	if len(u) == 0 || len(u) > 2048 || !(strings.has_prefix(u, "https://") || strings.has_prefix(u, "http://")) do return false
	for b in transmute([]u8)u do if b <= 32 || b == 127 do return false
	return true
}

// pr_repo_key compares a normalized remote by host and path, so a repo
// added by its ssh remote matches the https link of its PRs. Pure.
pr_repo_key :: proc(norm: string) -> string {
	i := strings.index(norm, "://")
	if i < 0 || strings.has_prefix(norm, "file://") do return ""
	return strings.to_lower(norm[i + 3:], context.temp_allocator)
}

pr_state_ok :: proc(state: string) -> bool {
	for s in domain.DELIVERY_PR_STATES do if s == state do return true
	return false
}

pr_sha_ok :: proc(sha: string) -> bool {
	if len(sha) != 40 && len(sha) != 64 do return false
	for b in transmute([]u8)sha do if !((b >= '0' && b <= '9') || (b >= 'a' && b <= 'f')) do return false
	return true
}

// pr_add_input validates an add request into a PR. Pure apart from reading
// repos to match the URL.
pr_add_input :: proc(chain_id: string, r: Pr_Add_Request, repos: []domain.Repo) -> (domain.Chain_PR, domain.Domain_Error) {
	if !pr_url_ok(r.url) do return {}, delivery_invalid("url must be the PR's http(s) link")
	out := domain.Chain_PR{chain_id = chain_id, url = strings.trim_space(r.url), number = r.number, title = strings.trim_space(r.title),
		repo_id = strings.trim_space(r.repo_id), state = r.state, merge_sha = strings.to_lower(strings.trim_space(r.merge_sha), context.temp_allocator)}
	repo_url, number, parsed := pr_url_parts(out.url)
	if out.number <= 0 && parsed do out.number = number
	if out.state != "" && !pr_state_ok(out.state) do return {}, delivery_invalid("state must be open, draft, merged or closed")
	if out.merge_sha != "" && !pr_sha_ok(out.merge_sha) do return {}, delivery_invalid("merge_sha must be a full commit id")
	if len(out.title) > 512 || (out.title != "" && !delivery_name_ok(out.title[:min(len(out.title), 255)])) do return {}, delivery_invalid("title is too long or has control characters")
	for b, i in ([]string{r.head_branch, r.base_branch}) {
		ref := strings.trim_prefix(strings.trim_space(b), "refs/heads/")
		if ref != "" && !delivery_ref_ok(ref) do return {}, delivery_invalid("head_branch and base_branch must be branch names")
		if i == 0 do out.head_branch = ref
		else do out.base_branch = ref
	}
	if out.repo_id == "" && parsed {
		norm := pr_repo_key(libvcs.normalize_repo_url(repo_url))
		for repo in repos do if norm != "" && pr_repo_key(repo.remote_url_norm) == norm { out.repo_id = repo.repo_id; break }
	}
	return out, {}
}

delivery_pr_publish :: proc(h: ^Delivery_Records_Handlers, owner: string, change: domain.Chain_PR_Change) {
	if h.task_engine != nil do _ = taskv2.delivery_prs_changed(h.task_engine, owner, change.tasks)
	if h.event_bus == nil do return
	for task in change.tasks {
		events.publish_resource_changed(h.event_bus, owner, "task", task, DELIVERY_CHANGED, delivery_changed_summary(task, change.pr.chain_id))
	}
	// A PR with no tasks changes only the chain's list.
	if len(change.tasks) == 0 do events.publish_resource_changed(h.event_bus, owner, "task_chain", change.pr.chain_id, DELIVERY_CHANGED, delivery_changed_summary("", change.pr.chain_id))
}

delivery_prs_list_handler :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Delivery_Records_Handlers)(ctx)
	auth, ok, refusal := require_auth_any(h.auth, req)
	if !ok do return refusal
	if h.repo == nil do return delivery_unavailable(req)
	prs, err := h.repo.list_prs(h.repo.ctx, auth.user_id, path_part(req.path, 5))
	if err.code != .None do return respond_error(err, req.request_id)
	return respond_success_typed(prs, req.request_id, auth_ctx_server_time(req))
}

delivery_prs_add_handler :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Delivery_Records_Handlers)(ctx)
	auth, ok, refusal := require_auth_any(h.auth, req)
	if !ok do return refusal
	if h.repo == nil do return delivery_unavailable(req)
	body: Pr_Add_Request
	if json.unmarshal(transmute([]u8)req.body, &body, allocator = context.temp_allocator) != nil do return respond_error(delivery_invalid("invalid pull request"), req.request_id)
	if len(body.task_ids) > 200 do return respond_error(delivery_invalid("too many tasks"), req.request_id)
	repos, lerr := h.repo.list_repos(h.repo.ctx, auth.user_id, "")
	if lerr.code != .None do return respond_error(lerr, req.request_id)
	pr, verr := pr_add_input(path_part(req.path, 5), body, repos)
	if verr.code != .None do return respond_error(verr, req.request_id)
	change, err := h.repo.add_pr(h.repo.ctx, auth.user_id, pr, body.task_ids, delivery_now_ms())
	if err.code != .None do return respond_error(err, req.request_id)
	delivery_pr_publish(h, auth.user_id, change)
	return respond_success_typed(change.pr, req.request_id, auth_ctx_server_time(req), 201)
}

delivery_pr_update_handler :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Delivery_Records_Handlers)(ctx)
	auth, ok, refusal := require_auth_any(h.auth, req)
	if !ok do return refusal
	if h.repo == nil do return delivery_unavailable(req)
	body: Pr_Update_Request
	if json.unmarshal(transmute([]u8)req.body, &body, allocator = context.temp_allocator) != nil do return respond_error(delivery_invalid("invalid pull request change"), req.request_id)
	if body.state != "" && !pr_state_ok(body.state) do return respond_error(delivery_invalid("state must be open, draft, merged or closed"), req.request_id)
	sha := strings.to_lower(strings.trim_space(body.merge_sha), context.temp_allocator)
	if sha != "" && !pr_sha_ok(sha) do return respond_error(delivery_invalid("merge_sha must be a full commit id"), req.request_id)
	title := strings.trim_space(body.title)
	if len(title) > 512 do return respond_error(delivery_invalid("title is too long"), req.request_id)
	u := domain.Chain_PR_Update{title = title, state = body.state, merge_sha = sha, number = max(body.number, 0)}
	for b, i in ([]string{body.head_branch, body.base_branch}) {
		ref := strings.trim_prefix(strings.trim_space(b), "refs/heads/")
		if ref != "" && !delivery_ref_ok(ref) do return respond_error(delivery_invalid("head_branch and base_branch must be branch names"), req.request_id)
		if i == 0 do u.head_branch = ref
		else do u.base_branch = ref
	}
	change, err := h.repo.update_pr(h.repo.ctx, auth.user_id, path_part(req.path, 5), u, delivery_now_ms())
	if err.code != .None do return respond_error(err, req.request_id)
	delivery_pr_publish(h, auth.user_id, change)
	return respond_success_typed(change.pr, req.request_id, auth_ctx_server_time(req))
}

delivery_pr_remove_handler :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Delivery_Records_Handlers)(ctx)
	auth, ok, refusal := require_auth_any(h.auth, req)
	if !ok do return refusal
	if h.repo == nil do return delivery_unavailable(req)
	change, err := h.repo.remove_pr(h.repo.ctx, auth.user_id, path_part(req.path, 5))
	if err.code != .None do return respond_error(err, req.request_id)
	delivery_pr_publish(h, auth.user_id, change)
	return respond_success(`{"removed":true}`, req.request_id, auth_ctx_server_time(req))
}

delivery_pr_task_add_handler :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Delivery_Records_Handlers)(ctx)
	auth, ok, refusal := require_auth_any(h.auth, req)
	if !ok do return refusal
	if h.repo == nil do return delivery_unavailable(req)
	body: struct { task_id: string }
	if json.unmarshal(transmute([]u8)req.body, &body, allocator = context.temp_allocator) != nil || body.task_id == "" {
		return respond_error(delivery_invalid("task_id is required"), req.request_id)
	}
	change, err := h.repo.link_pr_task(h.repo.ctx, auth.user_id, path_part(req.path, 5), body.task_id, delivery_now_ms())
	if err.code != .None do return respond_error(err, req.request_id)
	delivery_pr_publish(h, auth.user_id, change)
	return respond_success_typed(change.pr, req.request_id, auth_ctx_server_time(req))
}

delivery_pr_task_remove_handler :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Delivery_Records_Handlers)(ctx)
	auth, ok, refusal := require_auth_any(h.auth, req)
	if !ok do return refusal
	if h.repo == nil do return delivery_unavailable(req)
	change, err := h.repo.unlink_pr_task(h.repo.ctx, auth.user_id, path_part(req.path, 5), path_part(req.path, 7))
	if err.code != .None do return respond_error(err, req.request_id)
	delivery_pr_publish(h, auth.user_id, change)
	return respond_success_typed(change.pr, req.request_id, auth_ctx_server_time(req))
}

Repo_Update_Request :: struct {
	name, default_branch, url: string,
}

// repo_update_input validates a repo edit. Pure.
repo_update_input :: proc(r: Repo_Update_Request) -> (domain.Repo_Update, domain.Domain_Error) {
	out: domain.Repo_Update
	out.name = strings.trim_space(r.name)
	if out.name != "" && !delivery_name_ok(out.name) do return {}, delivery_invalid("name must be 1-255 printable characters")
	if r.default_branch != "" {
		out.default_branch = strings.trim_prefix(strings.trim_space(r.default_branch), "refs/heads/")
		if !delivery_ref_ok(out.default_branch) do return {}, delivery_invalid("default_branch is not a valid branch name")
	}
	if strings.trim_space(r.url) != "" {
		out.url_norm = libvcs.normalize_repo_url(r.url)
		out.clone_url = strings.trim_space(r.url)
		if out.url_norm == "" do return {}, delivery_invalid("url must be an https, ssh or git remote, user@host:path, an absolute path or a file:// URL")
	}
	if out.name == "" && out.default_branch == "" && out.url_norm == "" do return {}, delivery_invalid("nothing to change: give name, default_branch or url")
	return out, {}
}

repos_update_handler :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Delivery_Records_Handlers)(ctx)
	auth, ok, refusal := require_auth_any(h.auth, req)
	if !ok do return refusal
	if h.repo == nil do return delivery_unavailable(req)
	body: Repo_Update_Request
	if json.unmarshal(transmute([]u8)req.body, &body, allocator = context.temp_allocator) != nil do return respond_error(delivery_invalid("invalid repo change"), req.request_id)
	u, verr := repo_update_input(body)
	if verr.code != .None do return respond_error(verr, req.request_id)
	saved, err := h.repo.update_repo(h.repo.ctx, auth.user_id, path_part(req.path, 4), u, delivery_now_ms())
	if err.code != .None do return respond_error(err, req.request_id)
	delivery_repos_changed(h, auth.user_id, saved.repo_id)
	return respond_success_typed(saved, req.request_id, auth_ctx_server_time(req))
}

repos_remove_handler :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Delivery_Records_Handlers)(ctx)
	auth, ok, refusal := require_auth_any(h.auth, req)
	if !ok do return refusal
	if h.repo == nil do return delivery_unavailable(req)
	if err := h.repo.remove_repo(h.repo.ctx, auth.user_id, path_part(req.path, 4)); err.code != .None do return respond_error(err, req.request_id)
	delivery_repos_changed(h, auth.user_id, path_part(req.path, 4))
	return respond_success(`{"removed":true}`, req.request_id, auth_ctx_server_time(req))
}

repos_unlink_project_handler :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Delivery_Records_Handlers)(ctx)
	auth, ok, refusal := require_auth_any(h.auth, req)
	if !ok do return refusal
	if h.repo == nil do return delivery_unavailable(req)
	if err := h.repo.unlink_project(h.repo.ctx, auth.user_id, path_part(req.path, 4), path_part(req.path, 6)); err.code != .None {
		return respond_error(err, req.request_id)
	}
	delivery_repos_changed(h, auth.user_id, path_part(req.path, 4))
	return respond_success(`{"unlinked":true}`, req.request_id, auth_ctx_server_time(req))
}

// pr_link_escape percent-encodes a branch for a URL path or query. Pure.
pr_link_escape :: proc(s: string, keep_slash: bool) -> string {
	b := strings.builder_make(context.temp_allocator)
	HEX := "0123456789ABCDEF"
	for c in transmute([]u8)s {
		plain := (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '-' || c == '.' || c == '_' || c == '~' || (keep_slash && c == '/')
		if plain { strings.write_byte(&b, c); continue }
		strings.write_byte(&b, '%'); strings.write_byte(&b, HEX[c >> 4]); strings.write_byte(&b, HEX[c & 15])
	}
	return strings.to_string(b)
}

// pr_open_link is the forge page that starts a PR from head into base, for
// GitHub and GitLab remotes; "" for others. Pure.
pr_open_link :: proc(remote_norm, base, head: string) -> string {
	key := pr_repo_key(remote_norm)
	if key == "" || base == "" || head == "" do return ""
	key = strings.trim_suffix(key, ".git")
	slash := strings.index_byte(key, '/')
	if slash <= 0 do return ""
	host := key[:slash]
	if at := strings.last_index_byte(host, '@'); at >= 0 do host = host[at + 1:]
	if colon := strings.index_byte(host, ':'); colon >= 0 do host = host[:colon]
	web := strings.concatenate({"https://", host, key[slash:]}, context.temp_allocator)
	if host == "github.com" {
		return strings.concatenate({web, "/compare/", pr_link_escape(base, true), "...", pr_link_escape(head, true), "?expand=1"}, context.temp_allocator)
	}
	if strings.contains(host, "gitlab") {
		return strings.concatenate({web, "/-/merge_requests/new?merge_request%5Bsource_branch%5D=", pr_link_escape(head, false),
			"&merge_request%5Btarget_branch%5D=", pr_link_escape(base, false)}, context.temp_allocator)
	}
	return ""
}

Pr_Open_Link :: struct {
	url:    string `json:"url"`,
	head:   string `json:"head"`,
	base:   string `json:"base"`,
	pushed: bool `json:"pushed"`,
	note:   string `json:"note,omitempty"`,
}

// GET /api/v1/delivery/tasks/{id}/pr-link: where to open a PR for the task's
// branch into its destination. Opening it is the person's step (until a forge
// is connected); add the PR's link to the chain afterwards.
delivery_pr_link_handler :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Delivery_Records_Handlers)(ctx)
	auth, ok, refusal := require_auth_any(h.auth, req)
	if !ok do return refusal
	if h.repo == nil do return delivery_unavailable(req)
	task := path_part(req.path, 5)
	// task_delivery answers not found for a task that is not the caller's.
	row, found, err := h.repo.task_delivery(h.repo.ctx, auth.user_id, task)
	if err.code != .None do return respond_error(err, req.request_id)
	info, has_repo, rerr := h.repo.task_repo(h.repo.ctx, auth.user_id, task)
	if rerr.code != .None do return respond_error(rerr, req.request_id)
	if !has_repo do return respond_error(delivery_invalid("the task has no repo"), req.request_id)
	if !found || row.branch == "" do return respond_error(domain.domain_error(.Conflict, "the task has no branch yet"), req.request_id)
	out := Pr_Open_Link{head = row.branch, base = info.dest, pushed = row.state == "pushed"}
	out.url = pr_open_link(info.remote_url, info.dest, row.branch)
	switch {
	case row.state == "landed": out.note = "the work already landed in the destination: there is nothing left for a PR"
	case out.url == "": out.note = "no PR page is known for this remote: open the PR on your forge, then add its link to the chain"
	case !out.pushed: out.note = "the branch may not be on origin yet: push it from the task's machine first (approval merges it instead)"
	}
	return respond_success_typed(out, req.request_id, auth_ctx_server_time(req))
}
