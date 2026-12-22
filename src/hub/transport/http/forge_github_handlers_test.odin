package http

import "base:runtime"
import "core:fmt"
import "core:strings"
import "core:testing"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import sqlite "odin_test:hub/repository/sqlite"
import webhooks "odin_test:hub/service/webhooks"
import httpc "odin_test:lib/httpc"

FG_SECRET :: "whsec_test"
FG_URL :: "https://github.com/acme/app/pull/7"
FG_SHA :: "0123456789abcdef0123456789abcdef01234567"

Forge_Fixture :: struct {
	wire:     ^wire_fixture,
	forge:    iface.Forge_Repository,
	delivery: iface.Delivery_Records_Repository,
	dh:       Delivery_Records_Handlers,
	h:        Forge_Handlers,
	curl_ok:  bool,
}

// The GitHub user of the stubbed connect flow sees installation 42.
fg_api_installs: []Forge_GitHub_Installation_Info
fg_api_token_ok := true

fg_setup :: proc(t: ^testing.T) -> ^Forge_Fixture {
	f := new(Forge_Fixture)
	// Building the GitHub address needs the pinned libcurl; hosts without it
	// skip only that check (callback and webhook need no curl).
	f.curl_ok, _ = httpc.init()
	f.wire = wire_setup(t, "forge")
	f.forge = sqlite.new_forge_repository(&f.wire.conn)
	f.delivery = sqlite.new_delivery_records_repository(&f.wire.conn)
	f.dh = Delivery_Records_Handlers{auth = &f.wire.auth_svc, repo = &f.delivery}
	f.h = Forge_Handlers{auth = &f.wire.auth_svc, forge = &f.forge, delivery = &f.dh,
		config = {app_slug = "heimdall-test", client_id = "Iv1.test", client_secret = "secret", webhook_secret = FG_SECRET, public_app_origin = "https://app.example"},
		api = {
			exchange_code = proc(c: Forge_GitHub_Config, code: string) -> (string, bool) { return "ghu_token", fg_api_token_ok && code == "good" },
			list_installations = proc(c: Forge_GitHub_Config, token: string) -> ([]Forge_GitHub_Installation_Info, bool) { return fg_api_installs, token == "ghu_token" },
		}}
	return f
}

fg_close :: proc(f: ^Forge_Fixture) {
	for _, v in f.h.tokens.tokens do delete(v.token, runtime.heap_allocator())
	delete(f.h.tokens.tokens)
	wire_teardown(f.wire)
	free(f)
}

// fg_seed: a repo for acme/app and task_fg on branch heimdall/task_fg in the
// fixture chain, submitted (not_pushed).
fg_seed :: proc(t: ^testing.T, f: ^Forge_Fixture) -> string {
	owner := string(f.wire.owner)
	repo, err := f.delivery.create_repo(f.delivery.ctx, {owner_user_id = owner, name = "app", vcs = "git", remote_url_norm = "https://github.com/acme/app", default_branch = "main", created_at = 1}, "")
	testing.expectf(t, err.code == .None, "repo: %s", err.message)
	ok := sqlite.exec(&f.wire.conn, fmt.tprintf(`
INSERT INTO tasks(task_id,chain_id,owner_user_id,title,publish_state,state,kind,created_at,updated_at) VALUES('task_fg','%s','%s','FG','published','done','task','','');
INSERT INTO task_delivery(task_id,owner_user_id,chain_id,project_id,repo_id,dest_ref,bridge_id,state,branch,head_sha,source,observed_at,updated_at)
VALUES('task_fg','%s','%s','','%s','main','','pushed','heimdall/task_fg','%s','submit',1,1);`, f.wire.chain_id, owner, owner, f.wire.chain_id, repo.repo_id, FG_SHA))
	testing.expect(t, ok, "seed task")
	return repo.repo_id
}

fg_link :: proc(t: ^testing.T, f: ^Forge_Fixture, owner: string, id: i64) {
	testing.expect(t, f.forge.link_github(f.forge.ctx, {owner_user_id = owner, installation_id = id, account_login = "acme", account_type = "Organization", created_at = 1, updated_at = 1}).code == .None)
}

