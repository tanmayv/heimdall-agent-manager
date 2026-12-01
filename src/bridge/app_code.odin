package main

// App code preparation (Apps & Scripts, A4a): fetch, per-commit checkouts, builds, Dev sources
// and pruning. Preparing runs the manifest's build commands as the owner's OS user, so a caller
// must first decide that the owner allowed this app, repository, ref rule and manifest path on
// this bridge. The Hub reaches this only through app_session.odin, under a standing grant.
//
// Layout, all owner-only, under <data_dir>/apps/<app_id>/:
//   repo.git/         bridge-owned bare repository; the owner's checkout is only ever read
//   code/<commit>/    checkouts of published commits
//   dev/<commit>/     checkouts of Dev refs, kept apart so a Dev commit never counts as published
//   work/<id>/        snapshot copies of a working tree
//   state/<area>-<name>/  "ready" (Unix ms) once complete, "build-<process>" once built
//   trash/, tmp/, lock
//
// A directory counts only when its "ready" file exists, so an interrupted step is redone. Code is
// addressed by commit id, so moving a branch or tag never changes code that was prepared before.
// Submodules are not fetched. A build is not a sandbox: it has the owner's OS access.

import "core:crypto/hash"
import "core:encoding/hex"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:time"
import app_manifest "odin_test:lib/app_manifest"

BRIDGE_APP_GIT_OUTPUT_MAX :: 64 * 1024 * 1024
BRIDGE_APP_FETCH_TIMEOUT :: 5 * time.Minute
BRIDGE_APP_CHECKOUT_TIMEOUT :: 5 * time.Minute
BRIDGE_APP_BUILD_TIMEOUT :: 15 * time.Minute
BRIDGE_APP_BUILD_OUTPUT_MAX :: 64 * 1024 * 1024
BRIDGE_APP_LOG_TAIL_BYTES :: 8 * 1024
BRIDGE_APP_REF_MAX_BYTES :: 255
BRIDGE_APP_KEEP_MAX :: 256

// Codes are stable; messages are for people. Neither holds git output, URLs or credentials.
// log_tail is build output: it may hold whatever the build printed, so a caller must seal it
// before it leaves the bridge.
Bridge_App_Error :: struct {
	code:     string,
	message:  string,
	log_tail: string,
}

Bridge_App_Release_Kind :: enum {Branch, Tag}

// Bridge_App_Source names the repository. project_path is the top level of the owner's checkout
// on this bridge; manifest_path is .ninjy/apps/<slug>.json.
Bridge_App_Source :: struct {
	data_dir:      string,
	app_id:        string,
	project_path:  string,
	manifest_path: string,
}

// Bridge_App_Release is the app's one publish rule. A tag pattern may hold one '*'.
Bridge_App_Release :: struct {
	kind: Bridge_App_Release_Kind,
	ref:  string,
}

// Bridge_App_Code is prepared code. commit, ref and manifest_hash are all that the Hub stores.
// Strings belong to the caller (bridge_app_code_destroy).
Bridge_App_Code :: struct {
	area:          string, // "code", "dev" or "work"
	name:          string, // directory name within the area
	path:          string,
	commit:        string, // "" for a snapshot of a repository without commits
	ref:           string, // branch, tag or Dev ref that was resolved; "" when only a commit was given
	manifest_hash: string, // hex SHA-256 of the manifest bytes
	dirty:         bool,   // a snapshot with uncommitted changes
	skipped_links: int,    // symlinks left out of a snapshot because they point outside it
	manifest:      app_manifest.Manifest,
}

Bridge_App_Git_Config :: struct {
	key, value: string,
}

bridge_app_code_destroy :: proc(code: ^Bridge_App_Code) {
	for text in ([]string{code.name, code.path, code.commit, code.ref, code.manifest_hash}) do delete(text)
	app_manifest.manifest_destroy(&code.manifest)
	code^ = {}
}

bridge_app_error_destroy :: proc(err: Bridge_App_Error) {
	delete(err.message)
	delete(err.log_tail)
}

@(private = "file")
fail :: proc(code, message: string) -> Bridge_App_Error {
	return {code = code, message = strings.clone(message)}
}

bridge_app_join :: proc(parts: ..string) -> string {
	return strings.concatenate(parts, context.temp_allocator)
}

bridge_app_itoa :: proc(value: int) -> string {
	return fmt.tprintf("%d", value)
}

// ── Input checks ────────────────────────────────────────────────────────────

// bridge_app_id_valid: an opaque id used as one directory name.
bridge_app_id_valid :: proc(id: string) -> bool {
	if len(id) == 0 || len(id) > 64 do return false
	for i in 0 ..< len(id) {
		switch id[i] {
		case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9':
		case '_', '-': if i == 0 do return false
		case: return false
		}
	}
	return true
}

