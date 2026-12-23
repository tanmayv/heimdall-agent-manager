package http

// POST /api/v1/bridge/git-token (C12.2; plan docs/plans/c12-git-app-increments.md
// rev 3 §3.2 and row 2). A remote (cloud) bridge asks for a GitHub token for ONE repo
// of its owner. In order:
//   bridge bearer → not revoked → per-bridge rate limit (429, counted, never audited)
//   → bridges.kind = remote AND the owner's record names this bridge in an active
//     state (sleeping, starting, connected, draining: a drain's WIP push is covered)
//   → plan check → body {repo_id}
//   → C12.1's mint, scoped: the owner-scoped repo lookup (404), then the authorised
//     set (a live work or review lease on this bridge, or a Done task whose merge is
//     pending from this bridge), then GitHub's checks; one audit row per request.
// The answer is {token, expires_at} only. The token is never stored or logged.

import "base:runtime"
import "core:encoding/json"
import "core:strings"
import "core:sync"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import bridge_service "odin_test:hub/service/bridge"
import project_service "odin_test:hub/service/project"
import rb "odin_test:hub/service/remote_bridge"
import metrics "odin_test:lib/metrics"

// HEIMDALL_REMOTE_GIT_TOKEN_RATE default: requests per bridge per hour, refusals included.
BRIDGE_GIT_TOKEN_RATE_DEFAULT :: 60
BRIDGE_GIT_TOKEN_WINDOW_MS :: 60 * 60 * 1000

Bridge_Git_Token_Handlers :: struct {
	bridges:       ^Bridge_Handlers,
	forge:         ^Forge_Handlers,
	rate_per_hour: int, // 0 = BRIDGE_GIT_TOKEN_RATE_DEFAULT
	mu:            sync.Mutex,
	// bridge_id -> request times (ms) inside the current hour. Heap-owned (the
	// handler runs on a per-request arena; this state outlives every request).
	windows:       map[string][dynamic]i64,
	// Requests refused by the limit, also counted in the hub metric
	// heimdall_limit_rejections_total{limit="remote_git_token_rate"}. No audit row.
	over_limit:    u64,
}

@(private = "file")
Git_Token_Wire :: struct {
	token:          string,
	expires_at:     string,
	// The commit identity a cloud bridge uses where none is configured (E8-F2).
	github_login:   string,
	github_user_id: i64,
}

// bridge_git_token_rate_ok counts this request against the bridge's hour and answers
// whether it is inside the limit. Requests over it are counted in over_limit only.
@(private = "file")
bridge_git_token_rate_ok :: proc(h: ^Bridge_Git_Token_Handlers, bridge_id: string, now: i64) -> bool {
	limit := h.rate_per_hour if h.rate_per_hour > 0 else BRIDGE_GIT_TOKEN_RATE_DEFAULT
	sync.mutex_lock(&h.mu)
	defer sync.mutex_unlock(&h.mu)
	heap := runtime.heap_allocator()
	if h.windows == nil do h.windows = make(map[string][dynamic]i64, 8, heap)
	ws, found := &h.windows[bridge_id]
	if !found {
		h.windows[strings.clone(bridge_id, heap)] = make([dynamic]i64, 0, 8, heap)
		ws = &h.windows[bridge_id]
	}
	// Drop the times older than an hour.
	keep := 0
	for t in ws^ do if now - t < BRIDGE_GIT_TOKEN_WINDOW_MS {ws^[keep] = t; keep += 1}
	resize(ws, keep)
	if len(ws^) >= limit {
		h.over_limit += 1
		if family := project_service.fleet_metrics.limit_rejections; family != nil do metrics.counter_inc(metrics.with(family, "remote_git_token_rate"))
		return false
	}
	append(ws, now)
	return true
}