fg_pr_body :: proc(action, state: string, merged: bool, head := "heimdall/task_fg", installation := i64(42), fork := false, head_sha := "") -> string {
	head_repo := 99 if fork else 5
	return fmt.tprintf(`{{"action":"%s","number":7,"installation":{{"id":%d}},
"repository":{{"id":5,"html_url":"https://github.com/acme/app","clone_url":"https://github.com/acme/app.git","ssh_url":"git@github.com:acme/app.git"}},
"pull_request":{{"number":7,"html_url":"%s","title":"Add things","state":"%s","draft":false,"merged":%v,"merge_commit_sha":"%s",
"head":{{"ref":"%s","sha":"%s","repo":{{"id":%d}}}},"base":{{"ref":"main"}}}}}}`, action, installation, FG_URL, state, merged, FG_SHA if merged else "", head, head_sha, head_repo)
}

fg_hook :: proc(f: ^Forge_Fixture, event, delivery, body: string, secret := FG_SECRET) -> Response {
	headers := make([]contracts.HTTP_Header, 3, context.temp_allocator)
	headers[0] = {webhooks.SIGNATURE_HEADER_GITHUB, webhooks.sign(secret, body)}
	headers[1] = {"X-GitHub-Event", event}
	headers[2] = {"X-GitHub-Delivery", delivery}
	return forge_github_webhook_handler(&f.h, Request{method = "POST", path = "/api/v1/forge/github/webhook", body = body, headers = headers, request_id = "req_fg", remote_addr = "140.82.112.1:443"})
}

fg_row :: proc(f: ^Forge_Fixture) -> domain.Task_Delivery {
	row, _, _ := f.delivery.task_delivery(f.delivery.ctx, string(f.wire.owner), "task_fg")
	return row
}

@(test)
test_forge_github_pr_event_reads_state_and_fork :: proc(t: ^testing.T) {
	ev, ok := forge_github_pr_event(fg_pr_body("closed", "closed", true))
	testing.expect(t, ok)
	testing.expect_value(t, ev.state, "merged")
	testing.expect_value(t, ev.merge_sha, FG_SHA)
	testing.expect_value(t, ev.installation_id, i64(42))
	testing.expect_value(t, ev.head_branch, "heimdall/task_fg")
	testing.expect(t, ev.head_repo_is_base)
	fork, _ := forge_github_pr_event(fg_pr_body("opened", "open", false, fork = true))
	testing.expect_value(t, fork.state, "open")
	testing.expect(t, !fork.head_repo_is_base, "a fork's branch is not the base repo's")
	closed, _ := forge_github_pr_event(fg_pr_body("closed", "closed", false))
	testing.expect_value(t, closed.state, "closed")
	_, bad := forge_github_pr_event(`{"action":"opened"}`)
	testing.expect(t, !bad, "no installation, no PR link")
}

@(test)
test_forge_github_webhook_links_and_lands_a_task_branch_pr :: proc(t: ^testing.T) {
	f := fg_setup(t)
	defer fg_close(f)
	_ = fg_seed(t, f)
	fg_link(t, f, string(f.wire.owner), 42)

	// A bad signature is refused and changes nothing.
	bad := fg_hook(f, "pull_request", "d0", fg_pr_body("opened", "open", false), "wrong")
	testing.expect_value(t, bad.status, 401)

	opened := fg_hook(f, "pull_request", "d1", fg_pr_body("opened", "open", false))
	testing.expectf(t, opened.status == 200, "opened: %d %s", opened.status, opened.body)
	prs, _ := f.delivery.list_prs(f.delivery.ctx, string(f.wire.owner), string(f.wire.chain_id))
	if !testing.expect_value(t, len(prs), 1) do return
	testing.expect_value(t, prs[0].state, "open")
	testing.expect_value(t, prs[0].source, "forge")
	testing.expect_value(t, prs[0].number, i64(7))
	testing.expect(t, len(prs[0].tasks) == 1 && prs[0].tasks[0].task_id == "task_fg", "linked by its branch")

	// The same delivery again is answered, not applied twice.
	again := fg_hook(f, "pull_request", "d1", fg_pr_body("opened", "open", false))
	testing.expect(t, strings.contains(again.body, "duplicate"), again.body)

	merged := fg_hook(f, "pull_request", "d2", fg_pr_body("closed", "closed", true))
	testing.expectf(t, merged.status == 200, "merged: %d %s", merged.status, merged.body)
	row := fg_row(f)
	testing.expect_value(t, row.state, "landed")
	testing.expect_value(t, row.landed_via, "pr")

	// A late "reopened" never takes a merged PR back.
	_ = fg_hook(f, "pull_request", "d3", fg_pr_body("reopened", "open", false))
	prs, _ = f.delivery.list_prs(f.delivery.ctx, string(f.wire.owner), string(f.wire.chain_id))
	testing.expect_value(t, prs[0].state, "merged")
	testing.expect_value(t, fg_row(f).state, "landed")
}