bridge_app_commit_valid :: proc(commit: string) -> bool {
	if len(commit) != 40 && len(commit) != 64 do return false
	for i in 0 ..< len(commit) {
		switch commit[i] {
		case 'a' ..= 'f', '0' ..= '9':
		case: return false
		}
	}
	return true
}

// bridge_app_ref_valid accepts a plain branch or tag name: never an option, a revision
// expression (^ ~ : @{ ..) or a path trick. With `pattern`, one '*' is allowed.
bridge_app_ref_valid :: proc(ref: string, pattern := false) -> bool {
	if len(ref) == 0 || len(ref) > BRIDGE_APP_REF_MAX_BYTES do return false
	stars := 0
	for i in 0 ..< len(ref) {
		switch ref[i] {
		case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9', '.', '_', '-', '+', '/', '@', '=', '#':
		case '*': stars += 1
		case: return false
		}
	}
	if stars > (1 if pattern else 0) || ref == "@" || ref == "HEAD" || ref[0] == '-' do return false
	if strings.contains(ref, "..") || strings.contains(ref, "@{") do return false
	rest := ref
	for part in strings.split_iterator(&rest, "/") {
		if part == "" || part[0] == '.' || part[0] == '-' || strings.has_suffix(part, ".") || strings.has_suffix(part, ".lock") do return false
	}
	return ref[len(ref) - 1] != '/'
}

// bridge_app_manifest_path_valid accepts exactly .ninjy/apps/<slug>.json.
bridge_app_manifest_path_valid :: proc(path: string) -> bool {
	PREFIX :: ".ninjy/apps/"
	SUFFIX :: ".json"
	if !strings.has_prefix(path, PREFIX) || !strings.has_suffix(path, SUFFIX) || len(path) <= len(PREFIX) + len(SUFFIX) do return false
	slug := path[len(PREFIX):len(path) - len(SUFFIX)]
	if len(slug) > 63 || slug[0] == '-' || slug[len(slug) - 1] == '-' do return false
	for i in 0 ..< len(slug) {
		switch slug[i] {
		case 'a' ..= 'z', '0' ..= '9', '-':
		case: return false
		}
	}
	return true
}

bridge_app_project_path_valid :: proc(path: string) -> bool {
	if !os.is_absolute_path(path) do return false
	for i in 0 ..< len(path) do if path[i] < 0x20 || path[i] == 0x7f do return false
	rest := path
	for part in strings.split_iterator(&rest, "/") do if part == ".." do return false
	return true
}

// ── Workspace ───────────────────────────────────────────────────────────────

// Workspace is an open, locked app directory. Close releases the lock; a crash releases it too.
@(private = "file")
Workspace :: struct {
	root:     string, // temp
	repo:     string, // temp
	project:  string,
	manifest: string,
	lock:     ACP_Adapter_Lock,
}

@(private = "file")
real_directory :: proc(path: string) -> bool {
	info, err := os.lstat(path, context.temp_allocator)
	return err == nil && info.type == .Directory
}

// bridge_app_private_directory makes `path` and refuses a symlink or file in its place.
bridge_app_private_directory :: proc(path: string) -> bool {
	if bridge_make_directory_all(path, {.Read_User, .Write_User, .Execute_User}) != nil do return false
	return real_directory(path)
}

@(private = "file")
workspace_open :: proc(data_dir, app_id: string) -> (w: Workspace, err: Bridge_App_Error) {
	if !bridge_app_id_valid(app_id) do return {}, fail("invalid_app", "The app id is not valid.")
	if !bridge_app_project_path_valid(data_dir) do return {}, fail("invalid_data_dir", "The data directory must be an absolute path.")
	w.root = bridge_app_join(strings.trim_right(data_dir, "/"), "/apps/", app_id)
	w.repo = bridge_app_join(w.root, "/repo.git")
	for sub in ([]string{"", "/code", "/dev", "/work", "/state", "/trash", "/tmp"}) {
		if !bridge_app_private_directory(bridge_app_join(w.root, sub)) do return {}, fail("storage_failed", "The app directory could not be created.")
	}
	lock, state := acp_adapter_lock_acquire(bridge_app_join(w.root, "/lock"))
	switch state {
	case .Acquired: w.lock = lock
	case .Busy: return {}, fail("busy", "Another step for this app is still running.")
	case .Error: return {}, fail("storage_failed", "The app could not be locked.")
	}
	return w, {}
}

@(private = "file")
workspace_close :: proc(w: ^Workspace) {
	acp_adapter_lock_release(w.lock)
}

