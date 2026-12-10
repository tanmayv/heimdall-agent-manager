package http

import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:time"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import auth_service "odin_test:hub/service/auth"
import bridge_service "odin_test:hub/service/bridge"
import project_service "odin_test:hub/service/project"
import events "odin_test:hub/service/events"
import taskv2 "odin_test:hub/service/taskv2"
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
	event_bus: ^events.User_Event_Bus,
	// Delivery details (checkpoint 5) ask the task's machine.
	bridges: ^bridge_service.Bridge_Service,
	bridge_runtime_registry: ^project_service.Bridge_Runtime_Registry,
	// PR changes move done tasks on: landed by a merged PR, or back to the
	// hub's merge when no open PR carries them any more.
	task_engine: ^taskv2.Service,
}

Repo_Create_Request :: struct {
	name, url, vcs, default_branch, project_id: string,
}

// DELIVERY_CHANGED is the task event change every delivery write publishes;
// the UI refetches only that task's delivery and its chain's rows.
DELIVERY_CHANGED :: "delivery_changed"

delivery_changed_summary :: proc(task_id, chain_id: string) -> string {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, `{"task_id":`)
	json.marshal_to_builder(&b, task_id, {})
	strings.write_string(&b, `,"chain_id":`)
	json.marshal_to_builder(&b, chain_id, {})
	strings.write_byte(&b, '}')
	return strings.to_string(b)
}

// delivery_repos_changed tells open views that the owner's repo list changed.
delivery_repos_changed :: proc(h: ^Delivery_Records_Handlers, owner, repo_id: string) {
	if h.event_bus != nil do events.publish_resource_changed(h.event_bus, owner, "repo", repo_id, "repo_changed", "{}")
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

// repo_default_name names a repo from its URL: owner/repo for a network
// remote, the folder name (without .git) for a repo on disk. Pure.
repo_default_name :: proc(norm: string) -> string {
	path := norm[strings.index(norm, "://") + 3:]
	if strings.has_prefix(norm, "file://") {
		last := path[strings.last_index_byte(path, '/') + 1:]
		return strings.trim_suffix(last, ".git") if last != ".git" else last
	}
	return path[strings.index_byte(path, '/') + 1:]
}

// repo_create_input validates a create request into a Repo. Pure.
repo_create_input :: proc(owner: string, r: Repo_Create_Request, now: i64) -> (domain.Repo, domain.Domain_Error) {
	out := domain.Repo{owner_user_id = owner, vcs = r.vcs if r.vcs != "" else "git", created_at = now, updated_at = now}
	if out.vcs != "git" && out.vcs != "jj" do return {}, delivery_invalid("vcs must be git or jj")
	if strings.trim_space(r.url) != "" {
		out.remote_url_norm = strings.clone(libvcs.normalize_repo_url(r.url), context.temp_allocator)
		out.clone_url = strings.trim_space(r.url)
		if out.remote_url_norm == "" do return {}, delivery_invalid("url must be an https, ssh or git remote, user@host:path, an absolute path or a file:// URL")
	}
	out.name = strings.trim_space(r.name)
	if out.name == "" && out.remote_url_norm != "" do out.name = repo_default_name(out.remote_url_norm)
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
	delivery_repos_changed(h, auth.user_id, saved.repo_id)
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
	delivery_repos_changed(h, auth.user_id, path_part(req.path, 4))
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
	task := path_part(req.path, 4)
	before, had_repo, _ := h.repo.task_repo(h.repo.ctx, auth.user_id, task)
	saved, err := h.repo.set_task_repo(h.repo.ctx, auth.user_id, task, strings.trim_space(body.repo_id), dest)
	if err.code != .None do return respond_error(err, req.request_id)
	if h.event_bus != nil do events.publish_resource_changed(h.event_bus, auth.user_id, "task", task, DELIVERY_CHANGED, delivery_changed_summary(task, saved.chain_id))
	out := Task_Repo_Assigned{task_id = saved.task_id, repo_id = saved.repo_id, dest_ref = saved.dest_ref}
	// A task in progress that changed repo: its worker moves to the new one.
	from_id := before.repo_id if had_repo else ""
	if from_id != saved.repo_id && h.task_engine != nil {
		after, has_after, _ := h.repo.task_repo(h.repo.ctx, auth.user_id, task)
		to_name := after.name if has_after else ""
		from_name := before.name if had_repo else ""
		if nerr := taskv2.delivery_repo_moved(h.task_engine, auth.user_id, task, from_name, to_name); nerr.code != .None {
			out.warning = "the repo changed, but the task's worker could not be told; it moves on its next lease next"
		}
	}
	if dest != "" && saved.repo_id != "" do out.warning = delivery_dest_warning(h, auth, task, dest)
	return respond_success_typed(out, req.request_id, auth_ctx_server_time(req))
}

Task_Repo_Assigned :: struct {
	task_id:  string `json:"task_id"`,
	repo_id:  string `json:"repo_id"`,
	dest_ref: string `json:"dest_ref"`,
	// Set when the task's machine says origin has no such branch: the first
	// merge would create it. Saved anyway; a branch may be meant to be new.
	warning:  string `json:"warning,omitempty"`,
}

// delivery_dest_warning asks the task's machine (only when it is connected,
// with a short wait) whether origin has the destination branch.
delivery_dest_warning :: proc(h: ^Delivery_Records_Handlers, auth: contracts.Auth_Context, task, dest: string) -> string {
	a, err := delivery_task_args(h, auth.user_id, task, "branches")
	if err.code != .None do return ""
	bridge, berr := delivery_pick_bridge(h, auth, a.row, "", true)
	if berr.code != .None do return ""
	data, qerr := delivery_send_query(h, bridge, a, DELIVERY_DEST_CHECK_MS)
	if qerr.code != .None do return ""
	Seen :: struct { dest: string, dest_exists: bool }
	seen: Seen
	if json.unmarshal_string(data, &seen, allocator = context.temp_allocator) != nil || seen.dest != dest || seen.dest_exists do return ""
	return fmt.tprintf("origin has no branch %s yet: the first merge will create it. Pick an existing branch if that is not intended.", dest)
}

// The task's repo (null without one) and its delivery row (null before the
// first worktree report or submit): everything the task page needs at once.
Task_Delivery_View :: struct {
	repo: Maybe(domain.Task_Repo_Info) `json:"repo"`,
	row:  Maybe(domain.Task_Delivery) `json:"row"`,
}

delivery_task_handler :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Delivery_Records_Handlers)(ctx)
	auth, ok, refusal := require_auth_any(h.auth, req)
	if !ok do return refusal
	if h.repo == nil do return delivery_unavailable(req)
	task := path_part(req.path, 5)
	row, found, err := h.repo.task_delivery(h.repo.ctx, auth.user_id, task)
	if err.code != .None do return respond_error(err, req.request_id)
	info, has_repo, rerr := h.repo.task_repo(h.repo.ctx, auth.user_id, task)
	if rerr.code != .None do return respond_error(rerr, req.request_id)
	view: Task_Delivery_View
	if has_repo do view.repo = info
	if found && has_repo do view.row = row
	return respond_success_typed(view, req.request_id, auth_ctx_server_time(req))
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
	chain, err := repo.record_worktree(repo.ctx, auth.user_id, auth.bridge_id, report, delivery_now_ms())
	if err.code != .None do return respond_error(err, req.request_id)
	if h.event_bus != nil do events.publish_resource_changed(h.event_bus, auth.user_id, "task", report.task_id, DELIVERY_CHANGED, delivery_changed_summary(report.task_id, chain))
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
