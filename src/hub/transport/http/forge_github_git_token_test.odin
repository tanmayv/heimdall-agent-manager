package http

// C12.1: repo-scoped GitHub App tokens, against a stubbed GitHub API.

import "core:fmt"
import "core:mem/virtual"
import "core:strings"
import "core:testing"
import contracts "odin_test:contracts"
import sqlite "odin_test:hub/repository/sqlite"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import rb "odin_test:hub/service/remote_bridge"

// Stubbed GitHub: the repo acme/app is on installation gt_installation; the owner's
// login is "octo" with gt_permission; the mint answers gt_mint_status.
// Thread-local: tests run in parallel threads.
@(thread_local) gt_installation: i64
@(thread_local) gt_installation_status: int
@(thread_local) gt_permission: string
@(thread_local) gt_mint_status: int
@(thread_local) gt_mint_names: [dynamic]string
@(thread_local) gt_mint_installs: [dynamic]i64
@(thread_local) gt_permission_logins: [dynamic]string
@(thread_local) gt_permission_user_id: i64
@(thread_local) gt_logs: [dynamic]string

GT_MINTED :: "ghs_repo_scoped_TOKEN_SECRET"

@(private = "file")
gt_setup :: proc(t: ^testing.T) -> (^Forge_Fixture, string) {
	f := fg_setup(t)
	f.h.config.private_key = "-----BEGIN PRIVATE KEY-----"
	gt_installation, gt_installation_status, gt_permission, gt_mint_status = 42, 200, "write", 201
	gt_mint_names = make([dynamic]string, context.temp_allocator)
	gt_mint_installs = make([dynamic]i64, context.temp_allocator)
	gt_permission_logins = make([dynamic]string, context.temp_allocator)
	gt_logs = make([dynamic]string, context.temp_allocator)
	gt_permission_user_id = 7
	f.h.log = proc(line: string) { append(&gt_logs, strings.clone(line, context.temp_allocator)) }
	f.h.api.installation_token = proc(c: Forge_GitHub_Config, id: i64, now: i64) -> (string, i64, bool) {
		return fmt.tprintf("ghs_installation_%d", id), now + 3_600_000, true
	}
	f.h.api.repo_installation = proc(c: Forge_GitHub_Config, owner, name: string, now: i64) -> (i64, int, bool) {
		if owner != "acme" || name != "app" || gt_installation_status != 200 do return 0, gt_installation_status if gt_installation_status != 200 else 404, false
		return gt_installation, 200, true
	}
	f.h.api.repo_permission = proc(c: Forge_GitHub_Config, token, owner, name, login: string) -> (string, i64, int, bool) {
		append(&gt_permission_logins, strings.clone(login, context.temp_allocator))
		if token != fmt.tprintf("ghs_installation_%d", gt_installation) do return "", 0, 401, false
		return gt_permission, gt_permission_user_id, 200, true
	}
	f.h.api.repo_token = proc(c: Forge_GitHub_Config, installation_id: i64, name: string, now: i64) -> (string, string, int, bool) {
		append(&gt_mint_names, strings.clone(name, context.temp_allocator))
		append(&gt_mint_installs, installation_id)
		if gt_mint_status != 201 do return "", "", gt_mint_status, false
		return GT_MINTED, "2026-12-22T10:00:00Z", 201, true
	}
	owner := string(f.wire.owner)
	repo, err := f.delivery.create_repo(f.delivery.ctx, {owner_user_id = owner, name = "app", vcs = "git", remote_url_norm = "https://github.com/acme/app", default_branch = "main", created_at = 1}, "")
	testing.expectf(t, err.code == .None, "repo: %s", err.message)
	fg_link(t, f, owner, 42)
	testing.expect(t, f.forge.set_github_user(f.forge.ctx, owner, 7, "octo", 1).code == .None)
	return f, repo.repo_id
}

@(private = "file")
gt_mints :: proc(f: ^Forge_Fixture) -> []string {
	rows, _ := f.forge.list_token_mints(f.forge.ctx, string(f.wire.owner), 0)
	out := make([dynamic]string, context.temp_allocator)
	for r in rows do append(&out, fmt.tprintf("%s:%s:%s:%d", r.outcome, r.reason, r.bridge_id, r.installation_id))
	return out[:]
}

