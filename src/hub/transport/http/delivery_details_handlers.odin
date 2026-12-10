package http

import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:sync"
import "core:time"
import domain "odin_test:hub/domain"
import taskv2 "odin_test:hub/service/taskv2"
import bridge_service "odin_test:hub/service/bridge"
import events "odin_test:hub/service/events"
import project_service "odin_test:hub/service/project"
import bridge_runtime_service "odin_test:hub/service/bridge_runtime"
import contracts "odin_test:contracts"
import jsonx "odin_test:lib/jsonx"

// Delivery details (checkpoint 5): the hub keeps the summary row; the task's
// machine answers everything bigger, on demand, from its clone.
//
//   GET  /api/v1/delivery/tasks/{id}/commits          commits base..head
//   GET  /api/v1/delivery/tasks/{id}/files            changed files with +/-
//   GET  /api/v1/delivery/tasks/{id}/diff?path=       one file's patch
//   GET  /api/v1/delivery/tasks/{id}/branches         destination choices
//   POST /api/v1/delivery/tasks/{id}/refresh          re-check now, update the row
//   GET  /api/v1/delivery/tasks/{id}/doctor           what is wrong and how to fix it
//   GET  /api/v1/delivery/chains/{id}/commits         every task's commits, in order
//   GET  /api/v1/repos/{id}/machines                  machines that hold a clone (information)
//
// The machine is the task row's bridge (where the work happened), else
// ?bridge_id=, else (branches only) any of the owner's online machines.

Delivery_Query_Args :: struct {
	op, path: string,
	task_id: string,
	owner: string,
	// Where that machine holds the repo (machine_repos), so the machine looks
	// in the folder the work ran in, not only its links and managed clone.
	clone_hint: string,
	repo: domain.Task_Repo_Info,
	row: Maybe(domain.Task_Delivery),
}

delivery_query_type :: proc(op: string) -> string {
	switch op {
	case "commits", "files", "diff": return "delivery_query"
	}
	return "delivery_probe"
}

delivery_query_timeout_ms :: proc(op: string) -> int {
	return 25_000 if delivery_query_type(op) == "delivery_query" else 150_000
}

delivery_query_seq: u64

// delivery_query_command_json builds the bridge frame. Pure.
delivery_query_command_json :: proc(command_id: string, a: Delivery_Query_Args) -> string {
	row, has_row := a.row.?
	branch := row.branch if has_row && row.branch != "" else strings.concatenate({"heimdall/", a.task_id}, context.temp_allocator)
	head, base := "", ""
	if has_row do head, base = row.head_sha, row.base_sha
	b := strings.builder_make(context.temp_allocator)
	field :: proc(b: ^strings.Builder, key, value: string) {
		strings.write_string(b, `,"`)
		strings.write_string(b, key)
		strings.write_string(b, `":`)
		opt: json.Marshal_Options
		_ = json.marshal_to_builder(b, value, &opt)
	}
	strings.write_string(&b, `{"type":"`)
	strings.write_string(&b, delivery_query_type(a.op))
	strings.write_byte(&b, '"')
	field(&b, "command_id", command_id)
	field(&b, "op", a.op)
	field(&b, "repo_id", a.repo.repo_id)
	field(&b, "name", a.repo.name)
	field(&b, "remote_url", a.repo.remote_url)
	field(&b, "clone_url", a.repo.clone_url)
	field(&b, "dest", a.repo.dest)
	field(&b, "branch", branch)
	field(&b, "task_id", a.task_id)
	field(&b, "head", head)
	field(&b, "base", base)
	field(&b, "path", a.path)
	if a.clone_hint != "" do field(&b, "clone_hint", a.clone_hint)
	strings.write_byte(&b, '}')
	return strings.to_string(b)
}

// delivery_query_result reads the bridge's reply: its data object, or the
// bridge's own explanation. Pure.
delivery_query_result :: proc(reply: string) -> (string, domain.Domain_Error) {
	Head :: struct { ok: bool, error: string }
	h: Head
	if json.unmarshal_string(reply, &h, allocator = context.temp_allocator) != nil do return "", domain.domain_error(.Internal_Error, "the machine sent an unreadable answer")
	if !h.ok do return "", domain.domain_error(.Unprocessable_Entity, h.error if h.error != "" else "the machine could not answer")
	data, found := jsonx.extract_raw_object(reply, "data", true, context.temp_allocator)
	if !found do return "null", {}
	return data, {}
}

