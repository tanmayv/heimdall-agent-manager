package http

import "base:runtime"

import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:sync"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import httpc "odin_test:lib/httpc"
import rsasign "odin_test:lib/rsasign"

// Listing the repositories a user's GitHub installations can see, for the
// project page's picker (contracts/forge_wire.odin).
//
// The app's private key signs a JWT (10 minutes); GitHub exchanges it for an
// installation token (1 hour), kept in memory until 5 minutes before it
// expires. Tokens are read-only, scoped to one installation, never stored.

FORGE_TOKEN_SLACK_MS :: 5 * 60 * 1000
FORGE_REPOS_PAGES :: contracts.FORGE_GITHUB_REPOS_MAX_PER_INSTALLATION / 100

Forge_GitHub_Repository_Info :: struct {
	name, full_name, default_branch, clone_url, html_url, pushed_at: string,
	private: bool,
	owner: struct { login, type: string },
}

Forge_Token :: struct { token: string, expires_ms: i64 }

Forge_Token_Cache :: struct {
	mutex:  sync.Mutex,
	tokens: map[i64]Forge_Token,
}

// forge_installation_token reuses a cached token until shortly before it
// expires, else asks GitHub for a new one.
forge_installation_token :: proc(h: ^Forge_Handlers, installation_id: i64) -> (string, bool) {
	now := forge_now_ms(h)
	sync.mutex_lock(&h.tokens.mutex)
	if t, ok := h.tokens.tokens[installation_id]; ok && t.expires_ms - FORGE_TOKEN_SLACK_MS > now {
		token := strings.clone(t.token, context.temp_allocator)
		sync.mutex_unlock(&h.tokens.mutex)
		return token, true
	}
	sync.mutex_unlock(&h.tokens.mutex)
	if h.api.installation_token == nil do return "", false
	token, expires, ok := h.api.installation_token(h.config, installation_id, now)
	if !ok || token == "" do return "", false
	sync.mutex_lock(&h.tokens.mutex)
	defer sync.mutex_unlock(&h.tokens.mutex)
	// Heap-owned: the cache outlives the request arena this runs on (C12.2 review).
	heap := runtime.heap_allocator()
	if h.tokens.tokens == nil do h.tokens.tokens = make(map[i64]Forge_Token, 4, heap)
	if old, had := h.tokens.tokens[installation_id]; had do delete(old.token, heap)
	h.tokens.tokens[installation_id] = {token = strings.clone(token, heap), expires_ms = expires}
	return token, true
}

forge_github_repository_wire :: proc(installation_id: i64, r: Forge_GitHub_Repository_Info) -> (contracts.Forge_GitHub_Repository_Wire, bool) {
	if !strings.has_prefix(r.clone_url, "https://") || !strings.has_prefix(r.html_url, "https://") || r.full_name == "" do return {}, false
	branch := r.default_branch if delivery_ref_ok(r.default_branch) else ""
	return {installation_id = installation_id, full_name = forge_clip(r.full_name, 255), name = forge_clip(r.name, 255),
		owner_login = forge_clip(r.owner.login, 255), owner_type = forge_clip(r.owner.type, 32), private = r.private,
		default_branch = branch, clone_url = r.clone_url, html_url = r.html_url, pushed_at = forge_clip(r.pushed_at, 40)}, true
}

