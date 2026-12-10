package main

import "core:crypto/hash"
import "core:encoding/hex"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:time"
import jsonx "odin_test:lib/jsonx"
import ws "odin_test:lib/ws"

// Delivery details for repo tasks (delivery records, checkpoint 5). The hub
// keeps one summary row per task; everything bigger comes from the machine
// that holds the repo, on demand:
//
//   delivery_query  reads by SHA: commits, files, diff. Immutable, so cached
//                   on disk under ~/.heimdall/cache (512 MB, oldest first out).
//   delivery_probe  talks to the remote: branches, refresh, doctor. Keyed per
//                   repo so two probes never fetch the same clone at once.
//
// Both run against the repo's clone (your linked clone or Heimdall's bare
// clone), so they work after the task's worktree is gone: submitted heads are
// pinned under refs/heimdall/tasks.

Delivery_Query :: struct {
	command_id, op, repo_id, name, remote_url, clone_url, dest, branch, task_id, head, base, path: string,
	// The folder the hub last saw this repo in on this machine (a chain
	// folder or your clone): used when no link names the repo.
	clone_hint: string,
	limit: int,
}

DELIVERY_CACHE_LIMIT :: 512 * 1024 * 1024
DELIVERY_CACHE_TRIM :: 400 * 1024 * 1024
DELIVERY_COMMITS_MAX :: 200
DELIVERY_PATCH_MAX :: 512 * 1024
DELIVERY_PROBE_TIMEOUT :: 30 * time.Second

delivery_query_spec :: proc(q: Delivery_Query) -> Delivery_Repo_Spec {
	return {repo_id = q.repo_id, name = q.name, vcs = "git", remote_url = q.remote_url, clone_url = q.clone_url, dest = q.dest, branch = q.branch}
}

// ---- output ------------------------------------------------------------------

delivery_query_reply :: proc(command_id, type, data, err: string) -> string {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, `{"type":`)
	json.marshal_to_builder(&b, type, {})
	strings.write_string(&b, `,"command_id":`)
	json.marshal_to_builder(&b, command_id, {})
	if err != "" {
		strings.write_string(&b, `,"ok":false,"error":`)
		json.marshal_to_builder(&b, err, {})
	} else {
		strings.write_string(&b, `,"ok":true,"data":`)
		strings.write_string(&b, data if data != "" else "null")
	}
	strings.write_byte(&b, '}')
	return strings.to_string(b)
}

delivery_json :: proc(v: any) -> string {
	b := strings.builder_make(context.temp_allocator)
	opt: json.Marshal_Options
	_ = json.marshal_to_builder(&b, v, &opt)
	return strings.to_string(b)
}

// ---- cache -------------------------------------------------------------------

delivery_cache_dir :: proc(home: string) -> string {
	return strings.concatenate({home, "/cache"}, context.temp_allocator)
}

delivery_cache_key :: proc(parts: ..string) -> string {
	joined := strings.join(parts, "\x1f", context.temp_allocator)
	sum := hash.hash_string(.SHA256, joined, context.temp_allocator)
	return string(hex.encode(sum, context.temp_allocator))
}

delivery_cache_get :: proc(home, key: string) -> (string, bool) {
	path := strings.concatenate({delivery_cache_dir(home), "/", key, ".json"}, context.temp_allocator)
	data, err := os.read_entire_file(path, context.temp_allocator)
	if err != nil do return "", false
	now := time.now()
	_ = os.change_times(path, now, now) // recently used stays longest
	return string(data), true
}

delivery_cache_put :: proc(home, key, value: string, limit := DELIVERY_CACHE_LIMIT, trim := DELIVERY_CACHE_TRIM) {
	dir := delivery_cache_dir(home)
	_ = bridge_make_directory_all(dir)
	path := strings.concatenate({dir, "/", key, ".json"}, context.temp_allocator)
	if os.write_entire_file(path, transmute([]byte)value) != nil do return
	delivery_cache_trim(dir, limit, trim)
}

// delivery_cache_trim removes the least recently used entries once the cache
// is over limit, until it is under trim.
delivery_cache_trim :: proc(dir: string, limit, trim: int) {
	Entry :: struct { path: string, size: int, at: i64 }
	f, err := os.open(dir)
	if err != nil do return
	infos, read_err := os.read_dir(f, -1, context.temp_allocator)
	os.close(f)
	if read_err != nil do return
	entries := make([dynamic]Entry, context.temp_allocator)
	total := 0
	for info in infos {
		if info.type != .Regular || !strings.has_suffix(info.name, ".json") do continue
		append(&entries, Entry{path = info.fullpath, size = int(info.size), at = time.to_unix_nanoseconds(info.modification_time)})
		total += int(info.size)
	}
	if total <= limit do return
	slice.sort_by(entries[:], proc(a, b: Entry) -> bool { return a.at < b.at })
	for e in entries {
		if total <= trim do break
		if os.remove(e.path) == nil do total -= e.size
	}
}

