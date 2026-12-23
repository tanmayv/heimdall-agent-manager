#+build !windows
// The GitHub credential for a remote bridge's network git (C12.3, plan
// docs/plans/c12-git-app-increments.md §3.4; the hub side is C12.2's
// POST /api/v1/bridge/git-token, docs/remote-bridge-git.md).
//
// Only wd_git_remote adds the credential, and only for a repo the bridge has work for:
//
//   work      delivery records each repo it is told about by the hub (a lease's repo
//             placement, a merge command): repo_id -> the hub's clone URL, rewritten
//             to https://github.com/<owner>/<name>.git. That map is the ONLY source of
//             the repo id and the URL a token is used with; nothing box (or an agent)
//             can write picks either. A UI probe for a repo with no recorded work fails
//             with REMOTE_GIT_NO_WORK and never asks the hub.
//   token     asked from the hub per repo, held in this process's memory until 5 min
//             before expires_at (REMOTE_GIT_TOKEN_MARGIN), never written anywhere.
//   git       the token reaches git only as HEIMDALL_GIT_TOKEN in the environment of
//             that one git process (whose environment is the fixed list wd_git_remote
//             builds, never bridge_app_env's inherited one); argv carries only the
//             helper's text, `$HEIMDALL_GIT_TOKEN` unexpanded. `credential.helper=`
//             first drops every inherited helper (generic and URL-keyed), then one
//             inline helper keyed to the repo's exact URL answers `get`.
//
// Where git runs: in uid-separated remote mode (C3.4) in the bridge's own bare mirrors
// (remote_git.odin). In remote mode WITHOUT uid separation (remote-entry not root: the
// agents share the bridge's uid, plan §1.1) the network subcommands of the runners are
// translated here (remote_git_shared_run) and run through wd_git_remote in the managed
// clone, with the explicit URL and the same overrides. Local bridges never reach any of
// this: their git argv and environment are unchanged.
package main

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:time"
import httpc "odin_test:lib/httpc"

REMOTE_GIT_TOKEN_MARGIN :: 5 * time.Minute

REMOTE_GIT_NOT_GITHUB :: "remote bridges support GitHub repositories only"
REMOTE_GIT_NO_WORK :: "a cloud bridge can reach this repo only while it has work for it"
// GitHub refuses a workflow-file change when the token lacks the Workflows permission:
// the App permission is not accepted (yet) for this repository. True before and after
// C12.5, which asks for workflows: write.
REMOTE_GIT_WORKFLOW :: "GitHub refused the workflow-file change: the Heimdall GitHub App's Workflows permission is not accepted for this repository; accept it in GitHub, then retry"
// A fetch or push from a task worktree on a cloud bridge without uid separation: only
// task delivery (the managed clone) reaches the remote.
REMOTE_GIT_DELIVERY_ONLY :: "a cloud bridge reaches the remote only through task delivery"

// The GitHub web origin every repo URL is rewritten to. Tests point it at a local
// smart-HTTP server.
remote_git_github_base := "https://github.com"

// Tests only: a local repository (an absolute path or a file:// URL) is reached without
// a token, as before C12.3 (the C3.4 tests' origins). Never set in production, where a
// remote bridge refuses anything but GitHub. Only test binaries set it (no build define
// or setting turns it on).
remote_git_local_urls_ok: bool

Remote_Git_Work :: struct {
	url:    string,
	github: bool,
}

Remote_Git_Token :: struct {
	token:   string,
	expires: time.Time,
}

// The hub's answer to one token request (status 0: the hub was not reached).
Remote_Git_Token_Answer :: struct {
	status:                           int,
	token, expires_at, code, message: string,
	github_login:                     string, // the owner's GitHub account (E8-F2)
	github_user_id:                   i64,
}

@(private = "file")
remote_git_mu: sync.Mutex // guards remote_git_work and remote_git_tokens
@(private = "file")
remote_git_work: map[string]Remote_Git_Work
@(private = "file")
remote_git_tokens: map[string]Remote_Git_Token
@(private = "file")
remote_git_mint_mu: sync.Mutex // one hub request at a time
// The commit identity from the hub's last token answer (E8-F2), heap-owned, guarded by
// remote_git_mu: "<login>" and "<id>+<login>@users.noreply.github.com".
@(private = "file")
remote_git_identity_name, remote_git_identity_email: string