delivery_bridge_live :: proc(h: ^Delivery_Records_Handlers, auth: contracts.Auth_Context, bridge_id: string) -> domain.Domain_Error {
	if h.bridges == nil || h.bridge_runtime_registry == nil do return domain.domain_error(.Internal_Error, "delivery details are not configured")
	bridge, ok, err := bridge_service.get_bridge(h.bridges, auth, bridge_id)
	if !ok do return err
	if bridge.status == .Revoked do return domain.domain_error(.Bridge_Revoked, "the task's machine is revoked")
	if bridge.status != .Online || !project_service.bridge_runtime_registry_has_live(h.bridge_runtime_registry, bridge_id) {
		return domain.domain_error(.Bridge_Offline, fmt.tprintf("the task's machine (%s) is not connected", bridge.label if bridge.label != "" else bridge_id))
	}
	return {}
}

// delivery_pick_bridge: the row's machine, else ?bridge_id=, else (when
// any_online) the owner's first connected machine.
delivery_pick_bridge :: proc(h: ^Delivery_Records_Handlers, auth: contracts.Auth_Context, row: Maybe(domain.Task_Delivery), hint: string, any_online: bool) -> (string, domain.Domain_Error) {
	if r, ok := row.?; ok && r.bridge_id != "" do return r.bridge_id, delivery_bridge_live(h, auth, r.bridge_id)
	if hint != "" do return hint, delivery_bridge_live(h, auth, hint)
	if any_online && h.bridges != nil && h.bridge_runtime_registry != nil {
		list, err := bridge_service.list_bridges(h.bridges, auth)
		if err.code != .None do return "", err
		for b in list {
			if b.status == .Online && project_service.bridge_runtime_registry_has_live(h.bridge_runtime_registry, b.bridge_id) do return b.bridge_id, {}
		}
		return "", domain.domain_error(.Bridge_Offline, "none of your machines is connected")
	}
	return "", domain.domain_error(.Unprocessable_Entity, "the task has not started on a machine yet")
}

delivery_task_args :: proc(h: ^Delivery_Records_Handlers, owner, task, op: string) -> (Delivery_Query_Args, domain.Domain_Error) {
	a := Delivery_Query_Args{op = op, task_id = task, owner = owner}
	info, has_repo, err := h.repo.task_repo(h.repo.ctx, owner, task)
	if err.code != .None do return a, err
	if !has_repo do return a, domain.domain_error(.Not_Found, "the task has no repo")
	a.repo = info
	row, found, rerr := h.repo.task_delivery(h.repo.ctx, owner, task)
	if rerr.code != .None do return a, rerr
	// A row without a head (carried over, or merged before it reported):
	// tell the machine the commit the hub knows, so a deleted branch does
	// not read as no work.
	if found && row.head_sha == "" && h.task_engine != nil do row.head_sha = taskv2.delivery_known_head(h.task_engine, owner, task)
	if found do a.row = row
	return a, {}
}

DELIVERY_DEST_CHECK_MS :: 8_000
// The bridge's words when the repo has no clone on the machine (delivery_query.odin).
DELIVERY_NOT_CLONED :: "the repo is not cloned on this machine yet"

delivery_send_query :: proc(h: ^Delivery_Records_Handlers, bridge_id: string, a: Delivery_Query_Args, timeout_ms := 0) -> (string, domain.Domain_Error) {
	seq := sync.atomic_add(&delivery_query_seq, 1)
	command_id := fmt.tprintf("cmd_dq_%d_%d", time.to_unix_nanoseconds(time.now()), seq)
	a := a
	if a.clone_hint == "" && a.owner != "" && h.repo != nil && h.repo.list_machine_repos != nil {
		if rows, merr := h.repo.list_machine_repos(h.repo.ctx, a.owner, a.repo.repo_id); merr.code == .None {
			for r in rows do if r.bridge_id == bridge_id && r.path != "" { a.clone_hint = r.path; break }
		}
	}
	body := delivery_query_command_json(command_id, a)
	reply, ok, err := bridge_runtime_service.send_runtime_command_wait(h.bridge_runtime_registry,
		project_service.Runtime_Command{bridge_id = bridge_id, command_id = command_id, body_json = body}, timeout_ms if timeout_ms > 0 else delivery_query_timeout_ms(a.op))
	if !ok do return "", err
	return delivery_query_result(reply)
}