// ---- resolving ---------------------------------------------------------------

delivery_query_clone :: proc(g: WD_Git, home: string, q: Delivery_Query) -> (string, string) {
	if !delivery_id_ok(q.repo_id) do return "", "invalid repo id"
	clone, exists := delivery_resolve_clone(g, home, delivery_query_spec(q), q.clone_hint)
	if !exists do return "", "the repo is not cloned on this machine yet"
	return clone, ""
}

// delivery_query_dest is the destination a query measures against: the
// task's, else the clone's default branch (what the merge would use).
delivery_query_dest :: proc(g: WD_Git, clone: string, q: Delivery_Query) -> string {
	return q.dest if q.dest != "" else delivery_default_dest(g, clone)
}

delivery_dest_tip :: proc(g: WD_Git, clone, dest: string) -> string {
	if dest == "" do return ""
	if tip := delivery_rev(g, clone, strings.concatenate({"refs/remotes/origin/", dest}, context.temp_allocator)); tip != "" do return tip
	return delivery_rev(g, clone, strings.concatenate({"refs/heads/", dest}, context.temp_allocator))
}

// delivery_range picks base..head for a task: the recorded base when it is an
// ancestor of head, else where head left the destination.
delivery_range :: proc(g: WD_Git, clone: string, q: Delivery_Query) -> (base, head: string, err: string) {
	if !wd_sha(q.head) do return "", "", "the task has no submitted commit yet"
	head = delivery_rev(g, clone, q.head)
	if head == "" do return "", "", "the task's commit is not on this machine"
	if wd_sha(q.base) && delivery_rev(g, clone, q.base) != "" {
		if _, code := wd_git_call(g, clone, {"merge-base", "--is-ancestor", q.base, head}); code == 0 do return q.base, head, ""
	}
	if tip := delivery_dest_tip(g, clone, delivery_query_dest(g, clone, q)); tip != "" {
		out, code := wd_git_call(g, clone, {"merge-base", tip, head})
		if code == 0 && wd_sha(strings.trim_space(out)) do return strings.clone(strings.trim_space(out), context.temp_allocator), head, ""
	}
	return "", head, "" // no common base: every commit of head counts
}

delivery_range_args :: proc(base, head: string) -> string {
	if base == "" do return head
	return strings.concatenate({base, "..", head}, context.temp_allocator)
}

// ---- commits -----------------------------------------------------------------

Delivery_Commit :: struct {
	sha: string `json:"sha"`,
	parents: []string `json:"parents"`,
	author: string `json:"author"`,
	email: string `json:"email"`,
	at: i64 `json:"at"`,
	subject: string `json:"subject"`,
	files: int `json:"files"`,
	adds: int `json:"adds"`,
	dels: int `json:"dels"`,
}

Delivery_Commits :: struct {
	base: string `json:"base"`,
	head: string `json:"head"`,
	commits: []Delivery_Commit `json:"commits"`,
	truncated: bool `json:"truncated"`,
}

// delivery_parse_shortstat reads "3 files changed, 10 insertions(+), 2 deletions(-)". Pure.
delivery_parse_shortstat :: proc(line: string) -> (files, adds, dels: int) {
	for part in strings.split(line, ",", context.temp_allocator) {
		p := strings.trim_space(part)
		sp := strings.index_byte(p, ' ')
		if sp <= 0 do continue
		n, ok := strconv.parse_int(p[:sp])
		if !ok do continue
		switch {
		case strings.contains(p, "file"): files = n
		case strings.contains(p, "insertion"): adds = n
		case strings.contains(p, "deletion"): dels = n
		}
	}
	return
}

// delivery_parse_log reads `git log --format=%x1e%H%x1f%P%x1f%an%x1f%ae%x1f%at%x1f%s --shortstat`. Pure.
delivery_parse_log :: proc(out: string) -> []Delivery_Commit {
	commits := make([dynamic]Delivery_Commit, context.temp_allocator)
	for record in strings.split(out, "\x1e", context.temp_allocator) {
		nl := strings.index_byte(record, '\n')
		header := record if nl < 0 else record[:nl]
		fields := strings.split(header, "\x1f", context.temp_allocator)
		if len(fields) < 6 || !wd_sha(fields[0]) do continue
		c := Delivery_Commit{sha = fields[0], author = fields[2], email = fields[3], subject = strings.join(fields[5:], " ", context.temp_allocator)}
		c.parents = strings.fields(fields[1], context.temp_allocator)
		if at, ok := strconv.parse_i64(fields[4]); ok do c.at = at
		if nl >= 0 {
			rest := record[nl + 1:]
			for line in strings.split_lines_iterator(&rest) {
				if strings.contains(line, "changed") do c.files, c.adds, c.dels = delivery_parse_shortstat(line)
			}
		}
		append(&commits, c)
	}
	return commits[:]
}

