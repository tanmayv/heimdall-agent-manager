package http

import "core:encoding/json"
import "odin_test:contracts"
import domain "odin_test:hub/domain"
import sqlite "odin_test:hub/repository/sqlite"
import iface "odin_test:hub/repository/iface"
import taskv2 "odin_test:hub/service/taskv2"
import auth "odin_test:hub/service/auth"
import taskseal "odin_test:lib/taskseal"

Task_Prose_Handlers :: struct {
	auth: ^auth.Auth_Service,
	db: ^sqlite.Conn,
	engine: ^taskv2.Service,
}

// The Hub router matches wildcard path segments with *, not named parameters.
register_task_prose_routes :: proc(router: ^Router, handlers: ^Task_Prose_Handlers) {
	router_add(router, "GET", "/api/v1/bridge/task-prose/*", rawptr(handlers), task_prose_maintenance_handler)
	router_add(router, "POST", "/api/v1/bridge/task-prose/*", rawptr(handlers), task_prose_maintenance_handler)
}

task_prose_maintenance_handler :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Task_Prose_Handlers)(ctx)
	principal, authenticated, refusal := require_auth_or_bridge_token(h.auth, req)
	if !authenticated do return refusal
	if principal.kind != .Bridge_Token || principal.user_id == "" {
		return respond_error(domain.domain_error(.Forbidden, "bridge authentication is required"), req.request_id)
	}
	kind: taskseal.Kind
	switch path_part(req.path, 5) {
	case "brief": kind = .Brief
	case "handoff": kind = .Handoff
	case "proposal": kind = .Proposal
	case "task-event": kind = .Task_Event
	case: return respond_error(domain.domain_error(.Not_Found, "unknown task prose kind"), req.request_id)
	}
	if req.method == "GET" {
		after := i64(query_int(req.query, "after", 0))
		if after < 0 do return respond_error(domain.domain_error(.Validation_Failed, "invalid task prose cursor"), req.request_id)
		rows, next, err := sqlite.task_prose_page(h.db, principal.user_id, kind, after)
		if err.code != .None do return respond_error(err, req.request_id)
		resp := respond_success_typed(struct {owner: string, rows: []contracts.Task_Prose_Row, next: i64}{principal.user_id, rows, next}, req.request_id, auth_ctx_server_time(req))
		headers := make([]contracts.HTTP_Header, len(resp.headers) + 1, context.temp_allocator)
		copy(headers, resp.headers)
		headers[len(resp.headers)] = {"Cache-Control", "no-store"}
		resp.headers = headers
		resp.sensitive = true
		return resp
	}
	patch: contracts.Task_Prose_Patch
	if json.unmarshal_string(req.body, &patch, .JSON, context.temp_allocator) != nil || patch.row < 1 || len(patch.version) != 64 {
		return respond_error(domain.domain_error(.Validation_Failed, "invalid task prose patch"), req.request_id)
	}
	changed, err := task_prose_apply_and_refresh(h, principal.user_id, kind, patch)
	if err.code != .None do return respond_error(err, req.request_id)
	data, _ := json.marshal(struct {changed: bool}{changed}, allocator=context.temp_allocator)
	return respond_success(string(data), req.request_id, auth_ctx_server_time(req), 200)
}

// The facet and its persisted mechanical summary are one write. A failed
// projection rolls the facet back so an interruption cannot strand plaintext
// in a cached summary that a repeat run would otherwise skip.
task_prose_apply_and_refresh :: proc(h: ^Task_Prose_Handlers, owner: string, kind: taskseal.Kind, patch: contracts.Task_Prose_Patch) -> (bool, domain.Domain_Error) {
	if kind != .Handoff do return sqlite.task_prose_apply(h.db, owner, kind, patch)
	if h.engine == nil || h.engine.uow_factory == nil do return false, domain.domain_error(.Internal_Error, "summary transaction is unavailable")
	u, started, start_err := taskv2.begin_uow(h.engine)
	if !started do return false, start_err
	chain_id: domain.Task_Chain_ID
	changed, err := sqlite.task_prose_apply(h.db, owner, kind, patch, &chain_id)
	if changed && err.code == .None {
		chain, found, read_err := iface.taskchain_get_chain(h.engine.repo, chain_id)
		if read_err.code != .None {
			err = read_err
		} else if !found || chain.owner_user_id != domain.User_ID(owner) {
			err = domain.domain_error(.Not_Found, "handoff chain not found")
		} else {
			err = taskv2.rebuild_chain_summary_in_uow(h.engine, &u, chain)
		}
	}
	_, commit_err := taskv2.end_uow(h.engine, &u, err.code == .None)
	if err.code != .None do return false, err
	return changed && commit_err.code == .None, commit_err
}