@(test)
test_forge_github_webhook_touches_only_linked_owners_and_their_repos :: proc(t: ^testing.T) {
	f := fg_setup(t)
	defer fg_close(f)
	_ = fg_seed(t, f)
	// Linked by someone else only: this owner's chain is untouched.
	fg_link(t, f, "someone_else", 42)
	resp := fg_hook(f, "pull_request", "e1", fg_pr_body("closed", "closed", true))
	testing.expect_value(t, resp.status, 200)
	prs, _ := f.delivery.list_prs(f.delivery.ctx, string(f.wire.owner), string(f.wire.chain_id))
	testing.expect_value(t, len(prs), 0)
	testing.expect_value(t, fg_row(f).state, "pushed")
	// A fork's same-named branch never links the task.
	fg_link(t, f, string(f.wire.owner), 42)
	_ = fg_hook(f, "pull_request", "e2", fg_pr_body("opened", "open", false, fork = true))
	prs, _ = f.delivery.list_prs(f.delivery.ctx, string(f.wire.owner), string(f.wire.chain_id))
	testing.expect_value(t, len(prs), 0)
	// A closed PR the chain never listed is not added.
	_ = fg_hook(f, "pull_request", "e3", fg_pr_body("closed", "closed", false))
	prs, _ = f.delivery.list_prs(f.delivery.ctx, string(f.wire.owner), string(f.wire.chain_id))
	testing.expect_value(t, len(prs), 0)
	// Uninstalling the app drops every link to it.
	gone := fg_hook(f, "installation", "e4", `{"action":"deleted","installation":{"id":42}}`)
	testing.expect_value(t, gone.status, 200)
	owners, _ := f.forge.github_owners(f.forge.ctx, 42)
	testing.expect_value(t, len(owners), 0)
}