// Seams (tests replace them under bridge_test_config_mutex).
remote_git_token_request: proc(repo_id: string) -> Remote_Git_Token_Answer = remote_git_token_from_hub
remote_git_now: proc "contextless" () -> time.Time = time.now

// ---- URLs ----------------------------------------------------------------------------

@(private = "file")
segment_ok :: proc(s: string) -> bool {
	if s == "" || s == "." || s == ".." do return false
	for c in transmute([]u8)s {
		switch c {
		case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9', '.', '_', '-':
		case: return false
		}
	}
	return true
}

@(private = "file")
has_prefix_fold :: proc(s, prefix: string) -> bool {
	return len(s) >= len(prefix) && strings.equal_fold(s[:len(prefix)], prefix)
}

// remote_git_https_url: a GitHub repo URL (https, or ssh as git@github.com:o/r.git or
// ssh://git@github.com/o/r) as <base>/<owner>/<name>.git; ok=false for anything else.
remote_git_https_url :: proc(raw: string) -> (string, bool) {
	u := strings.trim_space(raw)
	base := strings.trim_right(remote_git_github_base, "/")
	rest: string
	switch {
	case has_prefix_fold(u, "git@github.com:"):       rest = u[len("git@github.com:"):]
	case has_prefix_fold(u, "ssh://git@github.com/"): rest = u[len("ssh://git@github.com/"):]
	case has_prefix_fold(u, "ssh://github.com/"):     rest = u[len("ssh://github.com/"):]
	case has_prefix_fold(u, strings.concatenate({base, "/"}, context.temp_allocator)): rest = u[len(base) + 1:]
	case: return "", false
	}
	rest = strings.trim_right(rest, "/")
	if strings.has_suffix(rest, ".git") do rest = rest[:len(rest) - 4]
	slash := strings.index_byte(rest, '/')
	if slash < 0 do return "", false
	owner, name := rest[:slash], rest[slash + 1:]
	if !segment_ok(owner) || !segment_ok(name) do return "", false
	return strings.concatenate({base, "/", owner, "/", name, ".git"}, context.temp_allocator), true
}

remote_git_is_local_url :: proc(u: string) -> bool {
	s := strings.trim_space(u)
	return strings.has_prefix(s, "/") || has_prefix_fold(s, "file://")
}

// ---- Work: the repos the hub told this bridge about -------------------------------------

// remote_git_note_work records a repo the hub gave this bridge work for (a lease's
// placement, a merge). Remote mode only; the clone URL is the hub's.
remote_git_note_work :: proc(repo_id, clone_url: string) {
	if !bridge_remote_mode_active() || !delivery_id_ok(repo_id) do return
	url, github := remote_git_https_url(clone_url)
	if !github do url = strings.trim_space(clone_url)
	sync.mutex_lock(&remote_git_mu)
	defer sync.mutex_unlock(&remote_git_mu)
	if remote_git_work == nil do remote_git_work = make(map[string]Remote_Git_Work, 8, runtime.heap_allocator())
	if old, ok := remote_git_work[repo_id]; ok {
		if old.url == url && old.github == github do return
		delete(old.url, runtime.heap_allocator())
		remote_git_work[repo_id] = {strings.clone(url, runtime.heap_allocator()), github}
		return
	}
	remote_git_work[strings.clone(repo_id, runtime.heap_allocator())] = {strings.clone(url, runtime.heap_allocator()), github}
}

// remote_git_repo_for_url: the repo with recorded work whose URL is url ("" if none).
remote_git_repo_for_url :: proc(url: string) -> string {
	want, github := remote_git_https_url(url)
	if !github do want = strings.trim_space(url)
	sync.mutex_lock(&remote_git_mu)
	defer sync.mutex_unlock(&remote_git_mu)
	for id, w in remote_git_work do if w.url == want do return strings.clone(id, context.temp_allocator)
	return ""
}