delivery_query_commits :: proc(g: WD_Git, home: string, q: Delivery_Query) -> (string, string) {
	clone, cerr := delivery_query_clone(g, home, q)
	if cerr != "" do return "", cerr
	base, head, rerr := delivery_range(g, clone, q)
	if rerr != "" do return "", rerr
	key := delivery_cache_key("commits", q.repo_id, base, head)
	if cached, ok := delivery_cache_get(home, key); ok do return cached, ""
	limit := fmt.tprintf("--max-count=%d", DELIVERY_COMMITS_MAX + 1)
	out, code := wd_git_call(g, clone, {"log", "--no-color", "--no-show-signature", limit,
		"--format=%x1e%H%x1f%P%x1f%an%x1f%ae%x1f%at%x1f%s", "--shortstat", delivery_range_args(base, head), "--"})
	if code != 0 do return "", strings.concatenate({"could not list commits: ", strings.trim_space(out)}, context.temp_allocator)
	commits := delivery_parse_log(out)
	result := Delivery_Commits{base = base, head = head, commits = commits}
	if len(commits) > DELIVERY_COMMITS_MAX {
		result.commits, result.truncated = commits[:DELIVERY_COMMITS_MAX], true
	}
	data := delivery_json(result)
	delivery_cache_put(home, key, data)
	return data, ""
}

// ---- files and diff ------------------------------------------------------------

Delivery_File :: struct {
	path: string `json:"path"`,
	adds: int `json:"adds"`,
	dels: int `json:"dels"`,
	binary: bool `json:"binary"`,
}

Delivery_Files :: struct {
	base: string `json:"base"`,
	head: string `json:"head"`,
	files: []Delivery_File `json:"files"`,
}

Delivery_Patch :: struct {
	path: string `json:"path"`,
	base: string `json:"base"`,
	head: string `json:"head"`,
	patch: string `json:"patch"`,
	truncated: bool `json:"truncated"`,
}

// delivery_parse_numstat reads `git diff --numstat -z --no-renames`. Pure.
delivery_parse_numstat :: proc(out: string) -> []Delivery_File {
	files := make([dynamic]Delivery_File, context.temp_allocator)
	for entry in strings.split(out, "\x00", context.temp_allocator) {
		fields := strings.split_n(entry, "\t", 3, context.temp_allocator)
		if len(fields) != 3 || fields[2] == "" do continue
		f := Delivery_File{path = strings.trim_left(fields[2], "\n")}
		if fields[0] == "-" && fields[1] == "-" {
			f.binary = true
		} else {
			adds, aok := strconv.parse_int(strings.trim_left(fields[0], "\n"))
			dels, dok := strconv.parse_int(fields[1])
			if !aok || !dok do continue
			f.adds, f.dels = adds, dels
		}
		append(&files, f)
	}
	return files[:]
}

delivery_diff_base :: proc(g: WD_Git, clone, base, head: string) -> string {
	if base != "" do return base
	// No common base: compare with the empty tree.
	out, code := wd_git_call(g, clone, {"hash-object", "-t", "tree", "/dev/null"})
	if code == 0 && wd_sha(strings.trim_space(out)) do return strings.clone(strings.trim_space(out), context.temp_allocator)
	return "4b825dc642cb6eb9a060e54bf8d69288fbee4904"
}

delivery_query_files :: proc(g: WD_Git, home: string, q: Delivery_Query) -> (string, string) {
	clone, cerr := delivery_query_clone(g, home, q)
	if cerr != "" do return "", cerr
	base, head, rerr := delivery_range(g, clone, q)
	if rerr != "" do return "", rerr
	key := delivery_cache_key("files", q.repo_id, base, head)
	if cached, ok := delivery_cache_get(home, key); ok do return cached, ""
	out, code := wd_git_call(g, clone, {"diff", "--no-color", "--no-ext-diff", "--no-renames", "--numstat", "-z", delivery_diff_base(g, clone, base, head), head, "--"})
	if code != 0 do return "", strings.concatenate({"could not list changed files: ", strings.trim_space(out)}, context.temp_allocator)
	data := delivery_json(Delivery_Files{base = base, head = head, files = delivery_parse_numstat(out)})
	delivery_cache_put(home, key, data)
	return data, ""
}