// bridge_git_token_status maps a mint refusal to its HTTP error (the reason is the
// details code; never GitHub's or the token's text).
@(private = "file")
bridge_git_token_error :: proc(r: Forge_Repo_Token_Refusal) -> domain.Domain_Error {
	code := domain.Error_Code.Forbidden
	msg := "the hub cannot give this bridge a token for that repository"
	#partial switch r {
	case .Repo_Not_Found:
		code, msg = .Not_Found, "repository not found"
	case .No_Active_Work:
		msg = "a cloud bridge can reach this repo only while it has work for it"
	case .Not_GitHub:
		msg = "remote bridges support GitHub repositories only"
	case .Not_Installed, .Not_Linked:
		msg = "the Heimdall GitHub App is not installed for this repository on your account"
	case .No_Push_Permission:
		msg = "your GitHub account cannot push to this repository"
	case .Reconnect_GitHub:
		code, msg = .Conflict, "connect GitHub again in Settings so the hub knows your GitHub login"
	case .App_Permission_Missing:
		code, msg = .Conflict, "accept the Heimdall GitHub App's new permission (Contents: Read and write) in GitHub, then retry"
	case .Repo_Moved:
		code, msg = .Conflict, "the repository was renamed or moved on GitHub; update it in Heimdall"
	case .Not_Configured:
		code, msg = .Not_Implemented, "this hub has no GitHub App configured for cloud bridges"
	case .Unavailable:
		code, msg = .Bridge_Timeout, "GitHub could not be reached; retry"
	case .Audit_Failed:
		code, msg = .Internal_Error, "the token request could not be recorded; retry"
	}
	e := domain.domain_error(code, msg)
	e.details_json = strings.concatenate({`{"code":"`, FORGE_REPO_TOKEN_REASON[r], `"}`}, context.temp_allocator)
	e.cause = FORGE_REPO_TOKEN_REASON[r]
	return e
}

bridge_git_token_handler :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Bridge_Git_Token_Handlers)(ctx)
	if h == nil || h.bridges == nil || h.forge == nil do return respond_error(domain.domain_error(.Internal_Error, "git tokens are not configured"), req.request_id)
	bridge_auth, ok, refusal := require_bridge_bearer(h.bridges, req)
	if !ok do return refusal
	bridge, found, lookup_err := iface.bridge_get_bridge(h.bridges.bridges.repo, bridge_auth.bridge_id)
	if !found do return respond_error(domain.domain_error(.Unauthenticated, "unknown bridge") if lookup_err.code == .None || lookup_err.code == .Not_Found else lookup_err, req.request_id)
	defer domain.bridge_destroy(&bridge)
	if bridge.revoked_at != "" || bridge.status == .Revoked do return respond_error(domain.domain_error(.Unauthenticated, "this bridge is revoked"), req.request_id)
	if !bridge_git_token_rate_ok(h, bridge.bridge_id, forge_now_ms(h.forge)) {
		return respond_error(domain.domain_error(.Rate_Limited, "too many git token requests from this bridge; retry later"), req.request_id)
	}
	// Remote only: its kind, and the owner's record naming it in an active state.
	if h.bridges.remote_bridges == nil do return respond_error(domain.domain_error(.Forbidden, "git tokens are for cloud bridges only"), req.request_id)
	kind, kfound, kerr := iface.remote_bridge_bridge_kind(h.bridges.remote_bridges.repo, bridge.bridge_id)
	if kerr.code != .None do return respond_error(kerr, req.request_id)
	if !kfound || kind != "remote" do return respond_error(domain.domain_error(.Forbidden, "git tokens are for cloud bridges only"), req.request_id)
	active, aerr := rb.unlock_allowed(h.bridges.remote_bridges, bridge.owner_user_id, bridge.bridge_id)
	if aerr.code != .None && aerr.code != .Not_Found do return respond_error(aerr, req.request_id)
	if !active do return respond_error(domain.domain_error(.Forbidden, "this cloud bridge is not active"), req.request_id)
	if plan_err := bridge_service.check_bridge_plan(h.bridges.bridges, bridge); plan_err.code != .None do return respond_error(plan_err, req.request_id)
	repo_id := strings.trim_space(json_string(req.body, "repo_id"))
	if repo_id == "" do return respond_error(domain.domain_error(.Validation_Failed, "repo_id is required"), req.request_id)
	minted, why := forge_github_repo_token(h.forge, string(bridge.owner_user_id), bridge.bridge_id, repo_id, scoped = true)
	if why != .None do return respond_error(bridge_git_token_error(why), req.request_id)
	body, merr := json.marshal(Git_Token_Wire{token = minted.token, expires_at = minted.expires_at, github_login = minted.github_login, github_user_id = minted.github_user_id}, allocator = context.temp_allocator)
	if merr != nil do return respond_error(domain.domain_error(.Internal_Error, "could not encode the token"), req.request_id)
	resp := respond_success(string(body), req.request_id, auth_ctx_server_time(req))
	resp.sensitive = true
	return resp
}

// bridge_git_token_handlers_destroy frees the rate windows (tests).
bridge_git_token_handlers_destroy :: proc(h: ^Bridge_Git_Token_Handlers) {
	for k, v in h.windows {delete(k, runtime.heap_allocator()); delete(v)}
	delete(h.windows)
	h.windows = nil
}