// remote_git_resolve: the URL a network git call for repo_id uses and whether it
// carries the token, or why it must not run (before any process starts). fallback is
// the URL the caller would have used (a mirror's or clone's origin, or a probe's URL):
// it never picks the URL a token goes to, it only words the refusal (or, in tests, is
// a local origin reached without a token).
remote_git_resolve :: proc(repo_id, fallback: string) -> (url: string, auth: bool, why: string) {
	if repo_id != "" {
		sync.mutex_lock(&remote_git_mu)
		w, ok := remote_git_work[repo_id]
		if ok do w.url = strings.clone(w.url, context.temp_allocator)
		sync.mutex_unlock(&remote_git_mu)
		if ok {
			if w.github do return w.url, true, ""
			if remote_git_local_urls_ok && remote_git_is_local_url(w.url) do return w.url, false, ""
			return "", false, REMOTE_GIT_NOT_GITHUB
		}
	}
	if remote_git_local_urls_ok && remote_git_is_local_url(fallback) do return strings.trim_space(fallback), false, ""
	if fallback == "" do return "", false, REMOTE_GIT_NO_WORK
	if _, github := remote_git_https_url(fallback); github do return "", false, REMOTE_GIT_NO_WORK
	return "", false, REMOTE_GIT_NOT_GITHUB
}

// ---- The token ---------------------------------------------------------------------------

@(private = "file")
wipe :: proc(s: string) {
	if len(s) > 0 do runtime.mem_zero(raw_data(s), len(s))
}

// remote_git_token: the repo's token, from memory while more than 5 min of it is left,
// else from the hub. The returned string is a temp copy; why is a clear error.
remote_git_token :: proc(repo_id: string) -> (token: string, why: string) {
	if t, ok := cached_token(repo_id); ok do return t, ""
	sync.mutex_lock(&remote_git_mint_mu)
	defer sync.mutex_unlock(&remote_git_mint_mu)
	if t, ok := cached_token(repo_id); ok do return t, "" // another call just minted it
	a := remote_git_token_request(repo_id)
	if a.status != 200 || a.token == "" do return "", remote_git_token_error(a)
	remote_git_note_identity(a.github_login, a.github_user_id)
	token = strings.clone(a.token, context.temp_allocator)
	expires, consumed := time.rfc3339_to_time_utc(a.expires_at)
	if consumed == 0 || consumed != len(a.expires_at) do return token, "" // used once, not kept
	sync.mutex_lock(&remote_git_mu)
	defer sync.mutex_unlock(&remote_git_mu)
	if remote_git_tokens == nil do remote_git_tokens = make(map[string]Remote_Git_Token, 8, runtime.heap_allocator())
	held := Remote_Git_Token{token = strings.clone(a.token, runtime.heap_allocator()), expires = expires}
	if old, ok := remote_git_tokens[repo_id]; ok {
		wipe(old.token)
		delete(old.token, runtime.heap_allocator())
		remote_git_tokens[repo_id] = held
	} else {
		remote_git_tokens[strings.clone(repo_id, runtime.heap_allocator())] = held
	}
	return token, ""
}

// remote_git_note_identity keeps the owner's GitHub account from a token answer as the
// commit identity. A login outside GitHub's alphabet, or no account id, is ignored.
@(private = "file")
remote_git_note_identity :: proc(login: string, user_id: i64) {
	if user_id <= 0 || len(login) == 0 || len(login) > 39 do return
	for c in transmute([]u8)login {
		switch c {
		case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9', '-', '_': // '_': Enterprise Managed Users (<handle>_<shortcode>)
		case: return
		}
	}
	email := fmt.tprintf("%d+%s@users.noreply.github.com", user_id, login)
	sync.mutex_lock(&remote_git_mu)
	defer sync.mutex_unlock(&remote_git_mu)
	if remote_git_identity_email == email do return
	delete(remote_git_identity_name, runtime.heap_allocator())
	delete(remote_git_identity_email, runtime.heap_allocator())
	remote_git_identity_name = strings.clone(login, runtime.heap_allocator())
	remote_git_identity_email = strings.clone(email, runtime.heap_allocator())
}

