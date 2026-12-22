package http

import "core:crypto/hash"
import "core:encoding/json"
import "core:fmt"
import "core:strconv"
import "core:strings"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import platform "odin_test:hub/platform"
import auth_service "odin_test:hub/service/auth"
import webhooks "odin_test:hub/service/webhooks"
import httpc "odin_test:lib/httpc"
import libvcs "odin_test:lib/vcs"

// GitHub connection for delivery (contracts/forge_wire.odin).
//
// Connect: Settings asks for a URL (sign in with GitHub, or install the app),
// GitHub sends the browser back to the callback with an OAuth code, and the
// hub links every installation of its app that this GitHub user can see. The
// user token is used once, to list those installations, and never stored.
//
// Webhook: GitHub sends the app's pull_request events. Each names its
// installation; only the users who linked it have their chain PRs updated, and
// only for repos they track. Nothing polls GitHub.

FORGE_WEBHOOK_MAX_BODY :: 2 * 1024 * 1024

Forge_GitHub_Config :: struct {
	app_slug, client_id, client_secret, webhook_secret: string,
	// https://github.com and https://api.github.com unless set (GitHub Enterprise, tests).
	web_url, api_url: string,
	// Where the browser goes after connecting (the app's origin); "" = this hub.
	public_app_origin: string,
	// The app's private key (PEM): signs the app's JWT for installation tokens,
	// which list repositories. Optional: without it the picker isn't offered.
	private_key: string,
}

forge_github_configured :: proc(c: Forge_GitHub_Config) -> bool {
	return c.app_slug != "" && c.client_id != "" && c.client_secret != "" && c.webhook_secret != ""
}

Forge_GitHub_Installation_Info :: struct {
	id: i64,
	account: struct { login, type: string },
	repository_selection: string,
}

// The two GitHub calls of the connect flow, a seam for tests.
Forge_GitHub_Api :: struct {
	exchange_code:      proc(c: Forge_GitHub_Config, code: string) -> (token: string, ok: bool),
	list_installations: proc(c: Forge_GitHub_Config, token: string) -> (out: []Forge_GitHub_Installation_Info, ok: bool),
	// Installation-scoped calls (forge_github_repos.odin).
	installation_token: proc(c: Forge_GitHub_Config, installation_id: i64, now_ms: i64) -> (token: string, expires_ms: i64, ok: bool),
	list_repositories:  proc(c: Forge_GitHub_Config, token: string) -> (out: []Forge_GitHub_Repository_Info, ok: bool),
	// C12 (forge_github_git_token.odin): the user's login at connect, and the
	// repo-scoped mint's lookups. status is GitHub's HTTP status (0 = no answer).
	current_user:       proc(c: Forge_GitHub_Config, token: string) -> (id: i64, login: string, ok: bool),
	repo_installation:  proc(c: Forge_GitHub_Config, owner, name: string, now_ms: i64) -> (installation_id: i64, status: int, ok: bool),
	repo_permission:    proc(c: Forge_GitHub_Config, token, owner, name, login: string) -> (permission: string, user_id: i64, status: int, ok: bool),
	repo_token:         proc(c: Forge_GitHub_Config, installation_id: i64, name: string, now_ms: i64) -> (token, expires_at: string, status: int, ok: bool),
}

Forge_Handlers :: struct {
	auth:     ^auth_service.Auth_Service,
	forge:    ^iface.Forge_Repository,
	delivery: ^Delivery_Records_Handlers,
	config:   Forge_GitHub_Config,
	api:      Forge_GitHub_Api,
	now_ms:   proc() -> i64, // tests
	tokens:   Forge_Token_Cache,
	// Operator log lines (nil = stdout). A seam so tests can prove no secret is logged.
	log:      proc(line: string),
}

forge_log :: proc(h: ^Forge_Handlers, line: string) {
	if h.log != nil do h.log(line)
	else do fmt.println(line)
}

forge_now_ms :: proc(h: ^Forge_Handlers) -> i64 {
	if h.now_ms != nil do return h.now_ms()
	return delivery_now_ms()
}

