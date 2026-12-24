package http

// Repo-scoped GitHub App tokens for remote bridges (C12.1; plan
// docs/plans/c12-git-app-increments.md rev 3 §3.1-3.3). The HTTP route that calls
// this, and the "live work on this bridge" check, are C12.2.
//
// A token is minted only when, all decided on the hub:
//   - the repo is the owner's (owner-scoped lookup by repo_id) and on github.com;
//   - GitHub's installation for that repo is one this owner linked;
//   - the owner's GitHub login (stored at connect) has write, maintain or admin on it;
// and it is narrowed BY GITHUB to that one repository with contents:write only
// (POST /app/installations/{id}/access_tokens with a body). GitHub's 422 means the
// App lacks Contents write: app_permission_missing.
//
// The token is returned once: never stored, never logged, never put in the picker's
// Forge_Token_Cache. Every request (minted or refused) writes one audit row first; a
// mint whose audit row cannot be written is discarded (fails closed).

import "core:encoding/json"
import "core:fmt"
import "core:strings"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import httpc "odin_test:lib/httpc"
import libvcs "odin_test:lib/vcs"

Forge_Repo_Token_Refusal :: enum u8 {
	None,
	Not_Configured,         // this hub has no GitHub App private key
	Repo_Not_Found,         // no such repo for this owner
	Not_GitHub,             // the repo is not on github.com
	Not_Installed,          // the App is not installed on the repo
	Repo_Moved,             // GitHub answered 301: the repo was renamed or transferred
	Not_Linked,             // installed, but not on an installation this owner linked
	Reconnect_GitHub,       // the owner's GitHub login is unknown (connected before C12)
	No_Push_Permission,     // the owner cannot push to the repo on GitHub
	App_Permission_Missing, // the App lacks Contents: Read & write (GitHub 422)
	Unavailable,            // GitHub could not be reached or answered unexpectedly
	Audit_Failed,           // the audit row could not be written: the token is discarded
	No_Active_Work,         // C12.2: no live lease or pending merge for this repo on this bridge
}

@(rodata)
FORGE_REPO_TOKEN_REASON := [Forge_Repo_Token_Refusal]string {
	.None                   = "",
	.Not_Configured         = "not_configured",
	.Repo_Not_Found         = "repo_not_found",
	.Not_GitHub             = "not_github",
	.Not_Installed          = "not_installed",
	.Repo_Moved             = "repo_moved",
	.Not_Linked             = "not_linked",
	.Reconnect_GitHub       = "reconnect_github",
	.No_Push_Permission     = "no_push_permission",
	.App_Permission_Missing = "app_permission_missing",
	.Unavailable            = "github_unavailable",
	.Audit_Failed           = "audit_failed",
	.No_Active_Work         = "no_active_work",
}

Forge_Repo_Token :: struct {
	token:           string, // temp-allocated; hand to the caller only
	expires_at:      string, // GitHub's RFC 3339 expiry, as given
	installation_id: i64,
	// The owner's GitHub account, as just checked against the repo permission (E8-F2:
	// a cloud bridge commits as <login> <id+login@users.noreply.github.com>).
	github_login:    string,
	github_user_id:  i64,
}

// forge_github_repo_parts: owner and name of a github.com remote, in their original
// case (the mint's `repositories` list carries the name as GitHub has it).
forge_github_repo_parts :: proc(remote_url_norm: string) -> (owner, name: string, ok: bool) {
	norm := libvcs.normalize_repo_url(remote_url_norm)
	i := strings.index(norm, "://")
	if i < 0 do return "", "", false
	rest := norm[i + 3:]
	slash := strings.index_byte(rest, '/')
	if slash < 0 || strings.to_lower(rest[:slash], context.temp_allocator) != "github.com" do return "", "", false
	parts := strings.split(rest[slash + 1:], "/", context.temp_allocator)
	if len(parts) != 2 || parts[0] == "" || parts[1] == "" do return "", "", false
	name = strings.trim_suffix(parts[1], ".git")
	return parts[0], name, name != ""
}

@(private = "file")
audit :: proc(h: ^Forge_Handlers, owner, bridge_id, repo_id: string, installation_id: i64, refusal: Forge_Repo_Token_Refusal) -> bool {
	if h.forge == nil || h.forge.record_token_mint == nil do return false
	err := h.forge.record_token_mint(h.forge.ctx, iface.Forge_Token_Mint{
		owner_user_id = owner, bridge_id = bridge_id, repo_id = repo_id, installation_id = installation_id,
		outcome = "minted" if refusal == .None else "refused", reason = FORGE_REPO_TOKEN_REASON[refusal], created_at = forge_now_ms(h),
	})
	return err.code == .None
}

@(private = "file")
refuse :: proc(h: ^Forge_Handlers, owner, bridge_id, repo_id: string, installation_id: i64, refusal: Forge_Repo_Token_Refusal) -> (Forge_Repo_Token, Forge_Repo_Token_Refusal) {
	audited := audit(h, owner, bridge_id, repo_id, installation_id, refusal)
	forge_log(h, fmt.tprintf("ham-hub forge_repo_token_refused reason=%s%s", FORGE_REPO_TOKEN_REASON[refusal], "" if audited else " audit_failed"))
	return {}, refusal
}