// remote_git_identity: the commit identity a cloud bridge sets where none is configured
// (temp-allocated); ok=false before the hub has answered a token request.
remote_git_identity :: proc() -> (name, email: string, ok: bool) {
	sync.mutex_lock(&remote_git_mu)
	defer sync.mutex_unlock(&remote_git_mu)
	if remote_git_identity_email == "" do return "", "", false
	return strings.clone(remote_git_identity_name, context.temp_allocator), strings.clone(remote_git_identity_email, context.temp_allocator), true
}

// remote_git_identity_reset clears the identity (tests).
remote_git_identity_reset :: proc() {
	sync.mutex_lock(&remote_git_mu)
	defer sync.mutex_unlock(&remote_git_mu)
	delete(remote_git_identity_name, runtime.heap_allocator())
	delete(remote_git_identity_email, runtime.heap_allocator())
	remote_git_identity_name, remote_git_identity_email = "", ""
}

@(private = "file")
cached_token :: proc(repo_id: string) -> (string, bool) {
	now := remote_git_now()
	sync.mutex_lock(&remote_git_mu)
	defer sync.mutex_unlock(&remote_git_mu)
	c, ok := remote_git_tokens[repo_id]
	if !ok || time.diff(now, c.expires) <= REMOTE_GIT_TOKEN_MARGIN do return "", false
	return strings.clone(c.token, context.temp_allocator), true
}

// remote_git_token_forget drops one repo's cached token (wiped), so the next call mints
// a fresh one: after GitHub rejected it (revoked, or a permission accepted after it was
// minted, the C12.5 case).
remote_git_token_forget :: proc(repo_id: string) {
	sync.mutex_lock(&remote_git_mu)
	defer sync.mutex_unlock(&remote_git_mu)
	if _, ok := remote_git_tokens[repo_id]; !ok do return
	key, old := delete_key(&remote_git_tokens, repo_id)
	wipe(old.token)
	delete(old.token, runtime.heap_allocator())
	delete(key, runtime.heap_allocator())
}

// remote_git_rejected_token: git's output says GitHub refused the token (authentication)
// or the change needs a permission the token lacks (workflow files).
remote_git_rejected_token :: proc(out: string) -> bool {
	low := strings.to_lower(out, context.temp_allocator)
	for m in ([]string{"authentication failed", "invalid username or password", "could not read username", "the requested url returned error: 401", "the requested url returned error: 403", "to create or update workflow", "without `workflows` permission"}) {
		if strings.contains(low, m) do return true
	}
	return false
}

// remote_git_forget drops every recorded repo and token (tests; a bridge restart does
// the same by losing its memory).
remote_git_forget :: proc() {
	sync.mutex_lock(&remote_git_mu)
	defer sync.mutex_unlock(&remote_git_mu)
	for id, t in remote_git_tokens {
		wipe(t.token)
		delete(t.token, runtime.heap_allocator())
		delete(id, runtime.heap_allocator())
	}
	clear(&remote_git_tokens)
	for id, w in remote_git_work {
		delete(w.url, runtime.heap_allocator())
		delete(id, runtime.heap_allocator())
	}
	clear(&remote_git_work)
}

// remote_git_token_error words a refused or failed token request for a delivery error.
remote_git_token_error :: proc(a: Remote_Git_Token_Answer) -> string {
	switch a.code {
	case "not_github":
		return REMOTE_GIT_NOT_GITHUB
	case "no_active_work":
		return REMOTE_GIT_NO_WORK
	case "app_permission_missing":
		return "the Heimdall GitHub App cannot write to this repository yet (app_permission_missing): accept the App's new permission (Contents: Read and write) in GitHub, then retry"
	case "reconnect_github":
		return "the hub does not know your GitHub login (reconnect_github): connect GitHub again in Settings > Integrations, then retry"
	}
	if a.status == 0 do return "could not get a git token from the hub; retry"
	if a.status == 429 do return "too many git token requests from this bridge; retry later"
	if a.status == 200 do return "the hub answered without a git token; retry"
	parts := make([dynamic]string, context.temp_allocator)
	append(&parts, "the hub refused a git token")
	if a.code != "" do append(&parts, " (", a.code, ")")
	if a.message != "" do append(&parts, ": ", a.message)
	return strings.concatenate(parts[:], context.temp_allocator)
}

