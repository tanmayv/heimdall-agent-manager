package http

import "core:encoding/json"
import "core:strings"
import "core:time"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import auth_service "odin_test:hub/service/auth"
import libvcs "odin_test:lib/vcs"

// Delivery records routes (checkpoint 2 of the delivery tracking plan):
//   GET  /api/v1/repos[?project_id=]          list repos
//   POST /api/v1/repos                        add a repo {name?, url?, vcs?, default_branch?, project_id?}
//   POST /api/v1/repos/{id}/projects          link a project {project_id}
//   PUT  /api/v1/tasks/{id}/repo              set or clear a task's repo {repo_id, dest_ref?}
//   GET  /api/v1/delivery/tasks/{id}          the task's delivery row
//   GET  /api/v1/delivery/chains/{id}         the chain's rows and counts by state
Delivery_Records_Handlers :: struct {
	auth: ^auth_service.Auth_Service,
	repo: ^iface.Delivery_Records_Repository,
}

Repo_Create_Request :: struct {
	name, url, vcs, default_branch, project_id: string,
}

delivery_invalid :: proc(message: string) -> domain.Domain_Error {
	return domain.domain_error(.Validation_Failed, message)
}

// delivery_ref_ok accepts a branch name: no control characters, spaces or
// git-forbidden sequences. "refs/heads/" is stripped by the caller.
delivery_ref_ok :: proc(ref: string) -> bool {
	if len(ref) == 0 || len(ref) > 255 || strings.has_prefix(ref, "-") || strings.has_prefix(ref, "/") || strings.has_suffix(ref, "/") do return false
	if strings.contains(ref, "..") || strings.contains(ref, "@{") || strings.has_suffix(ref, ".lock") do return false
	for b in transmute([]u8)ref {
		if b <= 32 || b == 127 || b == '~' || b == '^' || b == ':' || b == '?' || b == '*' || b == '[' || b == '\\' do return false
	}
	return true
}

delivery_name_ok :: proc(name: string) -> bool {
	if len(name) == 0 || len(name) > 255 do return false
	for b in transmute([]u8)name do if b < 32 || b == 127 do return false
	return true
}

// repo_create_input validates a create request into a Repo. Pure.
repo_create_input :: proc(owner: string, r: Repo_Create_Request, now: i64) -> (domain.Repo, domain.Domain_Error) {
	out := domain.Repo{owner_user_id = owner, vcs = r.vcs if r.vcs != "" else "git", created_at = now, updated_at = now}
	if out.vcs != "git" && out.vcs != "jj" do return {}, delivery_invalid("vcs must be git or jj")
	if strings.trim_space(r.url) != "" {
		out.remote_url_norm = strings.clone(libvcs.normalize_remote_url(r.url), context.temp_allocator)
		out.clone_url = strings.trim_space(r.url)
		if out.remote_url_norm == "" do return {}, delivery_invalid("url must be an https, ssh or git remote, or user@host:path")
	}
	out.name = strings.trim_space(r.name)
	if out.name == "" && out.remote_url_norm != "" {
		path := out.remote_url_norm[strings.index(out.remote_url_norm, "://") + 3:]
		out.name = path[strings.index_byte(path, '/') + 1:]
	}
	if !delivery_name_ok(out.name) do return {}, delivery_invalid("name is required (or give a url) and must be 1-255 printable characters")
	if r.default_branch != "" {
		out.default_branch = strings.trim_prefix(strings.trim_space(r.default_branch), "refs/heads/")
		if !delivery_ref_ok(out.default_branch) do return {}, delivery_invalid("default_branch is not a valid branch name")
	}
	return out, {}
}

delivery_unavailable :: proc(req: Request) -> Response {
	return respond_error(domain.domain_error(.Internal_Error, "delivery records are not configured"), req.request_id)
}

delivery_now_ms :: proc() -> i64 {
	return time.to_unix_nanoseconds(time.now()) / 1_000_000
}

repos_list_handler :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Delivery_Records_Handlers)(ctx)
	auth, ok, refusal := require_auth_any(h.auth, req)
	if !ok do return refusal
	if h.repo == nil do return delivery_unavailable(req)
	repos, err := h.repo.list_repos(h.repo.ctx, auth.user_id, query_value(req.query, "project_id"))
	if err.code != .None do return respond_error(err, req.request_id)
	return respond_success_typed(repos, req.request_id, auth_ctx_server_time(req))
}

repos_create_handler :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Delivery_Records_Handlers)(ctx)
	auth, ok, refusal := require_auth_any(h.auth, req)
	if !ok do return refusal
	if h.repo == nil do return delivery_unavailable(req)
	body: Repo_Create_Request
	if json.unmarshal(transmute([]u8)req.body, &body, allocator = context.temp_allocator) != nil do return respond_error(delivery_invalid("invalid repo"), req.request_id)
	repo, verr := repo_create_input(auth.user_id, body, delivery_now_ms())
	if verr.code != .None do return respond_error(verr, req.request_id)
	saved, err := h.repo.create_repo(h.repo.ctx, repo, strings.trim_space(body.project_id))
	if err.code != .None do return respond_error(err, req.request_id)
	return respond_success_typed(saved, req.request_id, auth_ctx_server_time(req), 201)
}