@(test)
test_forge_github_connect_and_callback_link_installations :: proc(t: ^testing.T) {
	f := fg_setup(t)
	defer fg_close(f)
	info := []Forge_GitHub_Installation_Info{{id = 42, repository_selection = "selected"}}
	info[0].account.login, info[0].account.type = "acme", "Organization"
	fg_api_installs = info
	fg_api_token_ok = true

	if f.curl_ok {
		start := forge_github_connect_handler(&f.h, wire_cookie_request(f.wire, "POST", "/api/v1/forge/github/connect", `{"mode":"authorize"}`))
		testing.expectf(t, start.status == 200, "connect: %d %s", start.status, start.body)
		testing.expect(t, strings.contains(start.body, "https://github.com/login/oauth/authorize?client_id=Iv1.test"), start.body)
		install := forge_github_connect_handler(&f.h, wire_cookie_request(f.wire, "POST", "/api/v1/forge/github/connect", `{"mode":"install"}`))
		testing.expect(t, strings.contains(install.body, "https://github.com/apps/heimdall-test/installations/new?state="), install.body)
	} else {
		testing.expect(t, true, "no pinned libcurl here: the connect URL is not built")
	}
	state := "state-one"
	testing.expect(t, f.forge.put_state(f.forge.ctx, forge_state_hash(state), string(f.wire.owner), contracts.FORGE_GITHUB, delivery_now_ms() + 60_000).code == .None)
	callback := wire_cookie_request(f.wire, "GET", "/api/v1/forge/github/callback", "")
	// Another account's session can't use this state.
	other := callback
	other.headers = http_test_login(t, &f.wire.auth_svc, "other_owner")
	other.query = fmt.tprintf("code=good&state=%s", state)
	refused := forge_github_callback_handler(&f.h, other)
	testing.expect(t, refused.status == 302 && strings.contains(fg_location(refused), "github=failed"), fg_location(refused))
	// ...and the state is used up by that attempt.
	callback.query = fmt.tprintf("code=good&state=%s", state)
	used := forge_github_callback_handler(&f.h, callback)
	testing.expect(t, strings.contains(fg_location(used), "github=failed"), fg_location(used))

	// A fresh state links the installation.
	state = "state-two"
	testing.expect(t, f.forge.put_state(f.forge.ctx, forge_state_hash(state), string(f.wire.owner), contracts.FORGE_GITHUB, delivery_now_ms() + 60_000).code == .None)
	callback.query = fmt.tprintf("code=good&state=%s&installation_id=42&setup_action=install", state)
	done := forge_github_callback_handler(&f.h, callback)
	testing.expect_value(t, fg_location(done), "https://app.example/#/settings/integrations?github=connected")
	status := forge_github_status_handler(&f.h, wire_cookie_request(f.wire, "GET", "/api/v1/forge/github", ""))
	testing.expect(t, strings.contains(status.body, `"installation_id":42`) && strings.contains(status.body, `"configured":true`), status.body)
	if f.curl_ok do testing.expect(t, strings.contains(status.body, "https://github.com/organizations/acme/settings/installations/42"), status.body)
	// An expired state links nothing.
	testing.expect(t, f.forge.put_state(f.forge.ctx, forge_state_hash("old"), string(f.wire.owner), contracts.FORGE_GITHUB, 1).code == .None)
	callback.query = "code=good&state=old"
	testing.expect(t, strings.contains(fg_location(forge_github_callback_handler(&f.h, callback)), "github=failed"))

	unlink := forge_github_unlink_handler(&f.h, wire_cookie_request(f.wire, "DELETE", "/api/v1/forge/github/installations/42", ""))
	testing.expect_value(t, unlink.status, 200)
	rows, _ := f.forge.list_github(f.forge.ctx, string(f.wire.owner))
	testing.expect_value(t, len(rows), 0)
}

@(test)
test_forge_github_unconfigured_hub_refuses_connect_and_webhooks :: proc(t: ^testing.T) {
	f := fg_setup(t)
	defer fg_close(f)
	f.h.config = {}
	connect := forge_github_connect_handler(&f.h, wire_cookie_request(f.wire, "POST", "/api/v1/forge/github/connect", ""))
	testing.expect_value(t, connect.status, 409)
	status := forge_github_status_handler(&f.h, wire_cookie_request(f.wire, "GET", "/api/v1/forge/github", ""))
	testing.expect(t, strings.contains(status.body, `"configured":false`), status.body)
	hook := fg_hook(f, "pull_request", "u1", fg_pr_body("opened", "open", false))
	testing.expect_value(t, hook.status, 404)
}

fg_location :: proc(r: Response) -> string {
	for h in r.headers do if h.name == "Location" do return h.value
	return ""
}

FG_SHA_A :: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
FG_SHA_B :: "BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB"

@(test)
test_forge_github_webhook_follows_the_pr_head_on_synchronize :: proc(t: ^testing.T) {
	f := fg_setup(t)
	defer fg_close(f)
	_ = fg_seed(t, f)
	fg_link(t, f, string(f.wire.owner), 42)
	opened := fg_hook(f, "pull_request", "s1", fg_pr_body("opened", "open", false, head_sha = FG_SHA_A))
	testing.expectf(t, opened.status == 200, "opened: %d %s", opened.status, opened.body)
	prs, _ := f.delivery.list_prs(f.delivery.ctx, string(f.wire.owner), string(f.wire.chain_id))
	if !testing.expect_value(t, len(prs), 1) do return
	testing.expect_value(t, prs[0].head_sha, FG_SHA_A)
	testing.expect_value(t, fg_row(f).head_sha, FG_SHA_A)
	// New commits pushed to the open PR: both heads follow (GitHub's hex is
	// read case-insensitively).
	synced := fg_hook(f, "pull_request", "s2", fg_pr_body("synchronize", "open", false, head_sha = FG_SHA_B))
	testing.expectf(t, synced.status == 200, "synchronize: %d %s", synced.status, synced.body)
	lower := strings.to_lower(FG_SHA_B, context.temp_allocator)
	prs, _ = f.delivery.list_prs(f.delivery.ctx, string(f.wire.owner), string(f.wire.chain_id))
	testing.expect_value(t, prs[0].head_sha, lower)
	row := fg_row(f)
	testing.expect_value(t, row.head_sha, lower)
	testing.expect_value(t, row.shown_state, "in_pr")
	// An event without a usable head keeps the last one.
	_ = fg_hook(f, "pull_request", "s3", fg_pr_body("edited", "open", false, head_sha = "nothex"))
	testing.expect_value(t, fg_row(f).head_sha, lower)
	// Once merged, the landed row's head is not moved.
	_ = fg_hook(f, "pull_request", "s4", fg_pr_body("closed", "closed", true, head_sha = FG_SHA_A))
	row = fg_row(f)
	testing.expect_value(t, row.state, "landed")
	testing.expect_value(t, row.head_sha, lower)
}