// remote_git_token_from_hub: POST /api/v1/bridge/git-token {repo_id} with the bridge's
// bearer. Nothing here logs the request or the answer.
remote_git_token_from_hub :: proc(repo_id: string) -> Remote_Git_Token_Answer {
	credential := bridge_credential_snapshot()
	defer delete(credential)
	if strings.trim_space(bridge_config.daemon_url) == "" || strings.trim_space(credential) == "" do return {}
	body, merr := json.marshal(struct {repo_id: string}{repo_id}, allocator = context.temp_allocator)
	if merr != nil do return {}
	headers := [?]httpc.Header{httpc.bearer(credential)}
	r, err := bridge_http_request_retry(httpc.Request{
		method = .POST, url = bridge_hub_url(), path = {"api", "v1", "bridge", "git-token"},
		headers = headers[:], body = httpc.raw_body(httpc.CONTENT_TYPE_JSON, body), timeout_ms = 15_000,
	})
	defer {
		if len(r.body) > 0 do runtime.mem_zero(raw_data(r.body), len(r.body))
		httpc.response_destroy(&r)
	}
	if err != .None && r.status == 0 do return {}
	return remote_git_token_parse(r.status, r.body)
}

// remote_git_token_parse reads the hub's envelope: {data:{token,expires_at}} on 200,
// else {error:{code,message,details:{code}}} (details.code is the refusal reason).
remote_git_token_parse :: proc(status: int, body: []byte) -> Remote_Git_Token_Answer {
	a := Remote_Git_Token_Answer{status = status}
	if status == 200 {
		Reply :: struct {data: struct {token, expires_at, github_login: string, github_user_id: i64}}
		reply: Reply
		if json.unmarshal(body, &reply, allocator = context.temp_allocator) == nil {
			a.token, a.expires_at = reply.data.token, reply.data.expires_at
			a.github_login, a.github_user_id = reply.data.github_login, reply.data.github_user_id
		}
		return a
	}
	Failure :: struct {error: struct {code, message: string, details: struct {code: string}}}
	f: Failure
	if json.unmarshal(body, &f, allocator = context.temp_allocator) == nil {
		a.code = f.error.details.code if f.error.details.code != "" else f.error.code
		a.message = f.error.message
	}
	return a
}

// ---- The git flags ---------------------------------------------------------------------

REMOTE_GIT_HELPER :: `!f() { test "$1" = get || exit 0; echo username=x-access-token; echo "password=$HEIMDALL_GIT_TOKEN"; }; f`

// remote_git_credential_args: the -c settings (after REMOTE_GIT_BRIDGE_HARDENING) for a
// call that carries the token to url. Each overrides whatever the repository's own
// config says: helpers (an empty credential.helper resets the list, URL-keyed entries
// included), proxies (remote.<url>.proxy beats every http.*proxy), TLS checks and the
// transports; an insteadOf to another host leaves the URL without a helper that matches.
remote_git_credential_args :: proc(url: string) -> []string {
	base := strings.trim_right(remote_git_github_base, "/")
	scheme := base[:max(0, strings.index(base, "://"))]
	out := make([dynamic]string, context.temp_allocator)
	add :: proc(out: ^[dynamic]string, parts: ..string) {
		append(out, "-c", strings.concatenate(parts, context.temp_allocator))
	}
	add(&out, "credential.helper=")
	add(&out, "credential.useHttpPath=true")
	add(&out, "credential.", url, ".helper=", REMOTE_GIT_HELPER)
	add(&out, "http.proxy=")
	add(&out, "http.", url, ".proxy=")
	add(&out, "remote.", url, ".proxy=")
	add(&out, "http.sslVerify=true")
	add(&out, "http.", url, ".sslVerify=true")
	add(&out, "protocol.allow=never")
	for p in ([]string{"file", "git", "ssh", "ext", "http", "https"}) {
		add(&out, "protocol.", p, ".allow=", "always" if p == scheme else "never")
	}
	add(&out, "url.", base, "/.insteadOf=git@github.com:")
	add(&out, "url.", base, "/.insteadOf=ssh://git@github.com/")
	add(&out, "core.sshCommand=")
	return out[:]
}