// source_open checks the source and opens its workspace, with the bare repository in place.
@(private = "file")
source_open :: proc(source: Bridge_App_Source) -> (w: Workspace, err: Bridge_App_Error) {
	if !bridge_app_manifest_path_valid(source.manifest_path) do return {}, fail("invalid_manifest_path", "The manifest must be .ninjy/apps/<slug>.json.")
	if !bridge_app_project_path_valid(source.project_path) || !os.is_dir(source.project_path) do return {}, fail("invalid_project_path", "The project path is not a directory on this bridge.")
	prefix := bridge_app_git(source.project_path, {"rev-parse", "--show-prefix"})
	if !bridge_app_git_ok(prefix) do return {}, fail("not_a_repository", "The project path is not a git repository.")
	if strings.trim_space(prefix.output) != "" do return {}, fail("not_repository_root", "The project path must be the top of its git repository.")

	w, err = workspace_open(source.data_dir, source.app_id)
	if err.code != "" do return
	w.project, w.manifest = source.project_path, source.manifest_path
	if !os.exists(bridge_app_join(w.repo, "/HEAD")) {
		// --template= leaves out sample hooks. Object format must match the owner's repository.
		format := bridge_app_git(w.project, {"rev-parse", "--show-object-format"})
		name := strings.trim_space(format.output)
		if !bridge_app_git_ok(format) || (name != "sha1" && name != "sha256") do name = "sha1"
		made := bridge_app_git(w.root, {"init", "--quiet", "--bare", "--template=", bridge_app_join("--object-format=", name), w.repo})
		if !bridge_app_git_ok(made) {
			workspace_close(&w)
			return {}, fail("storage_failed", "The app repository could not be created.")
		}
	}
	return w, {}
}

@(private = "file")
repo_git :: proc(w: ^Workspace, args: ..string) -> Bridge_App_Exec {
	argv := make([dynamic]string, context.temp_allocator)
	append(&argv, bridge_app_join("--git-dir=", w.repo))
	append(&argv, ..args)
	return bridge_app_git(w.root, argv[:])
}

// resolve returns the commit a full ref name or id points at in the app repository.
@(private = "file")
resolve :: proc(w: ^Workspace, name: string) -> (commit: string, ok: bool) {
	run := repo_git(w, "rev-parse", "--verify", "--quiet", "--end-of-options", bridge_app_join(name, "^{commit}"))
	commit = strings.trim_space(run.output)
	return commit, bridge_app_git_ok(run) && bridge_app_commit_valid(commit)
}

@(private = "file")
state_dir :: proc(w: ^Workspace, area, name: string) -> string {
	return bridge_app_join(w.root, "/state/", area, "-", name)
}

@(private = "file")
ready_time :: proc(w: ^Workspace, area, name: string) -> (ms: i64, ready: bool) {
	text, err := os.read_entire_file(bridge_app_join(state_dir(w, area, name), "/ready"), context.temp_allocator)
	if err != nil do return 0, false
	return strconv.parse_i64(strings.trim_space(string(text)))
}

@(private = "file")
is_ready :: proc(w: ^Workspace, area, name: string) -> bool {
	_, ready := ready_time(w, area, name)
	return ready && real_directory(bridge_app_join(w.root, "/", area, "/", name))
}

@(private = "file")
mark_ready :: proc(w: ^Workspace, area, name: string) -> bool {
	now := fmt.tprintf("%d", time.to_unix_nanoseconds(time.now()) / 1_000_000)
	return bridge_retry_atomic_write(bridge_app_join(state_dir(w, area, name), "/ready"), transmute([]byte)now)
}

// discard removes one prepared directory. State goes first, so a half-removed directory never
// counts as ready; the rename means a path is gone at once even if deleting takes long.
@(private = "file")
discard :: proc(w: ^Workspace, area, name: string) -> bool {
	state := state_dir(w, area, name)
	if real_directory(state) && os.remove_all(state) != nil do return false
	path := bridge_app_join(w.root, "/", area, "/", name)
	info, err := os.lstat(path, context.temp_allocator)
	if err != nil do return !os.exists(path)
	if info.type != .Directory do return os.remove(path) == nil
	@(static) counter: int
	trash := bridge_app_join(w.root, "/trash/", fmt.tprintf("%d-%d", time.to_unix_nanoseconds(time.now()), sync.atomic_add(&counter, 1)))
	if os.rename(path, trash) != nil do return false
	return os.remove_all(trash) == nil
}

@(private = "file")
manifest_load :: proc(bytes: string, code: ^Bridge_App_Code) -> Bridge_App_Error {
	manifest, problem, ok := app_manifest.parse(bytes)
	if !ok {
		defer app_manifest.error_destroy(problem)
		return fail("manifest_invalid", bridge_app_join(problem.path, " ", problem.message))
	}
	code.manifest = manifest
	digest: [32]byte
	hash.hash_string_to_buffer(.SHA256, bytes, digest[:])
	encoded, _ := hex.encode(digest[:])
	code.manifest_hash = string(encoded)
	return {}
}