// forge_github_repo_token mints a contents:write token for one of the owner's repos.
// scoped (C12.2's route): the repo must also be in the bridge's authorised set
// (iface.Forge_Repository.git_token_scope), checked after the owner-scoped repo lookup.
forge_github_repo_token :: proc(h: ^Forge_Handlers, owner, bridge_id, repo_id: string, scoped := false) -> (Forge_Repo_Token, Forge_Repo_Token_Refusal) {
	if !forge_github_configured(h.config) || h.config.private_key == "" || h.api.repo_installation == nil || h.api.repo_token == nil || h.api.repo_permission == nil ||
	   h.forge == nil || h.forge.list_github == nil || h.forge.github_user == nil || h.forge.record_token_mint == nil {
		return refuse(h, owner, bridge_id, repo_id, 0, .Not_Configured)
	}
	if h.delivery == nil || h.delivery.repo == nil do return refuse(h, owner, bridge_id, repo_id, 0, .Repo_Not_Found)
	repos, rerr := h.delivery.repo.list_repos(h.delivery.repo.ctx, owner, "")
	if rerr.code != .None do return refuse(h, owner, bridge_id, repo_id, 0, .Unavailable)
	remote := ""
	found := false
	for r in repos do if r.repo_id == repo_id {
		remote, found = r.remote_url_norm, true
		break
	}
	if !found do return refuse(h, owner, bridge_id, repo_id, 0, .Repo_Not_Found)
	if scoped {
		if h.forge.git_token_scope == nil do return refuse(h, owner, bridge_id, repo_id, 0, .Not_Configured)
		in_scope, serr := h.forge.git_token_scope(h.forge.ctx, owner, bridge_id, repo_id)
		if serr.code != .None do return refuse(h, owner, bridge_id, repo_id, 0, .Unavailable)
		if !in_scope do return refuse(h, owner, bridge_id, repo_id, 0, .No_Active_Work)
	}
	gh_owner, gh_name, gh_ok := forge_github_repo_parts(remote)
	if !gh_ok do return refuse(h, owner, bridge_id, repo_id, 0, .Not_GitHub)
	now := forge_now_ms(h)

	installation_id, istatus, iok := h.api.repo_installation(h.config, gh_owner, gh_name, now)
	if !iok {
		if istatus == 404 do return refuse(h, owner, bridge_id, repo_id, 0, .Not_Installed)
		// httpc never follows redirects (safe: a redirect cannot retarget the checks).
		if istatus == 301 || istatus == 307 || istatus == 308 do return refuse(h, owner, bridge_id, repo_id, 0, .Repo_Moved)
		return refuse(h, owner, bridge_id, repo_id, 0, .Unavailable)
	}
	links, lerr := h.forge.list_github(h.forge.ctx, owner)
	if lerr.code != .None do return refuse(h, owner, bridge_id, repo_id, installation_id, .Unavailable)
	linked := false
	for l in links do if l.installation_id == installation_id do linked = true
	if !linked do return refuse(h, owner, bridge_id, repo_id, installation_id, .Not_Linked)

	login, stored_user_id, has_login, uerr := h.forge.github_user(h.forge.ctx, owner)
	if uerr.code != .None do return refuse(h, owner, bridge_id, repo_id, installation_id, .Unavailable)
	if !has_login do return refuse(h, owner, bridge_id, repo_id, installation_id, .Reconnect_GitHub)
	// The installation-wide token (picker cache) only READS the permission here; it is
	// never handed out.
	inst_token, tok := forge_installation_token(h, installation_id)
	if !tok do return refuse(h, owner, bridge_id, repo_id, installation_id, .Unavailable)
	permission, perm_user_id, pstatus, pok := h.api.repo_permission(h.config, inst_token, gh_owner, gh_name, login)
	if !pok {
		if pstatus == 404 do return refuse(h, owner, bridge_id, repo_id, installation_id, .No_Push_Permission)
		return refuse(h, owner, bridge_id, repo_id, installation_id, .Unavailable)
	}
	// A renamed login may now belong to someone else: the account id must match.
	if stored_user_id != 0 && perm_user_id != stored_user_id do return refuse(h, owner, bridge_id, repo_id, installation_id, .Reconnect_GitHub)
	if permission != "admin" && permission != "maintain" && permission != "write" {
		return refuse(h, owner, bridge_id, repo_id, installation_id, .No_Push_Permission)
	}

	token, expires_at, mstatus, mok := h.api.repo_token(h.config, installation_id, gh_name, now)
	if !mok || token == "" {
		if mstatus == 422 do return refuse(h, owner, bridge_id, repo_id, installation_id, .App_Permission_Missing)
		return refuse(h, owner, bridge_id, repo_id, installation_id, .Unavailable)
	}
	// Audit before the token leaves this function; no row, no token.
	if !audit(h, owner, bridge_id, repo_id, installation_id, .None) {
		forge_log(h, fmt.tprintf("ham-hub forge_repo_token_refused reason=%s", FORGE_REPO_TOKEN_REASON[.Audit_Failed]))
		return {}, .Audit_Failed
	}
	return Forge_Repo_Token{token = token, expires_at = expires_at, installation_id = installation_id, github_login = login, github_user_id = perm_user_id}, .None
}