delivery_path_ok :: proc(path: string) -> bool {
	if path == "" || len(path) > 4096 || strings.has_prefix(path, "/") || strings.has_prefix(path, "-") do return false
	for b in transmute([]u8)path do if b == 0 do return false
	for part in strings.split(path, "/", context.temp_allocator) do if part == ".." do return false
	return true
}

delivery_query_diff :: proc(g: WD_Git, home: string, q: Delivery_Query) -> (string, string) {
	if !delivery_path_ok(q.path) do return "", "a relative file path is required"
	clone, cerr := delivery_query_clone(g, home, q)
	if cerr != "" do return "", cerr
	base, head, rerr := delivery_range(g, clone, q)
	if rerr != "" do return "", rerr
	key := delivery_cache_key("diff", q.repo_id, base, head, q.path)
	if cached, ok := delivery_cache_get(home, key); ok do return cached, ""
	pathspec := strings.concatenate({":(literal)", q.path}, context.temp_allocator)
	out, code := wd_git_call(g, clone, {"diff", "--no-color", "--no-ext-diff", "--no-renames", delivery_diff_base(g, clone, base, head), head, "--", pathspec})
	result := Delivery_Patch{path = q.path, base = base, head = head}
	switch {
	case code == 0:
		result.patch = out
	case len(out) >= BRIDGE_PROCESS_OUTPUT_LIMIT / 2:
		result.patch = out // the diff was larger than one read: show its start
		result.truncated = true
	case:
		return "", strings.concatenate({"could not read the diff: ", strings.trim_space(out)}, context.temp_allocator)
	}
	if len(result.patch) > DELIVERY_PATCH_MAX {
		cut := strings.last_index_byte(result.patch[:DELIVERY_PATCH_MAX], '\n')
		result.patch, result.truncated = result.patch[:max(cut, 0)], true
	}
	data := delivery_json(result)
	delivery_cache_put(home, key, data)
	return data, ""
}

// ---- branches ------------------------------------------------------------------

Delivery_Branch :: struct {
	name: string `json:"name"`,
	at: i64 `json:"at"`,
}

Delivery_Branches :: struct {
	branches: []Delivery_Branch `json:"branches"`,
	default_branch: string `json:"default_branch"`, // origin's HEAD branch ("" when unknown)
	dest: string `json:"dest"`, // the task's destination
	dest_exists: bool `json:"dest_exists"`, // false: the first merge creates it
	source: string `json:"source"`, // clone | remote
	note: string `json:"note"`,
}

// delivery_branches_finish names the destination a merge would use: the
// task's, else origin's default branch.
delivery_branches_finish :: proc(r: ^Delivery_Branches, dest: string) {
	r.dest = dest if dest != "" else r.default_branch
	for b in r.branches do if b.name == r.dest do r.dest_exists = true
}

delivery_branch_listed :: proc(name: string) -> bool {
	return name != "" && name != "HEAD" && !strings.has_prefix(name, "heimdall/")
}

// delivery_parse_ls_remote reads `git ls-remote --heads`. Pure.
delivery_parse_ls_remote :: proc(out: string) -> []Delivery_Branch {
	branches := make([dynamic]Delivery_Branch, context.temp_allocator)
	text := out
	for line in strings.split_lines_iterator(&text) {
		tab := strings.index_byte(line, '\t')
		if tab < 0 || !wd_sha(line[:tab]) do continue
		name := strings.trim_prefix(line[tab + 1:], "refs/heads/")
		if delivery_branch_listed(name) do append(&branches, Delivery_Branch{name = name})
	}
	slice.sort_by(branches[:], proc(a, b: Delivery_Branch) -> bool { return a.name < b.name })
	return branches[:]
}