// commit_manifest reads the manifest from the commit itself, not from a checkout that a build or
// a running process may have changed. A symlink there is not a manifest.
@(private = "file")
commit_manifest :: proc(w: ^Workspace, commit: string, code: ^Bridge_App_Code) -> Bridge_App_Error {
	entry := repo_git(w, "ls-tree", "--end-of-options", commit, w.manifest)
	if !bridge_app_git_ok(entry) || !(strings.has_prefix(entry.output, "100644 blob ") || strings.has_prefix(entry.output, "100755 blob ")) {
		return fail("manifest_missing", "The commit has no manifest file at that path.")
	}
	blob := bridge_app_git(w.root, {bridge_app_join("--git-dir=", w.repo), "cat-file", "blob", bridge_app_join(commit, ":", w.manifest)}, output_limit = app_manifest.MANIFEST_MAX_BYTES)
	if blob.end == .Output_Limit do return fail("manifest_invalid", "The manifest is too large.")
	if !bridge_app_git_ok(blob) do return fail("manifest_missing", "The manifest could not be read.")
	return manifest_load(blob.output, code)
}

// checkout makes <area>/<commit> a complete checkout, or leaves a finished one untouched.
@(private = "file")
checkout :: proc(w: ^Workspace, area, commit, ref: string) -> (code: Bridge_App_Code, err: Bridge_App_Error) {
	defer if err.code != "" do bridge_app_code_destroy(&code)
	err = commit_manifest(w, commit, &code)
	if err.code != "" do return
	path := bridge_app_join(w.root, "/", area, "/", commit)
	if !is_ready(w, area, commit) {
		if !discard(w, area, commit) do return code, fail("storage_failed", "An incomplete checkout could not be removed.")
		_ = repo_git(w, "worktree", "prune", "--expire=now")
		added := bridge_app_git(
			w.root, {bridge_app_join("--git-dir=", w.repo), "worktree", "add", "--quiet", "--force", "--detach", path, commit},
			timeout = BRIDGE_APP_CHECKOUT_TIMEOUT,
		)
		if !bridge_app_git_ok(added) || !mark_ready(w, area, commit) {
			_ = discard(w, area, commit)
			return code, fail("checkout_failed", "The commit could not be checked out.")
		}
	}
	code.area = area
	code.name, code.path = strings.clone(commit), strings.clone(path)
	code.commit, code.ref = strings.clone(commit), strings.clone(ref)
	return code, {}
}

// ── Published code ──────────────────────────────────────────────────────────

// remote_config gives the fetch the owner's remote and the credential-related settings of the
// owner's checkout. Global settings apply by themselves.
@(private = "file")
remote_config :: proc(project: string) -> (config: []Bridge_App_Git_Config, err: Bridge_App_Error) {
	remote := bridge_app_git(project, {"remote", "get-url", "origin"})
	url := strings.trim_space(remote.output)
	if !bridge_app_git_ok(remote) || url == "" do return nil, fail("no_remote", "The project has no remote named origin.")
	if url[0] == '-' || strings.contains(url, "::") || strings.contains_any(url, "\r\n") do return nil, fail("remote_not_supported", "The project's origin is not a supported URL.")
	colon, slash := strings.index_byte(url, ':'), strings.index_byte(url, '/')
	is_path := colon < 0 || (slash >= 0 && slash < colon)
	if is_path && !os.is_absolute_path(url) do url = bridge_app_join(project, "/", url)

	list := make([dynamic]Bridge_App_Git_Config, context.temp_allocator)
	append(&list, Bridge_App_Git_Config{"remote.app.url", url})
	local := bridge_app_git(project, {"config", "--local", "--includes", "--null", "--get-regexp", `^(credential\.|http\.|url\.|core\.sshcommand$|ssh\.)`})
	if bridge_app_git_ok(local) {
		rest := local.output
		for entry in strings.split_iterator(&rest, "\x00") {
			newline := strings.index_byte(entry, '\n')
			if newline > 0 do append(&list, Bridge_App_Git_Config{entry[:newline], entry[newline + 1:]})
		}
	}
	return list[:], {}
}

@(private = "file")
BRANCH_REF :: "refs/ninjy/branch"

// tag_space is a ref namespace for one tag rule. Rules do not share one: tags left by an earlier
// rule could clash with new names ("v1" and "v1/a").
@(private = "file")
tag_space :: proc(pattern: string) -> string {
	digest: [32]byte
	hash.hash_string_to_buffer(.SHA256, pattern, digest[:])
	encoded, _ := hex.encode(digest[:8], context.temp_allocator)
	return bridge_app_join("refs/ninjy/tags-", string(encoded), "/")
}