@(test)
test_forge_repo_token_narrowed_mint_sends_repositories_and_contents_write :: proc(t: ^testing.T) {
	testing.expect_value(t, forge_github_repo_token_body("app"), `{"repositories":["app"],"permissions":{"contents":"write"}}`)
	testing.expect_value(t, forge_github_repo_token_body(`a"b`), `{"repositories":["a\"b"],"permissions":{"contents":"write"}}`)
	f, repo_id := gt_setup(t)
	defer fg_close(f)
	tok, refusal := forge_github_repo_token(&f.h, string(f.wire.owner), "brg_remote", repo_id)
	testing.expect_value(t, refusal, Forge_Repo_Token_Refusal.None)
	testing.expect_value(t, tok.token, GT_MINTED)
	testing.expect_value(t, tok.expires_at, "2026-12-22T10:00:00Z") // GitHub's expiry, parsed, not assumed
	testing.expect_value(t, tok.installation_id, i64(42))
	testing.expect(t, len(gt_mint_names) == 1 && gt_mint_names[0] == "app" && gt_mint_installs[0] == 42, "minted for the one repo on its installation")
	testing.expect(t, len(gt_permission_logins) == 1 && gt_permission_logins[0] == "octo", "push permission checked for the owner's login")
	mints := gt_mints(f)
	testing.expect(t, len(mints) == 1 && mints[0] == "minted::brg_remote:42", strings.join(mints, ","))
}

@(test)
test_forge_repo_token_never_enters_the_picker_cache_or_storage :: proc(t: ^testing.T) {
	f, repo_id := gt_setup(t)
	defer fg_close(f)
	tok, refusal := forge_github_repo_token(&f.h, string(f.wire.owner), "brg_remote", repo_id)
	testing.expect_value(t, refusal, Forge_Repo_Token_Refusal.None)
	for _, cached in f.h.tokens.tokens do testing.expect(t, cached.token != tok.token, "the narrowed token is not cached with picker tokens")
	// Nothing persisted holds it: the audit table has no token column, and no row text contains it.
	rows, _ := f.forge.list_token_mints(f.forge.ctx, string(f.wire.owner), 0)
	for r in rows do testing.expect(t, !strings.contains(fmt.tprintf("%v", r), GT_MINTED), "token in an audit row")
}

@(test)
test_forge_repo_token_refusals_are_audited :: proc(t: ^testing.T) {
	Case :: struct {
		name: string,
		want: Forge_Repo_Token_Refusal,
	}
	cases := []Case{
		{"foreign repo", .Repo_Not_Found},
		{"non-GitHub repo", .Not_GitHub},
		{"not installed", .Not_Installed},
		{"installation linked by another owner", .Not_Linked},
		{"no stored login", .Reconnect_GitHub},
		{"read-only collaborator", .No_Push_Permission},
		{"App lacks Contents write", .App_Permission_Missing},
		{"GitHub down", .Unavailable},
	}
	for c in cases {
		f, repo_id := gt_setup(t)
		owner := string(f.wire.owner)
		target := repo_id
		switch c.want {
		case .Repo_Not_Found:
			other, _ := f.delivery.create_repo(f.delivery.ctx, {owner_user_id = "someone_else", name = "x", vcs = "git", remote_url_norm = "https://github.com/acme/x", default_branch = "main", created_at = 1}, "")
			target = other.repo_id
		case .Not_GitHub:
			gl, _ := f.delivery.create_repo(f.delivery.ctx, {owner_user_id = owner, name = "lab", vcs = "git", remote_url_norm = "https://gitlab.com/acme/app", default_branch = "main", created_at = 1}, "")
			target = gl.repo_id
		case .Not_Installed:
			gt_installation_status = 404
		case .Not_Linked:
			gt_installation = 77 // linked only by someone else
			fg_link(t, f, "someone_else", 77)
		case .Reconnect_GitHub:
			testing.expect(t, sqlite.exec(&f.wire.conn, "DELETE FROM forge_github_users;"))
		case .No_Push_Permission:
			gt_permission = "read"
		case .App_Permission_Missing:
			gt_mint_status = 422
		case .Unavailable:
			gt_mint_status = 502
		case .None, .Not_Configured, .Audit_Failed, .Repo_Moved, .No_Active_Work:
		}
		tok, refusal := forge_github_repo_token(&f.h, owner, "brg_remote", target)
		testing.expectf(t, refusal == c.want, "%s: %v", c.name, refusal)
		testing.expectf(t, tok.token == "", "%s: no token", c.name)
		mints := gt_mints(f)
		testing.expectf(t, len(mints) == 1 && strings.has_prefix(mints[0], fmt.tprintf("refused:%s:brg_remote:", FORGE_REPO_TOKEN_REASON[c.want])), "%s: %v", c.name, mints)
		if c.want == .No_Push_Permission || c.want == .Not_Linked || c.want == .Reconnect_GitHub {
			testing.expectf(t, len(gt_mint_names) == 0, "%s: nothing minted", c.name)
		}
		fg_close(f)
	}
	// "maintain" and "admin" may push too.
	for perm in ([]string{"maintain", "admin"}) {
		f, repo_id := gt_setup(t)
		gt_permission = perm
		_, refusal := forge_github_repo_token(&f.h, string(f.wire.owner), "brg_remote", repo_id)
		testing.expectf(t, refusal == .None, "%s: %v", perm, refusal)
		fg_close(f)
	}
	// No App private key: not configured, still audited.
	f, repo_id := gt_setup(t)
	defer fg_close(f)
	f.h.config.private_key = ""
	_, refusal := forge_github_repo_token(&f.h, string(f.wire.owner), "brg_remote", repo_id)
	testing.expect_value(t, refusal, Forge_Repo_Token_Refusal.Not_Configured)
}