// delivery_task_query runs one op for a task on its machine.
delivery_task_query :: proc(h: ^Delivery_Records_Handlers, req: Request, op: string, path := "") -> (string, contracts.Auth_Context, Delivery_Query_Args, string, Response, bool) {
	auth, ok, refusal := require_auth_any(h.auth, req)
	if !ok do return "", auth, {}, "", refusal, false
	if h.repo == nil do return "", auth, {}, "", delivery_unavailable(req), false
	a, err := delivery_task_args(h, auth.user_id, path_part(req.path, 5), op)
	if err.code != .None do return "", auth, a, "", respond_error(err, req.request_id), false
	a.path = path
	bridge, berr := delivery_pick_bridge(h, auth, a.row, query_value(req.query, "bridge_id"), op == "branches")
	if berr.code != .None do return "", auth, a, "", respond_error(berr, req.request_id), false
	data, qerr := delivery_send_query(h, bridge, a)
	if qerr.code != .None do return "", auth, a, bridge, respond_error(qerr, req.request_id), false
	return data, auth, a, bridge, {}, true
}

delivery_task_commits_handler :: proc(ctx: rawptr, req: Request) -> Response {
	data, _, _, _, refusal, ok := delivery_task_query((^Delivery_Records_Handlers)(ctx), req, "commits")
	if !ok do return refusal
	return respond_success(data, req.request_id, auth_ctx_server_time(req))
}

delivery_task_files_handler :: proc(ctx: rawptr, req: Request) -> Response {
	data, _, _, _, refusal, ok := delivery_task_query((^Delivery_Records_Handlers)(ctx), req, "files")
	if !ok do return refusal
	return respond_success(data, req.request_id, auth_ctx_server_time(req))
}

delivery_task_diff_handler :: proc(ctx: rawptr, req: Request) -> Response {
	path := query_value(req.query, "path")
	if path == "" || len(path) > 4096 do return respond_error(delivery_invalid("path is required"), req.request_id)
	data, _, _, _, refusal, ok := delivery_task_query((^Delivery_Records_Handlers)(ctx), req, "diff", path)
	if !ok do return refusal
	return respond_success(data, req.request_id, auth_ctx_server_time(req))
}

delivery_task_branches_handler :: proc(ctx: rawptr, req: Request) -> Response {
	data, _, _, _, refusal, ok := delivery_task_query((^Delivery_Records_Handlers)(ctx), req, "branches")
	if !ok do return refusal
	return respond_success(data, req.request_id, auth_ctx_server_time(req))
}

delivery_task_doctor_handler :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Delivery_Records_Handlers)(ctx)
	data, auth, a, bridge, refusal, ok := delivery_task_query(h, req, "doctor")
	if !ok do return refusal
	// The machine's clone, as it is now (information only).
	Clone :: struct { clone_path, clone_kind: string }
	c: Clone
	if json.unmarshal_string(data, &c, allocator = context.temp_allocator) == nil {
		if c.clone_path == "" do _ = h.repo.forget_machine_repo(h.repo.ctx, auth.user_id, bridge, a.repo.repo_id)
		else do _ = h.repo.record_machine_repo(h.repo.ctx, auth.user_id, bridge, a.repo.repo_id, c.clone_path, c.clone_kind, delivery_now_ms())
	}
	return respond_success(delivery_doctor_body(bridge, data), req.request_id, auth_ctx_server_time(req))
}

// delivery_doctor_body wraps the bridge's doctor report with the machine that
// produced it. Pure. Odin's fmt reads a bare `{` as a directive, so the braces
// are doubled.
delivery_doctor_body :: proc(bridge, report: string) -> string {
	return fmt.tprintf(`{{"bridge_id":%q,"report":%s}}`, bridge, report)
}