// fetch_release refreshes refs/ninjy/ from origin. It writes only the app repository, so code
// already checked out is not touched.
@(private = "file")
fetch_release :: proc(w: ^Workspace, release: Bridge_App_Release) -> Bridge_App_Error {
	config, err := remote_config(w.project)
	if err.code != "" do return err
	refspec := bridge_app_join("+refs/heads/", release.ref, ":", BRANCH_REF)
	if release.kind == .Tag do refspec = bridge_app_join("+refs/tags/", release.ref, ":", tag_space(release.ref), release.ref)
	run := bridge_app_git(
		w.root,
		{bridge_app_join("--git-dir=", w.repo), "fetch", "--quiet", "--prune", "--no-tags", "--no-write-fetch-head", "--no-recurse-submodules", "--end-of-options", "app", refspec},
		config, BRIDGE_APP_FETCH_TIMEOUT,
	)
	if run.end == .Timed_Out do return fail("fetch_timeout", "Fetching from origin took too long.")
	if !bridge_app_git_ok(run) do return fail("fetch_failed", "Fetching from origin failed. Check the ref, the network and this machine's git credentials.")
	return {}
}

// matching_tags lists fetched tags that match the rule, highest version first.
@(private = "file")
matching_tags :: proc(w: ^Workspace, pattern: string) -> []string {
	space := tag_space(pattern)
	run := repo_git(w, "for-each-ref", "--sort=-version:refname", "--format=%(refname)", space)
	tags := make([dynamic]string, context.temp_allocator)
	if !bridge_app_git_ok(run) do return nil
	star := strings.index_byte(pattern, '*')
	rest := run.output
	for line in strings.split_lines_iterator(&rest) {
		tag := strings.trim_prefix(line, space)
		matched := tag == pattern
		if star >= 0 do matched = len(tag) >= len(pattern) - 1 && strings.has_prefix(tag, pattern[:star]) && strings.has_suffix(tag, pattern[star + 1:])
		if matched do append(&tags, tag)
	}
	return tags[:]
}

// published_commit picks the newest commit of the rule, or checks that `wanted` belongs to it.
@(private = "file")
published_commit :: proc(w: ^Workspace, release: Bridge_App_Release, wanted: string) -> (commit, ref: string, err: Bridge_App_Error) {
	switch release.kind {
	case .Branch:
		tip, found := resolve(w, BRANCH_REF)
		if !found do return "", "", fail("ref_not_found", "The branch does not exist on origin.")
		if wanted == "" || wanted == tip do return tip, release.ref, {}
		ancestor := repo_git(w, "merge-base", "--is-ancestor", "--end-of-options", wanted, tip)
		if !bridge_app_git_ok(ancestor) do return "", "", fail("commit_not_published", "The commit is not part of the app's branch.")
		return wanted, release.ref, {}
	case .Tag:
		for tag in matching_tags(w, release.ref) {
			tagged, found := resolve(w, bridge_app_join(tag_space(release.ref), tag))
			if found && (wanted == "" || wanted == tagged) do return tagged, tag, {}
		}
		if wanted != "" do return "", "", fail("commit_not_published", "No tag of the app's rule points at the commit.")
		return "", "", fail("ref_not_found", "No tag on origin matches the app's rule.")
	}
	return "", "", fail("invalid_ref", "The release rule is not valid.")
}

// bridge_app_release_commit fetches the release rule and returns its newest commit, or `commit` if
// the rule contains it now. Unlike bridge_app_prepare_published it never accepts a commit only
// because it was prepared here before, so it needs the network. The result belongs to the caller.
bridge_app_release_commit :: proc(source: Bridge_App_Source, release: Bridge_App_Release, commit := "") -> (resolved: string, err: Bridge_App_Error) {
	w: Workspace
	w, resolved, _, err = release_open(source, release, commit)
	if err.code != "" do return
	defer workspace_close(&w)
	return strings.clone(resolved), {}
}

// bridge_app_release_look is bridge_app_release_commit that also reads the commit's manifest. It checks
// out and builds nothing, so the result has no path and cannot run.
bridge_app_release_look :: proc(source: Bridge_App_Source, release: Bridge_App_Release, commit := "") -> (code: Bridge_App_Code, err: Bridge_App_Error) {
	w, resolved, ref, open_err := release_open(source, release, commit)
	if open_err.code != "" do return {}, open_err
	defer workspace_close(&w)
	err = commit_manifest(&w, resolved, &code)
	if err.code != "" do return
	code.commit, code.ref = strings.clone(resolved), strings.clone(ref)
	return code, {}
}

// release_open opens the workspace, which the caller closes, with the rule's commit. Its texts are temp.
@(private = "file")
release_open :: proc(source: Bridge_App_Source, release: Bridge_App_Release, wanted: string) -> (w: Workspace, commit, ref: string, err: Bridge_App_Error) {
	if !bridge_app_ref_valid(release.ref, pattern = release.kind == .Tag) do return {}, "", "", fail("invalid_ref", "The release branch or tag is not valid.")
	if wanted != "" && !bridge_app_commit_valid(wanted) do return {}, "", "", fail("invalid_commit", "The commit must be a full commit id.")
	w, err = source_open(source)
	if err.code != "" do return
	err = fetch_release(&w, release)
	if err.code == "" do commit, ref, err = published_commit(&w, release, wanted)
	if err.code != "" do workspace_close(&w)
	return
}