forge_unavailable :: proc(req: Request) -> Response {
	return respond_error(domain.domain_error(.Conflict, "GitHub is not set up on this hub", `{"code":"forge_not_configured"}`), req.request_id)
}

forge_require_user :: proc(h: ^Forge_Handlers, req: Request) -> (contracts.Auth_Context, bool, Response) {
	auth, ok, refusal := require_auth(h.auth, req)
	if !ok do return auth, false, refusal
	if !contracts.is_user_auth(auth) do return auth, false, respond_error(domain.domain_error(.Forbidden, "only a signed-in person can connect GitHub"), req.request_id)
	return auth, true, {}
}

forge_web_base :: proc(c: Forge_GitHub_Config) -> string { return c.web_url if c.web_url != "" else "https://github.com" }
forge_api_base :: proc(c: Forge_GitHub_Config) -> string { return c.api_url if c.api_url != "" else "https://api.github.com" }

forge_state_hash :: proc(state: string) -> string {
	digest := hash.hash_string(.SHA256, state, context.temp_allocator)
	return platform.hex_encode(digest, context.temp_allocator)
}

// forge_manage_url is where the user changes which repos an installation sees.
forge_manage_url :: proc(c: Forge_GitHub_Config, inst: domain.Forge_GitHub_Installation) -> string {
	base, err := httpc.parse_url(forge_web_base(c))
	if err != .None do return ""
	id := fmt.tprintf("%d", inst.installation_id)
	path := []string{"organizations", inst.account_login, "settings", "installations", id} if inst.account_type == "Organization" else []string{"settings", "installations", id}
	out, berr := httpc.build_url(base, path, nil, context.temp_allocator)
	return out if berr == .None else ""
}

// GET /api/v1/forge/github
forge_github_status_handler :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Forge_Handlers)(ctx)
	auth, ok, refusal := forge_require_user(h, req)
	if !ok do return refusal
	out := contracts.Forge_GitHub_Status_Wire{configured = forge_github_configured(h.config), app_slug = h.config.app_slug,
		can_list_repositories = forge_github_configured(h.config) && h.config.private_key != ""}
	rows, err := h.forge.list_github(h.forge.ctx, auth.user_id)
	if err.code != .None do return respond_error(err, req.request_id)
	list := make([]contracts.Forge_GitHub_Installation_Wire, len(rows), context.temp_allocator)
	for r, i in rows {
		list[i] = {installation_id = r.installation_id, account_login = r.account_login, account_type = r.account_type,
			repository_selection = r.repository_selection, manage_url = forge_manage_url(h.config, r), created_at = r.created_at, updated_at = r.updated_at}
	}
	out.installations = list
	return respond_success_typed(out, req.request_id, auth_ctx_server_time(req))
}

// forge_connect_url makes a one-time state for owner and the GitHub page to
// send the browser to: "authorize" signs in (and links installations the
// user can already see), "install" installs the app on more accounts/repos.
forge_connect_url :: proc(h: ^Forge_Handlers, owner, mode: string) -> (string, domain.Domain_Error) {
	state, rok := platform.random_hex(32, context.temp_allocator)
	if !rok do return "", domain.domain_error(.Internal_Error, "could not start connecting GitHub")
	if err := h.forge.put_state(h.forge.ctx, forge_state_hash(state), owner, contracts.FORGE_GITHUB, forge_now_ms(h) + contracts.FORGE_GITHUB_CONNECT_STATE_TTL_MS); err.code != .None {
		return "", err
	}
	base, perr := httpc.parse_url(forge_web_base(h.config))
	if perr != .None do return "", domain.domain_error(.Internal_Error, "the GitHub address is not valid")
	out: string
	berr: httpc.Error
	if mode == "install" {
		out, berr = httpc.build_url(base, {"apps", h.config.app_slug, "installations", "new"}, {{"state", state}}, context.temp_allocator)
	} else {
		out, berr = httpc.build_url(base, {"login", "oauth", "authorize"}, {{"client_id", h.config.client_id}, {"state", state}}, context.temp_allocator)
	}
	if berr != .None do return "", domain.domain_error(.Internal_Error, "could not build the GitHub address")
	return out, {}
}