// delivery_probe_branches lists the destination choices: the clone's view of
// origin after a fetch, newest first; with no clone yet, ls-remote.
delivery_probe_branches :: proc(g: WD_Git, home: string, q: Delivery_Query) -> (string, string) {
	if !delivery_id_ok(q.repo_id) do return "", "invalid repo id"
	clone, exists := delivery_resolve_clone(g, home, delivery_query_spec(q), q.clone_hint)
	if !exists {
		url := q.clone_url if q.clone_url != "" else q.remote_url
		if url == "" do return "", "the repo has no remote and is not on this machine"
		out, code := wd_git_call(g, "/", {"ls-remote", "--heads", "--", url}, DELIVERY_PROBE_TIMEOUT)
		if code != 0 do return "", strings.concatenate({"could not list the remote's branches: ", strings.trim_space(out)}, context.temp_allocator)
		result := Delivery_Branches{branches = delivery_parse_ls_remote(out), source = "remote"}
		delivery_branches_finish(&result, q.dest)
		return delivery_json(result), ""
	}
	result := Delivery_Branches{source = "clone"}
	prefix := "refs/heads"
	if delivery_has_origin(g, clone) {
		prefix = "refs/remotes/origin"
		out, code := wd_git_call_errors(g, clone, {"fetch", "--quiet", "--prune", "origin", "+refs/heads/*:refs/remotes/origin/*"}, DELIVERY_PROBE_TIMEOUT)
		if code != 0 do result.note = strings.concatenate({"showing the last fetched branches; fetch failed: ", strings.trim_space(out)}, context.temp_allocator)
		result.default_branch = delivery_default_dest(g, clone)
	}
	out, code := wd_git_call(g, clone, {"for-each-ref", "--sort=-committerdate", "--format=%(refname)%1f%(committerdate:unix)", prefix})
	if code != 0 do return "", "could not list branches"
	branches := make([dynamic]Delivery_Branch, context.temp_allocator)
	text := out
	for line in strings.split_lines_iterator(&text) {
		fields := strings.split(line, "\x1f", context.temp_allocator)
		if len(fields) != 2 do continue
		name := strings.trim_prefix(strings.trim_prefix(fields[0], prefix), "/")
		if !delivery_branch_listed(name) do continue
		at, _ := strconv.parse_i64(fields[1])
		append(&branches, Delivery_Branch{name = name, at = at})
	}
	result.branches = branches[:]
	delivery_branches_finish(&result, q.dest)
	return delivery_json(result), ""
}

// ---- refresh -------------------------------------------------------------------

// Delivery_Refresh is what this machine sees now; the hub turns it into the row.
Delivery_Refresh :: struct {
	task_id: string `json:"task_id"`,
	state: string `json:"state"`,
	head: string `json:"head"`,
	base: string `json:"base"`,
	dest_tip: string `json:"dest_tip"`,
	commits: int `json:"commits"`,
	files: int `json:"files"`,
	adds: int `json:"adds"`,
	dels: int `json:"dels"`,
	dirty: bool `json:"dirty"`,
	worktree: string `json:"worktree"`, // ready | missing | none
	worktree_path: string `json:"worktree_path"`,
	landed_sha: string `json:"landed_sha"`,
	landed_via: string `json:"landed_via"`, // ancestry | patch
	pushed: bool `json:"pushed"`,
	note: string `json:"note"`,
	clone_path: string `json:"clone_path"`,
	clone_kind: string `json:"clone_kind"`, // managed | linked
	// The clone's origin (as configured, a relative path made absolute), so
	// the hub can learn the remote of a repo it only knows as a folder.
	clone_origin_url: string `json:"clone_origin_url"`,
	default_branch: string `json:"default_branch"`,
}

// delivery_refresh_state orders what was observed into one state. Pure.
delivery_refresh_state :: proc(r: Delivery_Refresh) -> string {
	switch {
	case r.landed_via != "": return "landed"
	case r.commits > 0 && r.pushed: return "pushed"
	case r.commits > 0: return "not_pushed"
	case r.dirty: return "uncommitted"
	case r.worktree == "ready": return "working"
	}
	return "no_changes"
}

delivery_clone_kind :: proc(home, repo_id, clone: string) -> string {
	return "managed" if clone == delivery_managed_clone_path(home, repo_id) else "linked"
}

// delivery_landed checks whether head already reached the destination: as an
// ancestor (merged or fast-forwarded), or as equivalent patches (cherry-picked,
// squashed one by one, or rebased). Pure over git.
delivery_landed :: proc(g: WD_Git, clone, base, head, tip: string) -> (sha, via: string) {
	if tip == "" || head == "" do return "", ""
	if _, code := wd_git_call(g, clone, {"merge-base", "--is-ancestor", head, tip}); code == 0 do return head, "ancestry"
	args := make([dynamic]string, context.temp_allocator)
	append(&args, "cherry", tip, head)
	if base != "" do append(&args, base)
	out, code := wd_git_call(g, clone, args[:])
	if code != 0 do return "", ""
	seen, unmatched := 0, 0
	text := out
	for line in strings.split_lines_iterator(&text) {
		if strings.has_prefix(line, "- ") do seen += 1
		if strings.has_prefix(line, "+ ") do unmatched += 1
	}
	if seen > 0 && unmatched == 0 do return tip, "patch"
	return "", ""
}