// bridge_app_prepare_published fetches and checks out published code. With `commit` empty it
// takes the newest commit of the release rule. A given commit must belong to the rule, or have
// been prepared here as published code before (so it starts offline, and a moved tag or
// rewritten branch does not take it away).
bridge_app_prepare_published :: proc(source: Bridge_App_Source, release: Bridge_App_Release, commit := "") -> (code: Bridge_App_Code, err: Bridge_App_Error) {
	if !bridge_app_ref_valid(release.ref, pattern = release.kind == .Tag) do return {}, fail("invalid_ref", "The release branch or tag is not valid.")
	if commit != "" && !bridge_app_commit_valid(commit) do return {}, fail("invalid_commit", "The commit must be a full commit id.")
	w, open_err := source_open(source)
	if open_err.code != "" do return {}, open_err
	defer workspace_close(&w)

	if commit != "" && is_ready(&w, "code", commit) do return checkout(&w, "code", commit, "")
	err = fetch_release(&w, release)
	if err.code != "" do return
	wanted, ref: string
	wanted, ref, err = published_commit(&w, release, commit)
	if err.code != "" do return
	return checkout(&w, "code", wanted, ref)
}

// bridge_app_open_published returns published code that is already prepared here. It takes no lock,
// writes nothing and needs no network, so a start never waits for a fetch or a build.
bridge_app_open_published :: proc(source: Bridge_App_Source, commit: string) -> (code: Bridge_App_Code, err: Bridge_App_Error) {
	if !bridge_app_id_valid(source.app_id) || !bridge_app_project_path_valid(source.data_dir) || !bridge_app_manifest_path_valid(source.manifest_path) || !bridge_app_commit_valid(commit) {
		return {}, fail("not_prepared", "The code is not prepared on this bridge.")
	}
	w := Workspace{root = bridge_app_join(strings.trim_right(source.data_dir, "/"), "/apps/", source.app_id), manifest = source.manifest_path}
	w.repo = bridge_app_join(w.root, "/repo.git")
	if !is_ready(&w, "code", commit) do return {}, fail("not_prepared", "The code is not prepared on this bridge.")
	err = commit_manifest(&w, commit, &code)
	if err.code != "" do return
	code.area, code.name, code.commit = "code", strings.clone(commit), strings.clone(commit)
	code.path = strings.clone(bridge_app_join(w.root, "/code/", commit))
	return code, {}
}

// bridge_app_built reports whether bridge_app_build has nothing left to do for this process.
bridge_app_built :: proc(data_dir, app_id: string, code: ^Bridge_App_Code, process: ^app_manifest.Process) -> bool {
	if process.build == "" do return true
	w := Workspace{root = bridge_app_join(strings.trim_right(data_dir, "/"), "/apps/", app_id)}
	return build_done(&w, code, process)
}

@(private = "file")
build_marker :: proc(w: ^Workspace, code: ^Bridge_App_Code, process: ^app_manifest.Process) -> (path, identity: string) {
	return bridge_app_join(state_dir(w, code.area, code.name), "/build-", process.name), bridge_app_join(code.manifest_hash, "\n", process.build)
}

@(private = "file")
build_done :: proc(w: ^Workspace, code: ^Bridge_App_Code, process: ^app_manifest.Process) -> bool {
	path, identity := build_marker(w, code, process)
	existing, err := os.read_entire_file(path, context.temp_allocator)
	return err == nil && string(existing) == identity
}

// ── Dev code ────────────────────────────────────────────────────────────────

// bridge_app_prepare_dev checks out a branch, tag or commit of the owner's local checkout. The
// checkout is read through upload-pack and never changed.
bridge_app_prepare_dev :: proc(source: Bridge_App_Source, ref: string) -> (code: Bridge_App_Code, err: Bridge_App_Error) {
	if !bridge_app_ref_valid(ref) do return {}, fail("invalid_ref", "The branch, tag or commit is not valid.")
	w, open_err := source_open(source)
	if open_err.code != "" do return {}, open_err
	defer workspace_close(&w)

	found := bridge_app_git(w.project, {"rev-parse", "--verify", "--quiet", "--end-of-options", bridge_app_join(ref, "^{commit}")})
	commit := strings.trim_space(found.output)
	if !bridge_app_git_ok(found) || !bridge_app_commit_valid(commit) do return {}, fail("ref_not_found", "The project has no such branch, tag or commit.")
	if !is_ready(&w, "dev", commit) {
		config := []Bridge_App_Git_Config{{"remote.app.url", w.project}}
		refspec := bridge_app_join("+", commit, ":refs/ninjy/dev/", commit)
		run := bridge_app_git(
			w.root,
			{bridge_app_join("--git-dir=", w.repo), "fetch", "--quiet", "--no-tags", "--no-write-fetch-head", "--no-recurse-submodules", "--end-of-options", "app", refspec},
			config, BRIDGE_APP_FETCH_TIMEOUT,
		)
		if !bridge_app_git_ok(run) do return {}, fail("fetch_failed", "The commit could not be read from the project.")
	}
	return checkout(&w, "dev", commit, "" if ref == commit else ref)
}