// POST /api/v1/forge/github/connect {mode?: "authorize" | "install"}
forge_github_connect_handler :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Forge_Handlers)(ctx)
	auth, ok, refusal := forge_require_user(h, req)
	if !ok do return refusal
	if !forge_github_configured(h.config) do return forge_unavailable(req)
	body: struct { mode: string }
	if strings.trim_space(req.body) != "" && json.unmarshal(transmute([]u8)req.body, &body, allocator = context.temp_allocator) != nil {
		return respond_error(domain.domain_error(.Validation_Failed, "invalid connect request"), req.request_id)
	}
	if body.mode != "" && body.mode != "authorize" && body.mode != "install" {
		return respond_error(domain.domain_error(.Validation_Failed, "mode must be authorize or install"), req.request_id)
	}
	url, err := forge_connect_url(h, auth.user_id, body.mode)
	if err.code != .None do return respond_error(err, req.request_id)
	return respond_success_typed(contracts.Forge_GitHub_Connect_Wire{url = url}, req.request_id, auth_ctx_server_time(req))
}

forge_settings_redirect :: proc(h: ^Forge_Handlers, result: string) -> Response {
	origin := strings.trim_right(h.config.public_app_origin, "/")
	location := strings.concatenate({origin, contracts.FORGE_GITHUB_SETTINGS_ROUTE, "?github=", result}, context.temp_allocator)
	return plain_response(302, "", {"Location", location}, {"Cache-Control", "no-store"}, {"Referrer-Policy", "no-referrer"})
}

// GET /api/v1/forge/github/callback?code&state[&installation_id&setup_action]
// The browser must carry the session of the user who started the connect:
// a state taken by another account links nothing (login CSRF).
forge_github_callback_handler :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Forge_Handlers)(ctx)
	// A browser page, not an API call: answer with a page to land on.
	auth, ok, _ := forge_require_user(h, req)
	if !ok do return forge_settings_redirect(h, contracts.FORGE_GITHUB_RESULT_SIGNIN)
	if !forge_github_configured(h.config) do return forge_settings_redirect(h, contracts.FORGE_GITHUB_RESULT_FAILED)
	state := query_value(req.query, "state")
	code := query_value(req.query, "code")
	if state == "" || len(state) > 256 do return forge_settings_redirect(h, contracts.FORGE_GITHUB_RESULT_FAILED)
	owner, valid, err := h.forge.take_state(h.forge.ctx, forge_state_hash(state), contracts.FORGE_GITHUB, forge_now_ms(h))
	if err.code != .None || !valid || owner != auth.user_id {
		fmt.printfln("ham-hub forge_github_connect_rejected reason=state")
		return forge_settings_redirect(h, contracts.FORGE_GITHUB_RESULT_FAILED)
	}
	if code == "" {
		// Installed without signing in (the app does not ask for it during
		// installation): sign in now, so the hub sees who may use it.
		if query_value(req.query, "error") != "" do return forge_settings_redirect(h, contracts.FORGE_GITHUB_RESULT_FAILED)
		url, uerr := forge_connect_url(h, auth.user_id, "authorize")
		if uerr.code != .None do return forge_settings_redirect(h, contracts.FORGE_GITHUB_RESULT_FAILED)
		return plain_response(302, "", {"Location", url}, {"Cache-Control", "no-store"}, {"Referrer-Policy", "no-referrer"})
	}
	if len(code) > 512 do return forge_settings_redirect(h, contracts.FORGE_GITHUB_RESULT_FAILED)
	token, tok := h.api.exchange_code(h.config, code)
	if !tok {
		fmt.printfln("ham-hub forge_github_connect_rejected reason=code_exchange")
		return forge_settings_redirect(h, contracts.FORGE_GITHUB_RESULT_FAILED)
	}
	// C12: remember who this GitHub user is (login only; the token is not kept), so
	// the hub can check their push permission before minting a repo token.
	// If the identity cannot be read or stored, the old one is forgotten: a later mint
	// answers reconnect_github instead of checking another account's permission.
	if h.api.current_user != nil && h.forge.set_github_user != nil {
		stored := false
		if uid, login, uok := h.api.current_user(h.config, token); uok {
			if uerr := h.forge.set_github_user(h.forge.ctx, auth.user_id, uid, forge_clip(login, 255), forge_now_ms(h)); uerr.code == .None {
				stored = true
			} else {
				forge_log(h, "ham-hub forge_github_connect_user_store_failed")
			}
		} else {
			forge_log(h, "ham-hub forge_github_connect_user_unknown")
		}
		if !stored && h.forge.clear_github_user != nil do _ = h.forge.clear_github_user(h.forge.ctx, auth.user_id)
	}
	installs, lok := h.api.list_installations(h.config, token)
	if !lok {
		fmt.printfln("ham-hub forge_github_connect_rejected reason=installations")
		return forge_settings_redirect(h, contracts.FORGE_GITHUB_RESULT_FAILED)
	}
	now := forge_now_ms(h)
	for inst in installs {
		if inst.id <= 0 do continue
		row := domain.Forge_GitHub_Installation{owner_user_id = auth.user_id, installation_id = inst.id,
			account_login = forge_clip(inst.account.login, 255), account_type = forge_clip(inst.account.type, 32),
			repository_selection = forge_clip(inst.repository_selection, 32), created_at = now, updated_at = now}
		if lerr := h.forge.link_github(h.forge.ctx, row); lerr.code != .None do return forge_settings_redirect(h, contracts.FORGE_GITHUB_RESULT_FAILED)
	}
	return forge_settings_redirect(h, contracts.FORGE_GITHUB_RESULT_CONNECTED if len(installs) > 0 else contracts.FORGE_GITHUB_RESULT_NONE)
}