delivery_probe_refresh :: proc(g: WD_Git, home: string, q: Delivery_Query) -> (string, string) {
	if !delivery_id_ok(q.repo_id) || !delivery_id_ok(q.task_id) do return "", "invalid repo or task id"
	r := Delivery_Refresh{task_id = q.task_id, worktree = "none"}
	clone, exists := delivery_resolve_clone(g, home, delivery_query_spec(q), q.clone_hint)
	if !exists do return "", "the repo is not cloned on this machine yet"
	r.clone_path, r.clone_kind = clone, delivery_clone_kind(home, q.repo_id, clone)
	r.clone_origin_url = delivery_origin_absolute(g, clone)
	if delivery_has_origin(g, clone) {
		out, code := wd_git_call_errors(g, clone, {"fetch", "--quiet", "--prune", "origin", "+refs/heads/*:refs/remotes/origin/*"}, DELIVERY_NETWORK_TIMEOUT)
		if code != 0 do r.note = strings.concatenate({"could not reach origin, using the last fetch: ", strings.trim_space(out)}, context.temp_allocator)
	}
	r.dest_tip = delivery_dest_tip(g, clone, delivery_query_dest(g, clone, q))
	head := ""
	if q.branch != "" {
		if workdir := delivery_checked_out_at(g, clone, q.branch); workdir != "" {
			if os.is_dir(workdir) {
				r.worktree, r.worktree_path = "ready", workdir
				head = delivery_rev(g, workdir, "HEAD")
				st, code := wd_git_call(g, workdir, {"status", "--porcelain", "--untracked-files=normal"})
				r.dirty = code == 0 && strings.trim_space(st) != ""
			} else {
				r.worktree, r.worktree_path = "missing", workdir
			}
		}
		if head == "" do head = delivery_rev(g, clone, strings.concatenate({"refs/heads/", q.branch}, context.temp_allocator))
	}
	// The task's branch is gone (merged and deleted): judge the commit the hub
	// knows. A branch that is gone after its work landed is not "no work".
	from_hub := false
	if head == "" && wd_sha(q.head) {
		head = delivery_rev(g, clone, q.head)
		from_hub = head != ""
	}
	if head != "" {
		qq := q
		qq.head = head
		base, h, _ := delivery_range(g, clone, qq)
		r.base, r.head = base, h
		if base != head {
			out, code := wd_git_call(g, clone, {"rev-list", "--count", delivery_range_args(base, head)})
			if code == 0 do r.commits, _ = strconv.parse_int(strings.trim_space(out))
			if r.commits > 0 {
				stat, scode := wd_git_call(g, clone, {"diff", "--no-color", "--no-ext-diff", "--shortstat", delivery_diff_base(g, clone, base, head), head, "--"})
				if scode == 0 do r.files, r.adds, r.dels = delivery_parse_shortstat(strings.trim_space(stat))
			}
		}
		if r.commits > 0 {
			r.landed_sha, r.landed_via = delivery_landed(g, clone, base, head, r.dest_tip)
			out, code := wd_git_call(g, clone, {"for-each-ref", "--count=1", "--contains", head, "--format=%(refname)", "refs/remotes/origin"})
			r.pushed = code == 0 && strings.trim_space(out) != ""
		} else if from_hub && r.dest_tip != "" {
			// Counted from the destination, the landed work has no commits of
			// its own any more: check that it is in the destination.
			if _, code := wd_git_call(g, clone, {"merge-base", "--is-ancestor", head, r.dest_tip}); code == 0 {
				r.landed_sha, r.landed_via = head, "ancestry"
			}
		}
	}
	r.default_branch = delivery_default_dest(g, clone)
	r.state = delivery_refresh_state(r)
	return delivery_json(r), ""
}

// ---- doctor --------------------------------------------------------------------

Delivery_Check :: struct {
	name: string `json:"name"`,
	ok: bool `json:"ok"`,
	detail: string `json:"detail"`,
	fix: string `json:"fix"`,
}

Delivery_Doctor :: struct {
	checks: []Delivery_Check `json:"checks"`,
	ok: bool `json:"ok"`,
	// The clone this machine uses for the repo ("" when it has none), for the
	// hub's machine list.
	clone_path: string `json:"clone_path"`,
	clone_kind: string `json:"clone_kind"`,
}