@(test)
test_forge_repo_token_audit_failure_fails_closed :: proc(t: ^testing.T) {
	f, repo_id := gt_setup(t)
	defer fg_close(f)
	testing.expect(t, sqlite.exec(&f.wire.conn, "DROP TABLE forge_git_token_mints;"))
	tok, refusal := forge_github_repo_token(&f.h, string(f.wire.owner), "brg_remote", repo_id)
	testing.expect_value(t, refusal, Forge_Repo_Token_Refusal.Audit_Failed)
	testing.expect_value(t, tok.token, "")
	testing.expect_value(t, len(gt_mint_names), 1) // GitHub minted it; the hub discarded it
}

@(test)
test_forge_repo_token_github_repo_parts :: proc(t: ^testing.T) {
	cases := [][3]string{
		{"https://github.com/acme/app", "acme", "app"},
		{"https://github.com/Acme/App.git", "Acme", "App"},
		{"https://GitHub.com/acme/app", "acme", "app"},
		{"git@github.com:acme/app.git", "acme", "app"},
		{"https://gitlab.com/acme/app", "", ""},
		{"https://github.com/acme", "", ""},
		{"https://github.com/acme/app/extra", "", ""},
		{"https://github.com.evil.example/acme/app", "", ""},
	}
	for c in cases {
		o, n, ok := forge_github_repo_parts(c[0])
		testing.expectf(t, ok == (c[1] != "") && o == c[1] && n == c[2], "%s -> %s %s %v", c[0], o, n, ok)
	}
}

@(test)
test_forge_github_connect_stores_the_login_never_the_user_token :: proc(t: ^testing.T) {
	f := fg_setup(t)
	defer fg_close(f)
	info := []Forge_GitHub_Installation_Info{{id = 42, repository_selection = "selected"}}
	info[0].account.login, info[0].account.type = "acme", "Organization"
	fg_api_installs = info
	fg_api_token_ok = true
	f.h.api.current_user = proc(c: Forge_GitHub_Config, token: string) -> (i64, string, bool) {
		if token != "ghu_token" do return 0, "", false
		return 9001, "octo", true
	}
	state := "state-login"
	testing.expect(t, f.forge.put_state(f.forge.ctx, forge_state_hash(state), string(f.wire.owner), contracts.FORGE_GITHUB, delivery_now_ms() + 60_000).code == .None)
	callback := wire_cookie_request(f.wire, "GET", "/api/v1/forge/github/callback", "")
	callback.query = fmt.tprintf("code=good&state=%s", state)
	done := forge_github_callback_handler(&f.h, callback)
	testing.expect(t, strings.contains(fg_location(done), "github=connected"), fg_location(done))
	login, uid, found, err := f.forge.github_user(f.forge.ctx, string(f.wire.owner))
	testing.expect(t, err.code == .None && found && login == "octo" && uid == 9001, "the login and account id are stored")
	// The user token is nowhere in the database.
	// (abs of the minimum integer raises an error, so exec fails only if such a row exists)
	testing.expect(t, sqlite.exec(&f.wire.conn, "SELECT CASE WHEN EXISTS(SELECT 1 FROM forge_github_users WHERE login LIKE '%ghu_%' OR owner_user_id LIKE '%ghu_%') THEN abs(-9223372036854775808) END;"), "no user token in forge_github_users")
}