forge_clip :: proc(s: string, n: int) -> string { return s[:min(len(s), n)] }

// DELETE /api/v1/forge/github/installations/{id}
forge_github_unlink_handler :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Forge_Handlers)(ctx)
	auth, ok, refusal := forge_require_user(h, req)
	if !ok do return refusal
	id, pok := strconv.parse_i64(path_part(req.path, 6))
	if !pok || id <= 0 do return respond_error(domain.domain_error(.Validation_Failed, "invalid installation id"), req.request_id)
	found, err := h.forge.unlink_github(h.forge.ctx, auth.user_id, id)
	if err.code != .None do return respond_error(err, req.request_id)
	if !found do return respond_error(domain.domain_error(.Not_Found, "installation not linked"), req.request_id)
	return respond_success(`{"unlinked":true}`, req.request_id, auth_ctx_server_time(req))
}

// --- webhook ---

Forge_GitHub_PR_Payload :: struct {
	action: string,
	number: i64,
	installation: struct { id: i64 },
	repository: struct { id: i64, html_url, clone_url, ssh_url: string },
	pull_request: struct {
		html_url, title, state, merge_commit_sha: string,
		draft, merged: bool,
		number: i64,
		head: struct { ref, sha: string, repo: Maybe(struct { id: i64 }) },
		base: struct { ref: string },
	},
}

// forge_github_pr_event reads a pull_request payload. Pure.
forge_github_pr_event :: proc(body: string) -> (domain.Forge_PR_Event, bool) {
	p: Forge_GitHub_PR_Payload
	if json.unmarshal(transmute([]u8)body, &p, allocator = context.temp_allocator) != nil do return {}, false
	pr := p.pull_request
	if p.installation.id <= 0 || !pr_url_ok(pr.html_url) do return {}, false
	ev := domain.Forge_PR_Event{installation_id = p.installation.id, action = p.action, number = pr.number if pr.number > 0 else p.number,
		url = strings.trim_space(pr.html_url), title = forge_clip(strings.trim_space(pr.title), 512),
		head_branch = pr.head.ref, base_branch = pr.base.ref,
		repo_urls = {p.repository.html_url, p.repository.clone_url, p.repository.ssh_url}}
	if head_sha := strings.to_lower(pr.head.sha, context.temp_allocator); pr_sha_ok(head_sha) do ev.head_sha = head_sha
	if head_repo, has := pr.head.repo.?; has do ev.head_repo_is_base = head_repo.id != 0 && head_repo.id == p.repository.id
	switch {
	case pr.merged:
		ev.state = "merged"
		sha := strings.to_lower(pr.merge_commit_sha, context.temp_allocator)
		if pr_sha_ok(sha) do ev.merge_sha = sha
	case pr.state == "closed": ev.state = "closed"
	case pr.draft: ev.state = "draft"
	case: ev.state = "open"
	}
	if !delivery_ref_ok(ev.head_branch) do ev.head_branch = ""
	if !delivery_ref_ok(ev.base_branch) do ev.base_branch = ""
	return ev, true
}