// delivery_probe_doctor explains, in order, what stands between the task
// and its destination, with the command that fixes each problem.
delivery_probe_doctor :: proc(g: WD_Git, home: string, q: Delivery_Query) -> (string, string) {
	if !delivery_id_ok(q.repo_id) || !delivery_id_ok(q.task_id) do return "", "invalid repo or task id"
	checks := make([dynamic]Delivery_Check, context.temp_allocator)
	add :: proc(list: ^[dynamic]Delivery_Check, name: string, ok: bool, detail, fix: string) {
		append(list, Delivery_Check{name = name, ok = ok, detail = detail, fix = "" if ok else fix})
	}
	clone, exists := delivery_resolve_clone(g, home, delivery_query_spec(q), q.clone_hint)
	link_fix := fmt.tprintf("ham-ctl repo link %s <your clone>, or start the task here to clone it", q.repo_id)
	add(&checks, "clone", exists, clone if exists else "no clone of this repo on this machine", link_fix)
	if !exists do return delivery_json(Delivery_Doctor{checks = checks[:]}), ""
	clone_kind := delivery_clone_kind(home, q.repo_id, clone)
	// No destination from the hub: check against the clone's default branch,
	// as the merge will.
	q := q
	if q.dest == "" do q.dest = delivery_default_dest(g, clone)
	has_origin := delivery_has_origin(g, clone)
	if q.remote_url != "" {
		matches := delivery_origin_identity(g, clone) == q.remote_url
		detail := "the clone has no origin remote"
		if has_origin do detail = delivery_origin_url(g, clone) if matches else fmt.tprintf("origin is %s, not this repo (%s)", delivery_origin_url(g, clone), q.remote_url)
		add(&checks, "origin", has_origin && matches, detail,
			fmt.tprintf("git -C %s remote %s origin %s", clone, "set-url" if has_origin else "add", q.clone_url if q.clone_url != "" else q.remote_url))
	}
	reachable := false
	if has_origin {
		out, code := wd_git_call_errors(g, clone, {"ls-remote", "--heads", "origin", q.dest if q.dest != "" else "HEAD"}, DELIVERY_PROBE_TIMEOUT)
		reachable = code == 0
		add(&checks, "remote reachable", reachable, "origin answered" if reachable else strings.trim_space(out),
			"check the network and this machine's Git credentials for the remote")
		if reachable && q.dest != "" {
			add(&checks, "destination", strings.trim_space(out) != "", fmt.tprintf("%s exists on origin", q.dest) if strings.trim_space(out) != "" else fmt.tprintf("origin has no branch %s", q.dest),
				fmt.tprintf("ham-ctl hub repos assign --task-id %s --repo-id %s --dest <existing branch>", q.task_id, q.repo_id))
		}
	}
	if q.branch != "" {
		workdir := delivery_checked_out_at(g, clone, q.branch)
		switch {
		case workdir != "" && os.is_dir(workdir):
			add(&checks, "worktree", true, workdir, "")
			st, code := wd_git_call(g, workdir, {"status", "--porcelain"})
			clean := code == 0 && strings.trim_space(st) == ""
			add(&checks, "committed", clean, "no uncommitted changes" if clean else "the worktree has uncommitted changes",
				fmt.tprintf("commit them in %s (git -C %s status)", workdir, workdir))
		case workdir != "" && wd_sha(q.head) && delivery_rev(g, clone, q.head) != "":
			// Deleted after submit: nothing is lost, the submitted commit is
			// still on the task branch (and pinned once merged).
			kept := fmt.tprintf("the task branch %s", q.branch)
			if pins, pcode := wd_git_call(g, clone, {"for-each-ref", "--count=1", "--format=%(refname)", strings.concatenate({"refs/heimdall/tasks/", q.task_id, "/"}, context.temp_allocator)}); pcode == 0 && strings.trim_space(pins) != "" {
				kept = strings.trim_space(pins)
			}
			add(&checks, "worktree", true, fmt.tprintf("%s was deleted after submit; the submitted commit is kept on %s (git -C %s worktree prune tidies the record)", workdir, kept, clone), "")
		case workdir != "":
			add(&checks, "worktree", false, fmt.tprintf("%s was deleted before anything was submitted", workdir),
				fmt.tprintf("git -C %s worktree prune, then take the task again (ham-ctl lease next) to recreate it", clone))
		case:
			add(&checks, "worktree", true, "no worktree on this machine (none needed once submitted)", "")
		}
	}
	if wd_sha(q.head) {
		present := delivery_rev(g, clone, q.head) != ""
		add(&checks, "submitted commit", present, fmt.tprintf("%s is here", q.head[:7]) if present else fmt.tprintf("%s is not on this machine", q.head[:7]),
			"run doctor on the machine that did the work (the task's bridge)")
		if present && has_origin {
			out, code := wd_git_call(g, clone, {"for-each-ref", "--count=1", "--contains", q.head, "--format=%(refname:short)", "refs/remotes/origin"})
			pushed := code == 0 && strings.trim_space(out) != ""
			add(&checks, "pushed", pushed, fmt.tprintf("on %s", strings.trim_space(out)) if pushed else "the commits exist only on this machine",
				fmt.tprintf("git -C %s push origin %s:refs/heads/%s", clone, q.head, q.branch if q.branch != "" else "<branch>"))
		}
	}
	if has_origin && reachable && q.dest != "" {
		tip := delivery_dest_tip(g, clone, q.dest)
		if tip != "" {
			fix := "give this machine write access to the remote, or merge the task's branch yourself"
			if local, is_local := delivery_local_origin(g, clone); is_local {
				// A dry run writes nothing, so it cannot see a read-only folder:
				// check the folders a push writes.
				blocked := delivery_unwritable(local)
				add(&checks, "push access", blocked == "", fmt.tprintf("can write to %s", local) if blocked == "" else fmt.tprintf("cannot write to %s", blocked), fix)
			} else {
				out, code := wd_git_call_errors(g, clone, {"push", "--dry-run", "--porcelain", "origin", strings.concatenate({tip, ":refs/heads/", q.dest}, context.temp_allocator)}, DELIVERY_PROBE_TIMEOUT)
				add(&checks, "push access", code == 0, fmt.tprintf("can push to %s (dry run: branch protection is not checked)", q.dest) if code == 0 else strings.trim_space(out), fix)
			}
		}
	}
	ok := true
	for c in checks do if !c.ok do ok = false
	return delivery_json(Delivery_Doctor{checks = checks[:], ok = ok, clone_path = clone, clone_kind = clone_kind}), ""
}