@(test)
test_forge_github_webhook_links_a_pr_opened_during_the_lease :: proc(t: ^testing.T) {
	f := fg_setup(t)
	defer fg_close(f)
	owner := string(f.wire.owner)
	repo, err := f.delivery.create_repo(f.delivery.ctx, {owner_user_id = owner, name = "app", vcs = "git", remote_url_norm = "https://github.com/acme/app", default_branch = "main", created_at = 1}, "")
	testing.expectf(t, err.code == .None, "repo: %s", err.message)
	// In progress, with a repo, but no delivery row yet (no worktree report,
	// no submit): the worker pushed its branch and opened a PR.
	ok := sqlite.exec(&f.wire.conn, fmt.tprintf(`INSERT INTO tasks(task_id,chain_id,owner_user_id,title,publish_state,state,kind,repo_id,created_at,updated_at)
VALUES('task_fg','%s','%s','FG','published','in_progress','task','%s','','');`, f.wire.chain_id, owner, repo.repo_id))
	testing.expect(t, ok, "seed task")
	fg_link(t, f, owner, 42)
	opened := fg_hook(f, "pull_request", "l1", fg_pr_body("opened", "open", false, head_sha = FG_SHA_A))
	testing.expectf(t, opened.status == 200, "opened: %d %s", opened.status, opened.body)
	prs, _ := f.delivery.list_prs(f.delivery.ctx, owner, string(f.wire.chain_id))
	if !testing.expect_value(t, len(prs), 1) do return
	testing.expect(t, len(prs[0].tasks) == 1 && prs[0].tasks[0].task_id == "task_fg", "linked by its branch")
	row := fg_row(f)
	testing.expect_value(t, row.state, "working")
	testing.expect_value(t, row.shown_state, "in_pr")
	testing.expect_value(t, row.head_sha, FG_SHA_A)
	testing.expect_value(t, row.branch, "heimdall/task_fg")
	// A branch that is not a task branch of this repo starts no row.
	_ = fg_hook(f, "pull_request", "l2", fg_pr_body("opened", "open", false, head = "heimdall/task_other", head_sha = FG_SHA_A))
	_, found, _ := f.delivery.task_delivery(f.delivery.ctx, owner, "task_other")
	testing.expect(t, !found, "no row for an unknown task")
}