// POST refresh: ask the machine, fold the answer into the row, tell the UI.
delivery_task_refresh_handler :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Delivery_Records_Handlers)(ctx)
	data, auth, a, bridge, refusal, ok := delivery_task_query(h, req, "refresh")
	if !ok {
		// The machine has no clone any more: drop it from the machine list.
		if bridge != "" && strings.contains(string(refusal.body), DELIVERY_NOT_CLONED) do _ = h.repo.forget_machine_repo(h.repo.ctx, auth.user_id, bridge, a.repo.repo_id)
		return refusal
	}
	facts: domain.Delivery_Refresh_Facts
	if json.unmarshal_string(data, &facts, allocator = context.temp_allocator) != nil do return respond_error(domain.domain_error(.Internal_Error, "the machine sent an unreadable refresh"), req.request_id)
	facts.task_id = a.task_id
	chain, err := h.repo.record_refresh(h.repo.ctx, auth.user_id, bridge, facts, delivery_now_ms())
	if err.code != .None do return respond_error(err, req.request_id)
	if h.event_bus != nil do events.publish_resource_changed(h.event_bus, auth.user_id, "task", a.task_id, DELIVERY_CHANGED, delivery_changed_summary(a.task_id, chain))
	row, _, _ := h.repo.task_delivery(h.repo.ctx, auth.user_id, a.task_id)
	// The refresh may have taught the repo its remote: show it as it is now.
	info, has_repo, _ := h.repo.task_repo(h.repo.ctx, auth.user_id, a.task_id)
	view := Task_Delivery_View{repo = info if has_repo else a.repo, row = row}
	return respond_success_typed(view, req.request_id, auth_ctx_server_time(req))
}

// Delivery_Commit_View mirrors the bridge's commit (delivery_query.odin):
// typed so counts and times stay integers (a json.Value makes them floats).
Delivery_Commit_View :: struct {
	sha:     string `json:"sha"`,
	parents: []string `json:"parents"`,
	author:  string `json:"author"`,
	email:   string `json:"email"`,
	at:      i64 `json:"at"`,
	subject: string `json:"subject"`,
	files:   i64 `json:"files"`,
	adds:    i64 `json:"adds"`,
	dels:    i64 `json:"dels"`,
}

Chain_Task_Commits :: struct {
	task_id: string `json:"task_id"`,
	state:   string `json:"state"`,
	repo_id: string `json:"repo_id"`,
	dest:    string `json:"dest"`,
	commits: []Delivery_Commit_View `json:"commits"`,
	error:   string `json:"error"`,
}

// GET chain commits: each submitted task's commits from its machine, in chain
// order. A machine that is offline costs only its own tasks.
delivery_chain_commits_handler :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Delivery_Records_Handlers)(ctx)
	auth, ok, refusal := require_auth_any(h.auth, req)
	if !ok do return refusal
	if h.repo == nil do return delivery_unavailable(req)
	rows, err := h.repo.chain_delivery(h.repo.ctx, auth.user_id, path_part(req.path, 5))
	if err.code != .None do return respond_error(err, req.request_id)
	out := make([dynamic]Chain_Task_Commits, context.temp_allocator)
	for row in rows.tasks {
		item := Chain_Task_Commits{task_id = row.task_id, state = row.state, repo_id = row.repo_id, dest = row.dest_ref}
		if row.head_sha == "" {
			item.error = "nothing submitted yet"
			append(&out, item)
			continue
		}
		a, aerr := delivery_task_args(h, auth.user_id, row.task_id, "commits")
		data := ""
		if aerr.code == .None {
			bridge, berr := delivery_pick_bridge(h, auth, a.row, "", false)
			aerr = berr
			if berr.code == .None do data, aerr = delivery_send_query(h, bridge, a)
		}
		if aerr.code != .None {
			item.error = aerr.message
		} else {
			Commits :: struct { commits: []Delivery_Commit_View }
			parsed: Commits
			if json.unmarshal_string(data, &parsed, allocator = context.temp_allocator) == nil do item.commits = parsed.commits
		}
		append(&out, item)
	}
	return respond_success_typed(out[:], req.request_id, auth_ctx_server_time(req))
}

repo_machines_handler :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Delivery_Records_Handlers)(ctx)
	auth, ok, refusal := require_auth_any(h.auth, req)
	if !ok do return refusal
	if h.repo == nil do return delivery_unavailable(req)
	repo_id := path_part(req.path, 4)
	repos, lerr := h.repo.list_repos(h.repo.ctx, auth.user_id, "")
	if lerr.code != .None do return respond_error(lerr, req.request_id)
	owned := false
	for r in repos do if r.repo_id == repo_id { owned = true; break }
	if !owned do return respond_error(domain.domain_error(.Not_Found, "repo not found"), req.request_id)
	machines, err := h.repo.list_machine_repos(h.repo.ctx, auth.user_id, repo_id)
	if err.code != .None do return respond_error(err, req.request_id)
	return respond_success_typed(machines, req.request_id, auth_ctx_server_time(req))
}