// GET /api/v1/forge/github/repositories
forge_github_repositories_handler :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Forge_Handlers)(ctx)
	auth, ok, refusal := forge_require_user(h, req)
	if !ok do return refusal
	if !forge_github_configured(h.config) || h.config.private_key == "" {
		return respond_error(domain.domain_error(.Conflict, "this hub can't list GitHub repositories yet: it needs the GitHub App's private key", `{"code":"forge_repositories_unavailable"}`), req.request_id)
	}
	installs, err := h.forge.list_github(h.forge.ctx, auth.user_id)
	if err.code != .None do return respond_error(err, req.request_id)
	out := make([dynamic]contracts.Forge_GitHub_Repository_Wire, context.temp_allocator)
	partial := false
	seen := make(map[string]bool, context.temp_allocator)
	for inst in installs {
		token, tok := forge_installation_token(h, inst.installation_id)
		repos: []Forge_GitHub_Repository_Info
		lok := false
		if tok && h.api.list_repositories != nil do repos, lok = h.api.list_repositories(h.config, token)
		if !lok {
			partial = true
			continue
		}
		for r in repos {
			wire, wok := forge_github_repository_wire(inst.installation_id, r)
			if !wok || seen[wire.full_name] do continue
			seen[wire.full_name] = true
			append(&out, wire)
		}
	}
	return respond_success_typed(contracts.Forge_GitHub_Repositories_Wire{repositories = out[:], partial = partial}, req.request_id, auth_ctx_server_time(req))
}

// --- GitHub calls (httpc) ---

forge_github_headers :: proc(token: string) -> []httpc.Header {
	out := make([]httpc.Header, 4, context.temp_allocator)
	out[0] = httpc.bearer(token)
	out[1] = httpc.accept("application/vnd.github+json")
	out[2] = {"X-GitHub-Api-Version", "2022-11-28"}
	out[3] = httpc.user_agent(FORGE_GITHUB_UA)
	return out
}

// forge_github_app_jwt: issued a minute in the past (clock drift), valid for
// 9 minutes; the client ID is the issuer.
forge_github_app_jwt :: proc(c: Forge_GitHub_Config, now_ms: i64) -> (string, bool) {
	now := now_ms / 1000
	iss, _ := json.marshal(c.client_id, allocator = context.temp_allocator)
	claims := fmt.tprintf(`{{"iat":%d,"exp":%d,"iss":%s}}`, now - 60, now + 540, string(iss))
	return rsasign.jwt_rs256(c.private_key, claims, context.temp_allocator)
}

forge_github_installation_token :: proc(c: Forge_GitHub_Config, installation_id: i64, now_ms: i64) -> (string, i64, bool) {
	jwt, jok := forge_github_app_jwt(c, now_ms)
	if !jok do return "", 0, false
	base, err := httpc.parse_url(forge_api_base(c))
	if err != .None do return "", 0, false
	res, serr := httpc.send({method = .POST, url = base, path = {"app", "installations", fmt.tprintf("%d", installation_id), "access_tokens"},
		headers = forge_github_headers(jwt), timeout_ms = 15_000, max_response_bytes = 64 * 1024})
	defer httpc.response_destroy(&res)
	if serr != .None || res.status != 201 do return "", 0, false
	out: struct { token: string }
	if json.unmarshal(transmute([]u8)httpc.text(res), &out, allocator = context.temp_allocator) != nil || out.token == "" do return "", 0, false
	// GitHub gives an hour; count from now rather than parse expires_at.
	return out.token, now_ms + 55 * 60 * 1000, true
}

forge_github_list_repositories :: proc(c: Forge_GitHub_Config, token: string) -> ([]Forge_GitHub_Repository_Info, bool) {
	base, err := httpc.parse_url(forge_api_base(c))
	if err != .None do return nil, false
	all := make([dynamic]Forge_GitHub_Repository_Info, context.temp_allocator)
	for page in 1 ..= FORGE_REPOS_PAGES {
		res, serr := httpc.send({method = .GET, url = base, path = {"installation", "repositories"},
			query = {{"per_page", "100"}, {"page", fmt.tprintf("%d", page)}},
			headers = forge_github_headers(token), timeout_ms = 15_000, max_response_bytes = 8 * 1024 * 1024})
		if serr != .None || res.status != 200 {
			httpc.response_destroy(&res)
			return nil, false
		}
		out: struct { total_count: int, repositories: []Forge_GitHub_Repository_Info }
		perr := json.unmarshal(transmute([]u8)httpc.text(res), &out, allocator = context.temp_allocator)
		httpc.response_destroy(&res)
		if perr != nil do return nil, false
		append(&all, ..out.repositories)
		if len(out.repositories) < 100 || len(all) >= out.total_count do break
	}
	return all[:], true
}