@(test)
test_forge_repo_token_absent_from_logs :: proc(t: ^testing.T) {
	// One successful mint and every refusal path, with the operator log captured.
	all_logs := make([dynamic]string, context.temp_allocator)
	setups := []proc(f: ^Forge_Fixture){
		proc(f: ^Forge_Fixture) {},                                  // success
		proc(f: ^Forge_Fixture) { gt_installation_status = 404 },    // not installed
		proc(f: ^Forge_Fixture) { gt_installation_status = 301 },    // moved
		proc(f: ^Forge_Fixture) { gt_permission = "read" },          // no push
		proc(f: ^Forge_Fixture) { gt_permission_user_id = 8 },       // renamed login
		proc(f: ^Forge_Fixture) { gt_mint_status = 422 },            // App permission missing
		proc(f: ^Forge_Fixture) { gt_mint_status = 500 },            // unavailable
		proc(f: ^Forge_Fixture) { _ = sqlite.exec(&f.wire.conn, "DROP TABLE forge_git_token_mints;") }, // audit fails
	}
	for setup in setups {
		f, repo_id := gt_setup(t)
		setup(f)
		_, _ = forge_github_repo_token(&f.h, string(f.wire.owner), "brg_remote", repo_id)
		for l in gt_logs do append(&all_logs, l)
		fg_close(f)
	}
	testing.expect(t, len(all_logs) >= 7, "refusals were logged")
	for l in all_logs {
		testing.expect(t, !strings.contains(l, GT_MINTED), l)
		testing.expect(t, !strings.contains(l, "ghs_installation_"), l)
		testing.expect(t, !strings.contains(l, "ghs_"), l)
	}
	joined := strings.join(all_logs[:], "\n", context.temp_allocator)
	testing.expect(t, strings.contains(joined, "reason=repo_moved") && strings.contains(joined, "audit_failed"), joined)
}

@(test)
test_forge_repo_token_renamed_login_needs_reconnect :: proc(t: ^testing.T) {
	f, repo_id := gt_setup(t)
	defer fg_close(f)
	gt_permission_user_id = 8 // GitHub says the login now belongs to another account
	tok, refusal := forge_github_repo_token(&f.h, string(f.wire.owner), "brg_remote", repo_id)
	testing.expect_value(t, refusal, Forge_Repo_Token_Refusal.Reconnect_GitHub)
	testing.expect_value(t, tok.token, "")
	testing.expect_value(t, len(gt_mint_names), 0)
}

@(test)
test_forge_repo_token_keeps_the_repo_name_case :: proc(t: ^testing.T) {
	f, _ := gt_setup(t)
	defer fg_close(f)
	f.h.api.repo_installation = proc(c: Forge_GitHub_Config, owner, name: string, now: i64) -> (i64, int, bool) {
		if owner != "Acme" || name != "App" do return 0, 404, false
		return 42, 200, true
	}
	repo, _ := f.delivery.create_repo(f.delivery.ctx, {owner_user_id = string(f.wire.owner), name = "App", vcs = "git", remote_url_norm = "https://github.com/Acme/App", default_branch = "main", created_at = 1}, "")
	_, refusal := forge_github_repo_token(&f.h, string(f.wire.owner), "brg_remote", repo.repo_id)
	testing.expect_value(t, refusal, Forge_Repo_Token_Refusal.None)
	testing.expect(t, len(gt_mint_names) == 1 && gt_mint_names[0] == "App", "the mint names the repo as GitHub has it")
}