// bridge_app_prepare_working_tree copies the working tree: tracked and untracked files that are
// not ignored. The copy has no git directory.
bridge_app_prepare_working_tree :: proc(source: Bridge_App_Source) -> (code: Bridge_App_Code, err: Bridge_App_Error) {
	w, open_err := source_open(source)
	if open_err.code != "" do return {}, open_err
	defer workspace_close(&w)

	defer if err.code != "" do bridge_app_code_destroy(&code)
	head := bridge_app_git(w.project, {"rev-parse", "--verify", "--quiet", "HEAD^{commit}"})
	commit := strings.trim_space(head.output) if bridge_app_git_ok(head) else ""
	if commit != "" && !bridge_app_commit_valid(commit) do return code, fail("snapshot_failed", "The current commit could not be read.")

	// Looked at before and after copying: a change in between is then still reported.
	dirty_before, before_ok := working_tree_dirty(w.project)
	@(static) counter: int
	name := fmt.tprintf("%d-%d", time.to_unix_nanoseconds(time.now()), sync.atomic_add(&counter, 1))
	path := bridge_app_join(w.root, "/work/", name)
	done := false
	defer if !done do _ = discard(&w, "work", name)
	skipped, snapshot_err := bridge_app_snapshot(w.project, path)
	if snapshot_err != "" do return code, fail("snapshot_failed", snapshot_err)
	dirty_after, after_ok := working_tree_dirty(w.project)
	if !before_ok || !after_ok do return code, fail("snapshot_failed", "The working tree status could not be read.")

	manifest_file := bridge_app_join(path, "/", w.manifest)
	if !real_directory(bridge_app_join(path, "/.ninjy")) || !real_directory(bridge_app_join(path, "/.ninjy/apps")) {
		return code, fail("manifest_missing", "The working tree has no manifest file at that path.")
	}
	info, info_err := os.lstat(manifest_file, context.temp_allocator)
	if info_err != nil || info.type != .Regular do return code, fail("manifest_missing", "The working tree has no manifest file at that path.")
	if info.size > app_manifest.MANIFEST_MAX_BYTES do return code, fail("manifest_invalid", "The manifest is too large.")
	bytes, read_err := os.read_entire_file(manifest_file, context.temp_allocator)
	if read_err != nil do return code, fail("manifest_missing", "The manifest could not be read.")
	err = manifest_load(string(bytes), &code)
	if err.code != "" do return
	if !mark_ready(&w, "work", name) do return code, fail("storage_failed", "The snapshot could not be recorded.")
	done = true
	code.area, code.dirty, code.skipped_links = "work", dirty_before || dirty_after, skipped
	code.name, code.path, code.commit = strings.clone(name), strings.clone(path), strings.clone(commit)
	return code, {}
}

@(private = "file")
working_tree_dirty :: proc(project: string) -> (dirty, ok: bool) {
	run := bridge_app_git(project, {"status", "--porcelain", "-z", "--untracked-files=normal", "--ignore-submodules=none"})
	return len(run.output) > 0, bridge_app_git_ok(run)
}

// ── Build ───────────────────────────────────────────────────────────────────

// bridge_app_build runs the build command of one process or script in its prepared code, once: a build that
// succeeded is not repeated, one that failed is tried again on the next call.
bridge_app_build :: proc(data_dir, app_id: string, code: ^Bridge_App_Code, process_name: string, timeout := BRIDGE_APP_BUILD_TIMEOUT, output_limit := BRIDGE_APP_BUILD_OUTPUT_MAX) -> (err: Bridge_App_Error) {
	process := app_manifest.find_process(&code.manifest, process_name)
	if process == nil {
		if script := app_manifest.find_script(&code.manifest, process_name); script != nil do process = &script.command
	}
	if process == nil do return fail("unknown_process", "The manifest has no such process.")
	w, open_err := workspace_open(data_dir, app_id)
	if open_err.code != "" do return open_err
	defer workspace_close(&w)
	// The caller's code must be this app's own prepared directory.
	if !area_name_valid(code.area, code.name) || code.path != bridge_app_join(w.root, "/", code.area, "/", code.name) || !is_ready(&w, code.area, code.name) {
		return fail("not_prepared", "The code is not prepared on this bridge.")
	}
	if process.build == "" do return {}

	if build_done(&w, code, process) do return {}
	marker, identity := build_marker(&w, code, process)
	_ = os.remove(marker)

	run := bridge_app_exec(bridge_app_shell_argv(process.build), {
		cwd = code.path, env = bridge_app_env({bridge_app_join("TMPDIR=", w.root, "/tmp")}),
		timeout = timeout, output_limit = output_limit, tail = BRIDGE_APP_LOG_TAIL_BYTES,
	})
	switch run.end {
	case .Exited:
		if run.exit_code == 0 {
			if !bridge_retry_atomic_write(marker, transmute([]byte)identity) do return fail("storage_failed", "The finished build could not be recorded.")
			return {}
		}
		err = fail("build_failed", fmt.tprintf("The build of %s exited with code %d.", process.name, run.exit_code))
	case .Timed_Out: err = fail("build_timeout", fmt.tprintf("The build of %s took longer than %d seconds.", process.name, int(time.duration_seconds(timeout))))
	case .Output_Limit: err = fail("build_output_limit", fmt.tprintf("The build of %s printed more than %d bytes.", process.name, output_limit))
	case .Busy: err = fail("busy", "This bridge is running too many processes.")
	case .Not_Started: err = fail("build_not_started", fmt.tprintf("The build of %s could not be started.", process.name))
	}
	// Never start inside a UTF-8 sequence.
	tail := run.output
	for len(tail) > 0 && tail[0] & 0xc0 == 0x80 do tail = tail[1:]
	err.log_tail = strings.clone(tail)
	return err
}