// forge_github_repo_for finds the owner's repo the event's repository is. Pure.
forge_github_repo_for :: proc(ev: domain.Forge_PR_Event, repos: []domain.Repo) -> string {
	for url in ev.repo_urls {
		if url == "" do continue
		key := pr_repo_key(libvcs.normalize_repo_url(url))
		if key == "" do continue
		for repo in repos do if pr_repo_key(repo.remote_url_norm) == key do return repo.repo_id
	}
	return ""
}

// forge_github_apply moves one owner's chain PRs for a pull_request event.
// A PR a chain lists is updated; a PR from a task's branch joins that task's
// chain. A merged PR is final: a late or replayed event never reopens it.
forge_github_apply :: proc(h: ^Forge_Handlers, owner: string, ev: domain.Forge_PR_Event) -> domain.Domain_Error {
	d := h.delivery
	if d == nil || d.repo == nil do return {}
	repos, err := d.repo.list_repos(d.repo.ctx, owner, "")
	if err.code != .None do return err
	repo_id := forge_github_repo_for(ev, repos)
	if repo_id == "" do return {}
	// A fork's branch only shares a name with a task branch.
	head := ev.head_branch if ev.head_repo_is_base else ""
	chains, cerr := d.repo.pr_chains(d.repo.ctx, owner, ev.url, repo_id, head)
	if cerr.code != .None do return cerr
	for chain in chains {
		prs, lerr := d.repo.list_prs(d.repo.ctx, owner, chain)
		if lerr.code != .None do return lerr
		existing := ""
		for pr in prs do if pr.url == ev.url { existing = pr.state; break }
		if existing == "" && ev.state == "closed" do continue // never tracked, and nothing to land
		pr := domain.Chain_PR{chain_id = chain, repo_id = repo_id, number = ev.number, url = ev.url, title = ev.title,
			head_branch = head, base_branch = ev.base_branch, state = ev.state, merge_sha = ev.merge_sha, head_sha = ev.head_sha, source = "forge"}
		if existing == "merged" do pr.state, pr.merge_sha, pr.head_sha = "", "", ""
		change, aerr := d.repo.add_pr(d.repo.ctx, owner, pr, nil, forge_now_ms(h))
		if aerr.code != .None do return aerr
		delivery_pr_publish(d, owner, change)
	}
	return {}
}

forge_github_webhook_handle :: proc(h: ^Forge_Handlers, event, body: string) -> domain.Domain_Error {
	switch event {
	case "installation":
		p: struct { action: string, installation: struct { id: i64 } }
		if json.unmarshal(transmute([]u8)body, &p, allocator = context.temp_allocator) != nil do return domain.domain_error(.Validation_Failed, "invalid installation event")
		if p.action == "deleted" && p.installation.id > 0 do return h.forge.drop_github(h.forge.ctx, p.installation.id)
	case "pull_request":
		ev, ok := forge_github_pr_event(body)
		if !ok do return domain.domain_error(.Validation_Failed, "invalid pull_request event")
		owners, err := h.forge.github_owners(h.forge.ctx, ev.installation_id)
		if err.code != .None do return err
		for owner in owners {
			if aerr := forge_github_apply(h, owner, ev); aerr.code != .None do return aerr
		}
	}
	return {}
}