@(test)
test_forge_github_reconnect_with_failing_user_lookup_forgets_the_old_login :: proc(t: ^testing.T) {
	f := fg_setup(t)
	defer fg_close(f)
	info := []Forge_GitHub_Installation_Info{{id = 42, repository_selection = "selected"}}
	info[0].account.login, info[0].account.type = "acme", "Organization"
	fg_api_installs = info
	fg_api_token_ok = true
	testing.expect(t, f.forge.set_github_user(f.forge.ctx, string(f.wire.owner), 1, "account_a", 1).code == .None)
	f.h.api.current_user = proc(c: Forge_GitHub_Config, token: string) -> (i64, string, bool) { return 0, "", false } // GET /user fails
	f.h.log = proc(line: string) {}
	state := "state-reconnect"
	testing.expect(t, f.forge.put_state(f.forge.ctx, forge_state_hash(state), string(f.wire.owner), contracts.FORGE_GITHUB, delivery_now_ms() + 60_000).code == .None)
	callback := wire_cookie_request(f.wire, "GET", "/api/v1/forge/github/callback", "")
	callback.query = fmt.tprintf("code=good&state=%s", state)
	_ = forge_github_callback_handler(&f.h, callback)
	_, _, found, _ := f.forge.github_user(f.forge.ctx, string(f.wire.owner))
	testing.expect(t, !found, "the old login (account A) is not kept")
}

// ---- C12.2: POST /api/v1/bridge/git-token ------------------------------------------------

@(private = "file")
Route_Fixture :: struct {
	f:       ^Forge_Fixture,
	repo_id: string,
	rimpl:   sqlite.Remote_Bridge_Repo_SQLite,
	rrepo:   iface.Remote_Bridge_Repository,
	rsvc:    rb.Service,
	bh:      Bridge_Handlers,
	gh:      Bridge_Git_Token_Handlers,
	headers: [1]contracts.HTTP_Header,
}

@(private = "file")
rt_setup :: proc(t: ^testing.T) -> ^Route_Fixture {
	r := new(Route_Fixture, context.temp_allocator)
	r.f, r.repo_id = gt_setup(t)
	w := r.f.wire
	r.rrepo = sqlite.new_remote_bridge_repository(&r.rimpl, &w.conn)
	r.rsvc = rb.new_service(&r.rrepo, &w.clock)
	_ = sqlite.exec(&w.conn, "DROP TRIGGER IF EXISTS remote_bridges_transition_guard;")
	rt_record(r, "connected")
	r.bh = Bridge_Handlers{bridges = &w.br_svc, remote_bridges = &r.rsvc}
	r.gh = Bridge_Git_Token_Handlers{bridges = &r.bh, forge = &r.f.h}
	r.headers = {{name = "Authorization", value = strings.concatenate({"Bearer ", w.bridge_token}, context.temp_allocator)}}
	// The repo's task, and a live work lease on the calling bridge.
	_, _, _ = iface.taskchain_save_task(&w.tc_repo, domain.Task{task_id = "task_gt", chain_id = w.chain_id, owner_user_id = w.owner, title = "t", state = .In_Progress, kind = .Task, created_at = "2026-12-22T00:00:00Z", updated_at = "2026-12-22T00:00:00Z"})
	testing.expect(t, sqlite.exec(&w.conn, fmt.tprintf("UPDATE tasks SET repo_id = '%s' WHERE task_id = 'task_gt';", r.repo_id)), "task repo")
	rt_lease(r, "work", w.bridge_pin)
	return r
}

@(private = "file")
rt_close :: proc(r: ^Route_Fixture) {
	bridge_git_token_handlers_destroy(&r.gh)
	fg_close(r.f)
}