// ── Prune ───────────────────────────────────────────────────────────────────

// Bridge_App_Keep lists what must stay. `code` holds at least the running and the previous
// commit; `recent` also keeps that many of the newest others. Dev checkouts and snapshots stay
// only when named.
Bridge_App_Keep :: struct {
	code:   []string,
	recent: int,
	dev:    []string,
	work:   []string,
}

@(private = "file")
area_name_valid :: proc(area, name: string) -> bool {
	switch area {
	case "code", "dev": return bridge_app_commit_valid(name)
	case "work":
		if len(name) == 0 || len(name) > 64 do return false
		for i in 0 ..< len(name) {
			switch name[i] {
			case '0' ..= '9', '-':
			case: return false
			}
		}
		return true
	}
	return false
}

// bridge_app_prune removes code that is not kept. One malformed entry refuses the whole call: a
// garbled list must not remove running code. Volumes live elsewhere and are never touched.
bridge_app_prune :: proc(data_dir, app_id: string, keep: Bridge_App_Keep) -> (removed: int, err: Bridge_App_Error) {
	if keep.recent < 0 do return 0, fail("invalid_keep", "The number of commits to keep is not valid.")
	areas := [?]struct {area: string, names: []string, recent: int}{{"code", keep.code, keep.recent}, {"dev", keep.dev, 0}, {"work", keep.work, 0}}
	for entry in areas {
		if len(entry.names) > BRIDGE_APP_KEEP_MAX do return 0, fail("invalid_keep", "Too many entries to keep.")
		for name in entry.names do if !area_name_valid(entry.area, name) do return 0, fail("invalid_keep", "An entry to keep is not valid.")
	}
	w, open_err := workspace_open(data_dir, app_id)
	if open_err.code != "" do return 0, open_err
	defer workspace_close(&w)

	Candidate :: struct {name: string, ms: i64}
	failed := false
	for entry in areas {
		infos, list_err := os.read_all_directory_by_path(bridge_app_join(w.root, "/", entry.area), context.temp_allocator)
		if list_err != nil do return removed, fail("storage_failed", "The app directory could not be read.")
		candidates := make([dynamic]Candidate, context.temp_allocator)
		for info in infos {
			// Anything this code did not create is left alone.
			if !area_name_valid(entry.area, info.name) || slice.contains(entry.names, info.name) do continue
			ms, _ := ready_time(&w, entry.area, info.name)
			append(&candidates, Candidate{info.name, ms})
		}
		slice.sort_by(candidates[:], proc(a, b: Candidate) -> bool {
			return a.ms > b.ms if a.ms != b.ms else a.name < b.name
		})
		for candidate, i in candidates {
			// An unfinished checkout (no ready time) is never worth keeping.
			if i < entry.recent && candidate.ms > 0 do continue
			if discard(&w, entry.area, candidate.name) {
				removed += 1
				if entry.area == "dev" do _ = repo_git(&w, "update-ref", "-d", "--end-of-options", bridge_app_join("refs/ninjy/dev/", candidate.name))
			} else {
				failed = true
			}
		}
	}
	// Leftovers of an earlier interrupted removal.
	if leftovers, list_err := os.read_all_directory_by_path(bridge_app_join(w.root, "/trash"), context.temp_allocator); list_err == nil {
		for info in leftovers do if info.type == .Directory do _ = os.remove_all(bridge_app_join(w.root, "/trash/", info.name))
	}
	if os.exists(bridge_app_join(w.repo, "/HEAD")) do _ = repo_git(&w, "worktree", "prune", "--expire=now")
	if failed do return removed, fail("prune_incomplete", "Some old code could not be removed.")
	return removed, {}
}