// remote_git_explain: GitHub's refusal of a workflow-file change, in words.
remote_git_explain :: proc(out: string) -> string {
	low := strings.to_lower(out, context.temp_allocator)
	if strings.contains(low, "to create or update workflow") || strings.contains(low, "without `workflows` permission") {
		return strings.concatenate({"fatal: ", REMOTE_GIT_WORKFLOW, "\n", out}, context.temp_allocator)
	}
	return out
}

// ---- Remote mode without uid separation ------------------------------------------------

@(private = "file")
refuse :: proc(why: string) -> (string, int, bool) {
	return strings.concatenate({"fatal: ", why}, context.temp_allocator), 128, true
}

@(private = "file")
REMOTE_GIT_NETWORK := [?]string{"clone", "fetch", "push", "ls-remote", "pull"}

@(private = "file")
is_network :: proc(sub: string) -> bool {
	for s in REMOTE_GIT_NETWORK do if s == sub do return true
	return false
}

@(private = "file")
split_opts :: proc(args: []string) -> (opts: []string, positional: []string) {
	o := make([dynamic]string, context.temp_allocator)
	p := make([dynamic]string, context.temp_allocator)
	dashdash := false
	for a in args {
		if !dashdash && a == "--" {dashdash = true; continue}
		if !dashdash && strings.has_prefix(a, "-") && len(p) == 0 {append(&o, a); continue}
		append(&p, a)
	}
	return o[:], p[:]
}

remote_git_shared_repos_dir :: proc() -> string {
	return strings.concatenate({delivery_home(), "/repos"}, context.temp_allocator)
}

// remote_git_managed_repo: the repo id of a managed clone (<delivery home>/repos/<id>.git).
remote_git_managed_repo :: proc(path, repos: string) -> (string, bool) {
	prefix := strings.concatenate({strings.trim_right(repos, "/"), "/"}, context.temp_allocator)
	p := strings.trim_right(path, "/")
	if !strings.has_prefix(p, prefix) do return "", false
	name := p[len(prefix):]
	if !strings.has_suffix(name, ".git") || !delivery_id_ok(name[:len(name) - 4]) do return "", false
	return name[:len(name) - 4], true
}