// --- GitHub calls (httpc), behind Forge_GitHub_Api for tests ---

// GET /repos/{owner}/{name}/installation with the App JWT.
forge_github_repo_installation :: proc(c: Forge_GitHub_Config, owner, name: string, now_ms: i64) -> (i64, int, bool) {
	jwt, jok := forge_github_app_jwt(c, now_ms)
	if !jok do return 0, 0, false
	base, err := httpc.parse_url(forge_api_base(c))
	if err != .None do return 0, 0, false
	res, serr := httpc.send({method = .GET, url = base, path = {"repos", owner, name, "installation"},
		headers = forge_github_headers(jwt), timeout_ms = 15_000, max_response_bytes = 64 * 1024})
	defer httpc.response_destroy(&res)
	if serr != .None || res.status != 200 do return 0, res.status, false
	out: struct { id: i64 }
	if json.unmarshal(transmute([]u8)httpc.text(res), &out, allocator = context.temp_allocator) != nil || out.id <= 0 do return 0, res.status, false
	return out.id, res.status, true
}

// GET /repos/{owner}/{name}/collaborators/{login}/permission with an installation token.
forge_github_repo_permission :: proc(c: Forge_GitHub_Config, token, owner, name, login: string) -> (string, i64, int, bool) {
	base, err := httpc.parse_url(forge_api_base(c))
	if err != .None do return "", 0, 0, false
	res, serr := httpc.send({method = .GET, url = base, path = {"repos", owner, name, "collaborators", login, "permission"},
		headers = forge_github_headers(token), timeout_ms = 15_000, max_response_bytes = 64 * 1024})
	defer httpc.response_destroy(&res)
	if serr != .None || res.status != 200 do return "", 0, res.status, false
	out: struct { permission: string, user: struct { id: i64, login: string } }
	if json.unmarshal(transmute([]u8)httpc.text(res), &out, allocator = context.temp_allocator) != nil do return "", 0, res.status, false
	return out.permission, out.user.id, res.status, true
}

FORGE_REPO_TOKEN_PERMISSIONS :: `{"contents":"write"}`

// forge_github_repo_token_body is the narrowing GitHub enforces: one repository,
// contents:write only.
forge_github_repo_token_body :: proc(name: string) -> string {
	repo, _ := json.marshal(name, allocator = context.temp_allocator)
	return fmt.tprintf(`{{"repositories":[%s],"permissions":%s}}`, string(repo), FORGE_REPO_TOKEN_PERMISSIONS)
}

// POST /app/installations/{id}/access_tokens with the narrowing body.
forge_github_mint_repo_token :: proc(c: Forge_GitHub_Config, installation_id: i64, name: string, now_ms: i64) -> (string, string, int, bool) {
	jwt, jok := forge_github_app_jwt(c, now_ms)
	if !jok do return "", "", 0, false
	base, err := httpc.parse_url(forge_api_base(c))
	if err != .None do return "", "", 0, false
	body := forge_github_repo_token_body(name)
	res, serr := httpc.send({method = .POST, url = base, path = {"app", "installations", fmt.tprintf("%d", installation_id), "access_tokens"},
		headers = forge_github_headers(jwt), body = httpc.raw_body("application/json", transmute([]byte)body),
		timeout_ms = 15_000, max_response_bytes = 64 * 1024})
	defer httpc.response_destroy(&res)
	if serr != .None || res.status != 201 do return "", "", res.status, false
	out: struct { token, expires_at: string }
	if json.unmarshal(transmute([]u8)httpc.text(res), &out, allocator = context.temp_allocator) != nil || out.token == "" || out.expires_at == "" {
		return "", "", res.status, false
	}
	return out.token, out.expires_at, res.status, true
}

// GET /user with the user's token (at connect only; the token is not kept).
forge_github_current_user :: proc(c: Forge_GitHub_Config, token: string) -> (i64, string, bool) {
	base, err := httpc.parse_url(forge_api_base(c))
	if err != .None do return 0, "", false
	res, serr := httpc.send({method = .GET, url = base, path = {"user"},
		headers = {httpc.bearer(token), httpc.accept("application/vnd.github+json"), {"X-GitHub-Api-Version", "2022-11-28"}, httpc.user_agent(FORGE_GITHUB_UA)},
		timeout_ms = 15_000, max_response_bytes = 256 * 1024})
	defer httpc.response_destroy(&res)
	if serr != .None || res.status != 200 do return 0, "", false
	out: struct { id: i64, login: string }
	if json.unmarshal(transmute([]u8)httpc.text(res), &out, allocator = context.temp_allocator) != nil || out.login == "" do return 0, "", false
	return out.id, out.login, true
}