@(private = "file")
rt_record :: proc(r: ^Route_Fixture, state: string) {
	w := r.f.wire
	_ = sqlite.exec(&w.conn, fmt.tprintf("INSERT INTO remote_bridges (owner_user_id, bridge_id, state, last_reason, created_at, updated_at) VALUES ('%s', '%s', '%s', 't', 't', 't') ON CONFLICT(owner_user_id) DO UPDATE SET bridge_id = excluded.bridge_id, state = excluded.state;", string(w.owner), w.bridge_pin, state))
	_ = sqlite.exec(&w.conn, fmt.tprintf("UPDATE bridges SET kind = 'remote' WHERE bridge_id = '%s';", w.bridge_pin))
}

@(private = "file")
rt_lease :: proc(r: ^Route_Fixture, kind, bridge_id: string, phase := "active") {
	w := r.f.wire
	_ = sqlite.exec(&w.conn, "DELETE FROM task_leases;")
	if kind == "" do return
	ok := sqlite.exec(&w.conn, fmt.tprintf("INSERT INTO task_leases (lease_id, task_id, chain_id, owner_user_id, attempt_no, holder_instance_id, kind, bridge_id, granted_at, expires_at, hard_deadline_at, delivery, phase) VALUES ('lease_gt', 'task_gt', '%s', '%s', 1, 'inst_gt', '%s', '%s', 't', 't', 't', 'wake', '%s');", string(w.chain_id), string(w.owner), kind, bridge_id, phase))
	assert(ok)
}

@(private = "file")
rt_call :: proc(r: ^Route_Fixture, repo_id: string, auth := true) -> Response {
	headers := r.headers[:] if auth else nil
	return bridge_git_token_handler(&r.gh, Request{method = "POST", path = "/api/v1/bridge/git-token", headers = headers, body = strings.concatenate({`{"repo_id":"`, repo_id, `"}`}, context.temp_allocator)})
}

@(test)
test_c122_remote_bridge_gets_a_token_its_expiry_and_the_github_account :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	r := rt_setup(t); defer rt_close(r)
	resp := rt_call(r, r.repo_id)
	testing.expectf(t, resp.status == 200, "status %d: %s", resp.status, resp.body)
	testing.expect(t, strings.contains(resp.body, GT_MINTED) && strings.contains(resp.body, `"expires_at":"2026-12-22T10:00:00Z"`), resp.body)
	// The data object carries exactly four keys: the token, its expiry, and the owner's
	// GitHub login and account id for the commit identity (E8-F2).
	i := strings.index(resp.body, `"data":{`)
	if testing.expect(t, i >= 0, resp.body) {
		data := resp.body[i + len(`"data":{`):]
		data = data[:strings.index_byte(data, '}')]
		testing.expectf(t, strings.count(data, `":`) == 4, "only token, expires_at, github_login and github_user_id: %s", data)
		testing.expectf(t, strings.contains(data, `"github_login":"octo"`) && strings.contains(data, `"github_user_id":7`), "the checked GitHub account: %s", data)
	}
	testing.expect(t, resp.sensitive, "the response is marked sensitive")
	for line in gt_logs do testing.expectf(t, !strings.contains(line, GT_MINTED), "token logged: %s", line)
	testing.expect_value(t, gt_mint_names[len(gt_mint_names) - 1], "app")
}

@(test)
test_c122_review_lease_and_pending_merge_get_a_token_others_are_refused :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	r := rt_setup(t); defer rt_close(r)
	w := r.f.wire
	rt_lease(r, "review", w.bridge_pin)
	testing.expect_value(t, rt_call(r, r.repo_id).status, 200)
	// A lease on another bridge, a waiting claim, or no lease: no_active_work.
	for c in ([]struct{kind, bridge, phase: string}{{"work", w.bridge_alt, "active"}, {"work", w.bridge_pin, "waiting"}, {"", "", ""}}) {
		rt_lease(r, c.kind, c.bridge, c.phase if c.phase != "" else "active")
		resp := rt_call(r, r.repo_id)
		testing.expectf(t, resp.status == 403 && strings.contains(resp.body, "no_active_work"), "%v: %d %s", c, resp.status, resp.body)
	}
	// Done with its merge pending, last worked on this bridge: allowed; once merged: refused.
	testing.expect(t, sqlite.exec(&w.conn, "UPDATE tasks SET state = 'done', merge_pending = 1 WHERE task_id = 'task_gt';"))
	testing.expect(t, sqlite.exec(&w.conn, strings.concatenate({`INSERT INTO task_events (task_id, chain_id, owner_user_id, ts_ms, kind, payload_json) VALUES ('task_gt', '`, string(w.chain_id), `', '`, string(w.owner), `', 1, 'lease_granted', '{"kind":"work","bridge_id":"`, w.bridge_pin, `"}');`}, context.temp_allocator)))
	testing.expect_value(t, rt_call(r, r.repo_id).status, 200)
	testing.expect(t, sqlite.exec(&w.conn, "UPDATE tasks SET merge_pending = 0 WHERE task_id = 'task_gt';"))
	testing.expect_value(t, rt_call(r, r.repo_id).status, 403)
	// Every request wrote one audit row, with no token in it.
	for m in gt_mints(r.f) do testing.expect(t, !strings.contains(m, GT_MINTED))
	testing.expect(t, len(gt_mints(r.f)) == 6, fmt.tprintf("%v", gt_mints(r.f))) // one per request
}