// POST /api/v1/forge/github/webhook (public; X-Hub-Signature-256 is the auth)
forge_github_webhook_handler :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Forge_Handlers)(ctx)
	if h.config.webhook_secret == "" do return respond_error(domain.domain_error(.Not_Found, "not found"), req.request_id)
	if len(req.body) > FORGE_WEBHOOK_MAX_BODY do return respond_error(domain.domain_error(.Validation_Failed, "payload too large"), req.request_id)
	if !webhooks.signature_valid(h.config.webhook_secret, req.body, header_value(req.headers, webhooks.SIGNATURE_HEADER_GITHUB)) {
		return respond_error(domain.domain_error(.Unauthenticated, "invalid signature"), req.request_id)
	}
	event := header_value(req.headers, "X-GitHub-Event")
	delivery := header_value(req.headers, "X-GitHub-Delivery")
	if delivery == "" || len(delivery) > 128 do return respond_error(domain.domain_error(.Validation_Failed, "missing delivery id"), req.request_id)
	if event != "pull_request" && event != "installation" do return respond_success(`{"ignored":true}`, req.request_id, auth_ctx_server_time(req))
	first, nerr := h.forge.note_delivery(h.forge.ctx, delivery, forge_now_ms(h))
	if nerr.code != .None do return respond_error(nerr, req.request_id)
	if !first do return respond_success(`{"duplicate":true}`, req.request_id, auth_ctx_server_time(req))
	if err := forge_github_webhook_handle(h, event, req.body); err.code != .None {
		// Applying is idempotent: let a redelivery try again.
		_ = h.forge.forget_delivery(h.forge.ctx, delivery)
		return respond_error(err, req.request_id)
	}
	return respond_success(`{"received":true}`, req.request_id, auth_ctx_server_time(req))
}

// --- GitHub calls (httpc) ---

FORGE_GITHUB_UA :: "heimdall-hub"

forge_github_exchange_code :: proc(c: Forge_GitHub_Config, code: string) -> (string, bool) {
	base, err := httpc.parse_url(forge_web_base(c))
	if err != .None do return "", false
	res, serr := httpc.send({method = .POST, url = base, path = {"login", "oauth", "access_token"},
		headers = {httpc.accept_json(), httpc.user_agent(FORGE_GITHUB_UA)},
		body = httpc.form_body({{"client_id", c.client_id}, {"client_secret", c.client_secret}, {"code", code}}),
		timeout_ms = 15_000, max_response_bytes = 64 * 1024})
	defer httpc.response_destroy(&res)
	if serr != .None || res.status != 200 do return "", false
	out: struct { access_token, error: string }
	if json.unmarshal(transmute([]u8)httpc.text(res), &out, allocator = context.temp_allocator) != nil || out.error != "" || out.access_token == "" do return "", false
	return out.access_token, true
}

forge_github_list_installations :: proc(c: Forge_GitHub_Config, token: string) -> ([]Forge_GitHub_Installation_Info, bool) {
	base, err := httpc.parse_url(forge_api_base(c))
	if err != .None do return nil, false
	res, serr := httpc.send({method = .GET, url = base, path = {"user", "installations"}, query = {{"per_page", "100"}},
		headers = {httpc.bearer(token), httpc.accept("application/vnd.github+json"), {"X-GitHub-Api-Version", "2022-11-28"}, httpc.user_agent(FORGE_GITHUB_UA)},
		timeout_ms = 15_000, max_response_bytes = 4 * 1024 * 1024})
	defer httpc.response_destroy(&res)
	if serr != .None || res.status != 200 do return nil, false
	out: struct { installations: []Forge_GitHub_Installation_Info }
	if json.unmarshal(transmute([]u8)httpc.text(res), &out, allocator = context.temp_allocator) != nil do return nil, false
	return out.installations, true
}

FORGE_GITHUB_API :: Forge_GitHub_Api{exchange_code = forge_github_exchange_code, list_installations = forge_github_list_installations,
	installation_token = forge_github_installation_token, list_repositories = forge_github_list_repositories,
	current_user = forge_github_current_user, repo_installation = forge_github_repo_installation,
	repo_permission = forge_github_repo_permission, repo_token = forge_github_mint_repo_token}