// remote_git_shared_run: the network subcommands of wd_git_process_run and vcs_run in
// remote mode without uid separation, through wd_git_remote in the managed clone with
// the repo's URL named explicitly. handled=false: not a network command (run as usual).
remote_git_shared_run :: proc(argv: []string, timeout: time.Duration) -> (out: string, code: int, handled: bool) {
	if bridge_remote_uid_active() || !bridge_remote_mode_active() do return "", 0, false
	path, _, sub, rest, ok := remote_git_split(argv)
	if !ok {
		if len(argv) > 1 && is_network(argv[1]) do return refuse("the bridge runs network git only with -C in a managed clone")
		return "", 0, false
	}
	if !is_network(sub) do return "", 0, false
	repos := remote_git_shared_repos_dir()
	opts, pos := split_opts(rest)
	switch sub {
	case "pull":
		return refuse("a cloud bridge does not pull in a worktree; delivery updates the clone")
	case "clone":
		if len(pos) != 2 || strings.trim_right(path, "/") != repos do return refuse("unsupported clone")
		repo, managed := remote_git_managed_repo(strings.concatenate({repos, "/", pos[1]}, context.temp_allocator), repos)
		if !managed do return refuse("not a managed clone")
		url, auth, why := remote_git_resolve(repo, pos[0])
		if why != "" do return refuse(why)
		o, c := wd_git_remote(repos, {"clone", "--bare", "--quiet", "--", url, pos[1]}, timeout, repo = repo if auth else "")
		return o, c, true
	case "ls-remote":
		for o in opts do if o != "--heads" && o != "--symref" && o != "--quiet" && o != "-q" do return refuse("unsupported ls-remote option")
		if len(pos) < 1 do return refuse("unsupported ls-remote")
		dir, repo, fallback := repos, "", pos[0]
		if pos[0] == "origin" {
			r, managed := remote_git_managed_repo(path, repos)
			if !managed do return refuse(REMOTE_GIT_NO_WORK)
			dir, repo, fallback = path, r, shared_origin(path)
		} else {
			repo = remote_git_repo_for_url(pos[0])
			if !delivery_make_dirs(repos) do return refuse("cannot create the clones directory")
		}
		url, auth, why := remote_git_resolve(repo, fallback)
		if why != "" do return refuse(why)
		ls := make([dynamic]string, context.temp_allocator)
		append(&ls, "ls-remote")
		append(&ls, ..opts)
		append(&ls, "--", url)
		append(&ls, ..pos[1:])
		o, c := wd_git_remote(dir, ls[:], timeout, repo = repo if auth else "")
		return o, c, true
	}
	// fetch, push: from a managed clone, to origin only.
	repo, managed := remote_git_managed_repo(path, repos)
	if !managed || len(pos) < 1 || pos[0] != "origin" do return refuse(REMOTE_GIT_DELIVERY_ONLY)
	url, auth, why := remote_git_resolve(repo, shared_origin(path))
	if why != "" do return refuse(why)
	net_repo := repo if auth else ""
	if sub == "fetch" {
		f := make([dynamic]string, context.temp_allocator)
		append(&f, "fetch")
		for o in opts do if in_list(UID_HELPER_FETCH_OPTIONS[:], o) do append(&f, o)
		append(&f, url)
		if len(pos) > 1 {
			append(&f, ..pos[1:])
		} else {
			append(&f, "+refs/heads/*:refs/remotes/origin/*")
		}
		o, c := wd_git_remote(path, f[:], timeout, repo = net_repo)
		return o, c, true
	}
	if len(pos) != 2 do return refuse("a cloud bridge pushes one commit to origin")
	colon := strings.index_byte(pos[1], ':')
	if colon <= 0 do return refuse("unsupported refspec")
	src, dst := pos[1][:colon], pos[1][colon + 1:]
	if !strings.has_prefix(dst, "refs/heads/") || !wd_fetch_branch(dst[len("refs/heads/"):]) do return refuse("unsupported destination")
	dry := false
	for o in opts {
		if o != "--quiet" && o != "--dry-run" && o != "--porcelain" do return refuse("unsupported push option")
		if o == "--dry-run" do dry = true
	}
	rev, rc := wd_git_remote(path, {"rev-parse", "--verify", "--quiet", "--end-of-options", strings.concatenate({src, "^{commit}"}, context.temp_allocator)}, 10 * time.Second)
	sha := strings.trim_space(rev)
	if rc != 0 || !wd_sha(sha) do return refuse("the commit to push is not in the clone")
	push := make([dynamic]string, context.temp_allocator)
	append(&push, "push")
	append(&push, ..opts)
	append(&push, url, strings.concatenate({sha, ":", dst}, context.temp_allocator))
	o, c := wd_git_remote(path, push[:], timeout, repo = net_repo)
	if c == 0 && !dry {
		_, _ = wd_git_remote(path, {"update-ref", strings.concatenate({"refs/remotes/origin/", dst[len("refs/heads/"):]}, context.temp_allocator), sha}, 10 * time.Second)
	}
	return o, c, true
}

@(private = "file")
in_list :: proc(list: []string, s: string) -> bool {
	for x in list do if x == s do return true
	return false
}

// shared_origin: the clone's configured origin. Only words a refusal (or, in tests, a
// local origin); the URL a token goes to is always the recorded one.
@(private = "file")
shared_origin :: proc(clone: string) -> string {
	out, code := wd_git_remote(clone, {"config", "--get", "remote.origin.url"}, 10 * time.Second)
	return strings.clone(strings.trim_space(out), context.temp_allocator) if code == 0 else ""
}

// remote_git_dir_ok: where wd_git_remote may run git as the bridge uid.
remote_git_dir_ok :: proc(dir: string) -> bool {
	if bridge_remote_uid_active() do return !bridge_remote_box_path(dir) && remote_uid_path_under(dir, remote_uid_mirrors_dir())
	if bridge_remote_mode_active() do return remote_uid_path_under(dir, remote_git_shared_repos_dir())
	return false
}

remote_git_home :: proc() -> string {
	if bridge_remote_uid_active() do return bridge_remote_uid_layout.bridge_home
	return os.get_env("HOME", context.temp_allocator)
}