@(test)
test_c122_local_bridge_403_inactive_record_403_another_owners_repo_404_unauthenticated_401 :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	r := rt_setup(t); defer rt_close(r)
	w := r.f.wire
	testing.expect_value(t, rt_call(r, r.repo_id, auth = false).status, 401)
	// Another owner's repo: 404 (the owner-scoped lookup comes first).
	other, _ := r.f.delivery.create_repo(r.f.delivery.ctx, {owner_user_id = "someone_else", name = "x", vcs = "git", remote_url_norm = "https://github.com/acme/x", default_branch = "main", created_at = 1}, "")
	testing.expect_value(t, rt_call(r, other.repo_id).status, 404)
	// disabled / needs_reenroll record: 403. draining is still active (a drain's WIP push).
	for state in ([]string{"disabled", "needs_reenroll"}) {
		rt_record(r, state)
		resp := rt_call(r, r.repo_id)
		testing.expectf(t, resp.status == 403, "%s: %d", state, resp.status)
	}
	rt_record(r, "draining")
	testing.expect_value(t, rt_call(r, r.repo_id).status, 200)
	// A local bridge: 403.
	testing.expect(t, sqlite.exec(&w.conn, fmt.tprintf("UPDATE bridges SET kind = 'local' WHERE bridge_id = '%s';", w.bridge_pin)))
	testing.expect_value(t, rt_call(r, r.repo_id).status, 403)
	// A revoked bridge: 401.
	testing.expect(t, sqlite.exec(&w.conn, fmt.tprintf("UPDATE bridges SET kind = 'remote', revoked_at = '2026-12-22T00:00:00Z' WHERE bridge_id = '%s';", w.bridge_pin)))
	testing.expect_value(t, rt_call(r, r.repo_id).status, 401)
}

@(test)
test_c122_request_over_the_limit_gets_429_and_adds_no_audit_row :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	r := rt_setup(t); defer rt_close(r)
	r.gh.rate_per_hour = 3
	rt_lease(r, "", "") // refusals count too
	for _ in 0 ..< 3 do testing.expect_value(t, rt_call(r, r.repo_id).status, 403)
	before := len(gt_mints(r.f))
	resp := rt_call(r, r.repo_id)
	testing.expect_value(t, resp.status, 429)
	testing.expect_value(t, len(gt_mints(r.f)), before)
	testing.expect_value(t, r.gh.over_limit, u64(1))
}

// The rate-limit state outlives the request arena: each call runs on its own arena,
// destroyed between calls as server.odin does, and the count carries over.
@(test)
test_c122_rate_limit_state_survives_per_request_arenas :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	r := rt_setup(t); defer rt_close(r)
	r.gh.rate_per_hour = 1
	statuses: [2]int
	for i in 0 ..< 2 {
		arena: virtual.Arena
		assert(virtual.arena_init_growing(&arena) == nil)
		{
			context.allocator = virtual.arena_allocator(&arena)
			statuses[i] = rt_call(r, r.repo_id).status
		}
		virtual.arena_destroy(&arena)
	}
	testing.expectf(t, statuses[0] == 200 && statuses[1] == 429, "first counted, second over the limit: %v", statuses)
	testing.expect_value(t, r.gh.over_limit, u64(1))
}