repos_link_project_handler :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Delivery_Records_Handlers)(ctx)
	auth, ok, refusal := require_auth_any(h.auth, req)
	if !ok do return refusal
	if h.repo == nil do return delivery_unavailable(req)
	body: struct { project_id: string }
	if json.unmarshal(transmute([]u8)req.body, &body, allocator = context.temp_allocator) != nil || body.project_id == "" {
		return respond_error(delivery_invalid("project_id is required"), req.request_id)
	}
	if err := h.repo.link_project(h.repo.ctx, auth.user_id, path_part(req.path, 4), body.project_id, delivery_now_ms()); err.code != .None {
		return respond_error(err, req.request_id)
	}
	return respond_success(`{"linked":true}`, req.request_id, auth_ctx_server_time(req))
}

task_repo_set_handler :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Delivery_Records_Handlers)(ctx)
	auth, ok, refusal := require_auth_any(h.auth, req)
	if !ok do return refusal
	if h.repo == nil do return delivery_unavailable(req)
	body: struct { repo_id, dest_ref: string }
	if json.unmarshal(transmute([]u8)req.body, &body, allocator = context.temp_allocator) != nil do return respond_error(delivery_invalid("invalid task repo"), req.request_id)
	dest := strings.trim_prefix(strings.trim_space(body.dest_ref), "refs/heads/")
	if dest != "" && (body.repo_id == "" || !delivery_ref_ok(dest)) do return respond_error(delivery_invalid("dest_ref must be a valid branch name and needs a repo_id"), req.request_id)
	saved, err := h.repo.set_task_repo(h.repo.ctx, auth.user_id, path_part(req.path, 4), strings.trim_space(body.repo_id), dest)
	if err.code != .None do return respond_error(err, req.request_id)
	return respond_success_typed(saved, req.request_id, auth_ctx_server_time(req))
}

delivery_task_handler :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Delivery_Records_Handlers)(ctx)
	auth, ok, refusal := require_auth_any(h.auth, req)
	if !ok do return refusal
	if h.repo == nil do return delivery_unavailable(req)
	row, found, err := h.repo.task_delivery(h.repo.ctx, auth.user_id, path_part(req.path, 5))
	if err.code != .None do return respond_error(err, req.request_id)
	if !found do return respond_error(domain.domain_error(.Not_Found, "no delivery yet: the task has no repo or has not been submitted"), req.request_id)
	return respond_success_typed(row, req.request_id, auth_ctx_server_time(req))
}

delivery_chain_handler :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Delivery_Records_Handlers)(ctx)
	auth, ok, refusal := require_auth_any(h.auth, req)
	if !ok do return refusal
	if h.repo == nil do return delivery_unavailable(req)
	rows, err := h.repo.chain_delivery(h.repo.ctx, auth.user_id, path_part(req.path, 5))
	if err.code != .None do return respond_error(err, req.request_id)
	return respond_success_typed(rows, req.request_id, auth_ctx_server_time(req))
}

// POST /api/v1/bridges/delivery/worktree (bridge token): the task machine's
// report on a repo task's worktree. The owner and machine come from the token.
delivery_worktree_report_handler :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Bridge_Handlers)(ctx)
	auth, ok, refusal := require_bridge_bearer(h, req)
	if !ok do return refusal
	if h.delivery_records == nil do return delivery_unavailable(req)
	report: domain.Delivery_Worktree_Report
	if json.unmarshal(transmute([]u8)req.body, &report, allocator = context.temp_allocator) != nil do return respond_error(delivery_invalid("invalid worktree report"), req.request_id)
	if verr := delivery_worktree_report_valid(report); verr.code != .None do return respond_error(verr, req.request_id)
	repo := h.delivery_records
	if err := repo.record_worktree(repo.ctx, auth.user_id, auth.bridge_id, report, delivery_now_ms()); err.code != .None {
		return respond_error(err, req.request_id)
	}
	return respond_success(`{"recorded":true}`, req.request_id, auth_ctx_server_time(req))
}

delivery_worktree_report_valid :: proc(r: domain.Delivery_Worktree_Report) -> domain.Domain_Error {
	switch r.state {
	case "preparing", "ready", "failed", "missing":
	case: return delivery_invalid("worktree state must be preparing, ready, failed or missing")
	}
	if !delivery_name_ok(r.task_id) || len(r.path) > 4096 || len(r.detail) > 2000 do return delivery_invalid("invalid worktree report")
	if r.branch != "" && !delivery_ref_ok(strings.trim_prefix(r.branch, "refs/heads/")) do return delivery_invalid("invalid worktree branch")
	if r.base_sha != "" && len(r.base_sha) != 40 && len(r.base_sha) != 64 do return delivery_invalid("invalid base sha")
	return {}
}