// delivery_local_origin is the folder of an origin on this machine's disk.
delivery_local_origin :: proc(g: WD_Git, clone: string) -> (string, bool) {
	id := delivery_origin_identity(g, clone)
	if !strings.has_prefix(id, "file://") do return "", false
	return id[len("file://"):], true
}

// delivery_unwritable names the first folder a push into this repository
// needs to write but cannot ("" when all are writable). A bare repo keeps
// objects and refs at its top; a non-bare one under .git.
delivery_unwritable :: proc(repo: string) -> string {
	git_dir := repo
	if os.is_dir(strings.concatenate({repo, "/.git"}, context.temp_allocator)) do git_dir = strings.concatenate({repo, "/.git"}, context.temp_allocator)
	for sub in ([]string{"objects", "refs/heads", "refs"}) {
		dir := strings.concatenate({git_dir, "/", sub}, context.temp_allocator)
		if os.is_dir(dir) && !bridge_os_is_writable(dir) do return dir
	}
	return ""
}

// ---- dispatch ------------------------------------------------------------------

delivery_query_run :: proc(g: WD_Git, home: string, type: string, q: Delivery_Query) -> (string, string) {
	switch type {
	case "delivery_query":
		switch q.op {
		case "commits": return delivery_query_commits(g, home, q)
		case "files": return delivery_query_files(g, home, q)
		case "diff": return delivery_query_diff(g, home, q)
		}
	case "delivery_probe":
		switch q.op {
		case "branches": return delivery_probe_branches(g, home, q)
		case "refresh": return delivery_probe_refresh(g, home, q)
		case "doctor": return delivery_probe_doctor(g, home, q)
		}
	}
	return "", fmt.tprintf("unknown %s op %q", type, q.op)
}

// bridge_delivery_query_handle answers delivery_query and delivery_probe.
bridge_delivery_query_handle :: proc(conn: ^ws.Connection, type, text: string) -> bool {
	if type != "delivery_query" && type != "delivery_probe" do return false
	q: Delivery_Query
	command_id := jsonx.extract_string(text, "command_id", "", true, context.temp_allocator)
	if json.unmarshal_string(text, &q, json.DEFAULT_SPECIFICATION, context.temp_allocator) != nil {
		_ = bridge_hub_send(conn, delivery_query_reply(command_id, strings.concatenate({type, "_result"}, context.temp_allocator), "", "invalid delivery command"))
		return true
	}
	if cached, ok := bridge_runtime_cached_command(command_id); ok {
		_ = bridge_hub_send(conn, cached)
		return true
	}
	data, err := delivery_query_run(delivery_git(), delivery_home(), type, q)
	out := delivery_query_reply(command_id, strings.concatenate({type, "_result"}, context.temp_allocator), data, err)
	bridge_runtime_cache_command(command_id, out)
	_ = bridge_hub_send(conn, out)
	return true
}