@(test)
test_project_repo_url_becomes_a_linked_repo :: proc(t: ^testing.T) {
	f := fg_setup(t)
	defer fg_close(f)
	owner := string(f.wire.owner)
	ok := sqlite.exec(&f.wire.conn, fmt.tprintf(`INSERT INTO projects(project_id,owner_user_id,name,slug,repo_url,vcs_kind,default_path,created_at,updated_at)
VALUES('proj_fg','%s','FG','fg','git@github.com:acme/app.git','git','','','');
INSERT INTO projects(project_id,owner_user_id,name,slug,repo_url,vcs_kind,default_path,created_at,updated_at)
VALUES('proj_none','%s','None','none','https://github.com/acme/other','none','','','');`, owner, owner))
	testing.expect(t, ok, "seed projects")
	ph := Project_Handlers{delivery = &f.dh}
	p := domain.Project{project_id = "proj_fg", owner_user_id = domain.User_ID(owner), repo_url = "git@github.com:acme/app.git", vcs_kind = "git"}
	project_track_repo(&ph, p)
	project_track_repo(&ph, p) // again: links the same repo, adds nothing
	repos, _ := f.delivery.list_repos(f.delivery.ctx, owner, "proj_fg")
	if !testing.expect_value(t, len(repos), 1) do return
	testing.expect_value(t, repos[0].name, "acme/app")
	// The webhook's repository now matches it without `repos add`.
	ev, _ := forge_github_pr_event(fg_pr_body("opened", "open", false))
	testing.expect_value(t, forge_github_repo_for(ev, repos), repos[0].repo_id)
	// A project without version control tracks no repo.
	project_track_repo(&ph, domain.Project{project_id = "proj_none", owner_user_id = domain.User_ID(owner), repo_url = "https://github.com/acme/other", vcs_kind = "none"})
	all, _ := f.delivery.list_repos(f.delivery.ctx, owner, "")
	testing.expect_value(t, len(all), 1)
}

fg_token_calls: int

@(test)
test_forge_github_repositories_list_linked_installations :: proc(t: ^testing.T) {
	f := fg_setup(t)
	defer fg_close(f)
	fg_token_calls = 0
	f.h.api.installation_token = proc(c: Forge_GitHub_Config, id: i64, now: i64) -> (string, i64, bool) {
		fg_token_calls += 1
		if id == 43 do return "", 0, false // uninstalled on GitHub
		return fmt.tprintf("ghs_%d", id), now + 3_600_000, true
	}
	f.h.api.list_repositories = proc(c: Forge_GitHub_Config, token: string) -> ([]Forge_GitHub_Repository_Info, bool) {
		if token != "ghs_42" do return nil, false
		out := make([]Forge_GitHub_Repository_Info, 3, context.temp_allocator)
		out[0] = {name = "app", full_name = "acme/app", default_branch = "main", clone_url = "https://github.com/acme/app.git", html_url = "https://github.com/acme/app", private = true}
		out[0].owner.login, out[0].owner.type = "acme", "Organization"
		out[1] = {name = "bad", full_name = "acme/bad", clone_url = "http://insecure", html_url = "https://github.com/acme/bad"}
		out[2] = out[0] // listed twice: shown once
		return out, true
	}
	list := forge_github_repositories_handler(&f.h, wire_cookie_request(f.wire, "GET", "/api/v1/forge/github/repositories", ""))
	testing.expect_value(t, list.status, 409) // no private key yet
	testing.expect(t, strings.contains(list.body, "forge_repositories_unavailable"), list.body)
	status := forge_github_status_handler(&f.h, wire_cookie_request(f.wire, "GET", "/api/v1/forge/github", ""))
	testing.expect(t, strings.contains(status.body, `"can_list_repositories":false`), status.body)

	f.h.config.private_key = "-----BEGIN PRIVATE KEY-----"
	fg_link(t, f, string(f.wire.owner), 42)
	fg_link(t, f, string(f.wire.owner), 43)
	fg_link(t, f, "someone_else", 44)
	list = forge_github_repositories_handler(&f.h, wire_cookie_request(f.wire, "GET", "/api/v1/forge/github/repositories", ""))
	testing.expectf(t, list.status == 200, "%d %s", list.status, list.body)
	testing.expect_value(t, strings.count(list.body, `"full_name":"acme/app"`), 1)
	testing.expect(t, !strings.contains(list.body, "acme/bad"), "non-https clone URLs are dropped")
	testing.expect(t, strings.contains(list.body, `"private":true`) && strings.contains(list.body, `"owner_type":"Organization"`) && strings.contains(list.body, `"default_branch":"main"`), list.body)
	testing.expect(t, strings.contains(list.body, `"partial":true`), "installation 43 failed")
	testing.expect_value(t, fg_token_calls, 2) // 44 belongs to someone else
	// The token is reused within its hour.
	_ = forge_github_repositories_handler(&f.h, wire_cookie_request(f.wire, "GET", "/api/v1/forge/github/repositories", ""))
	testing.expect_value(t, fg_token_calls, 3) // only the failed one is asked again
}
