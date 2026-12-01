package main

// Working-tree snapshots: a copy of the owner's checkout that nothing in it can reach out of.

import "core:os"
import "core:strings"

BRIDGE_APP_SNAPSHOT_MAX_FILES :: 100_000
BRIDGE_APP_SNAPSHOT_MAX_BYTES :: i64(4) * 1024 * 1024 * 1024

// bridge_app_snapshot copies tracked and untracked, not ignored files from `project` into the new
// directory `dest`. Symlinks are copied as links only when they stay inside the snapshot; others
// are left out and counted. Submodules, nested repositories and special files are left out.
// Returns a message on failure.
bridge_app_snapshot :: proc(project, dest: string, max_files := BRIDGE_APP_SNAPSHOT_MAX_FILES, max_bytes := BRIDGE_APP_SNAPSHOT_MAX_BYTES) -> (skipped_links: int, problem: string) {
	listed := bridge_app_git(project, {"ls-files", "-z", "--cached", "--others", "--exclude-standard"})
	if !bridge_app_git_ok(listed) do return 0, "The files of the working tree could not be listed."
	if os.make_directory(dest, {.Read_User, .Write_User, .Execute_User}) != nil do return 0, "The snapshot directory could not be created."

	files := 0
	left := max_bytes
	rest := listed.output
	for rel in strings.split_iterator(&rest, "\x00") {
		// A trailing slash is an untracked nested repository.
		if rel == "" || strings.has_suffix(rel, "/") do continue
		if !bridge_app_relative_path_valid(rel) do return 0, "The working tree has a file with an unsafe name."
		files += 1
		if files > max_files do return 0, "The working tree has too many files."
		// git can list a file below a directory that has since become a symlink.
		if !bridge_app_parents_are_directories(project, rel) do continue
		from := bridge_app_join(project, "/", rel)
		to := bridge_app_join(dest, "/", rel)
		info, info_err := os.lstat(from, context.temp_allocator)
		if info_err != nil do continue // deleted in the working tree
		#partial switch info.type {
		case .Regular:
			if !bridge_app_make_parents(dest, rel) do return 0, "A directory of the snapshot could not be created."
			if os.exists(to) do continue // an unmerged file is listed once per stage
			copied, ok := bridge_app_copy_file(from, to, .Execute_User in info.mode, left)
			if !ok do return 0, "A file could not be copied, or the working tree is too large."
			left -= copied
		case .Symlink:
			target, link_err := os.read_link(from, context.temp_allocator)
			if link_err != nil || !bridge_app_link_stays_inside(rel, target) {
				skipped_links += 1
				continue
			}
			if !bridge_app_make_parents(dest, rel) do return 0, "A directory of the snapshot could not be created."
			if existing, exist_err := os.lstat(to, context.temp_allocator); exist_err == nil && existing.type == .Symlink do continue
			if os.symlink(target, to) != nil do return 0, "A symlink could not be copied."
		}
	}
	return skipped_links, ""
}

// bridge_app_relative_path_valid: a relative path without empty, '.', '..' or .git parts.
bridge_app_relative_path_valid :: proc(rel: string) -> bool {
	if rel == "" || rel[0] == '/' || strings.index_byte(rel, 0) >= 0 do return false
	when ODIN_OS == .Windows {
		if strings.contains_any(rel, "\\:") do return false
	}
	rest := rel
	for part in strings.split_iterator(&rest, "/") {
		if part == "" || part == "." || part == ".." || strings.equal_fold(part, ".git") do return false
	}
	return true
}

// bridge_app_link_stays_inside accepts a link target made of leading ".." parts, no more than the
// link's own depth, followed by plain names.
//
// That shape is enough to stay inside however links are chained: the directory holding a link is
// a real directory of the snapshot, so its leading ".." parts cannot climb past the root, and
// every later name is a file, a directory or another link that also stays inside. A ".." after a
// name is refused, because it would be applied to wherever that name leads.
bridge_app_link_stays_inside :: proc(rel, target: string) -> bool {
	if target == "" || target[0] == '/' || strings.index_byte(target, 0) >= 0 do return false
	when ODIN_OS == .Windows {
		if strings.contains_any(target, "\\:") do return false
	}
	depth := strings.count(rel, "/")
	named := false
	rest := target
	for part in strings.split_iterator(&rest, "/") {
		switch part {
		case "", ".":
		case "..":
			if named do return false
			depth -= 1
			if depth < 0 do return false
		case: named = true
		}
	}
	return true
}

// bridge_app_parents_are_directories: every directory above `rel` is a real one, not a link.
bridge_app_parents_are_directories :: proc(root, rel: string) -> bool {
	for i in 0 ..< len(rel) {
		if rel[i] != '/' do continue
		info, err := os.lstat(bridge_app_join(root, "/", rel[:i]), context.temp_allocator)
		if err != nil || info.type != .Directory do return false
	}
	return true
}

bridge_app_make_parents :: proc(root, rel: string) -> bool {
	for i in 0 ..< len(rel) {
		if rel[i] != '/' do continue
		path := bridge_app_join(root, "/", rel[:i])
		info, err := os.lstat(path, context.temp_allocator)
		if err == nil {
			if info.type != .Directory do return false
			continue
		}
		if os.make_directory(path, {.Read_User, .Write_User, .Execute_User}) != nil do return false
	}
	return true
}

// bridge_app_copy_file copies at most `limit` bytes into a file that must not exist yet.
bridge_app_copy_file :: proc(from, to: string, executable: bool, limit: i64) -> (copied: i64, ok: bool) {
	input, open_err := os.open(from)
	if open_err != nil do return 0, false
	defer os.close(input)
	mode := os.Permissions{.Read_User, .Write_User}
	if executable do mode += {.Execute_User}
	output, create_err := os.open(to, {.Write, .Create, .Excl}, mode)
	if create_err != nil do return 0, false
	defer os.close(output)
	buf: [64 * 1024]byte
	for {
		n, read_err := os.read(input, buf[:])
		if n > 0 {
			copied += i64(n)
			if copied > limit do return copied, false
			written, write_err := os.write(output, buf[:n])
			if write_err != nil || written != n do return copied, false
		}
		if read_err == .EOF || (read_err == nil && n == 0) do return copied, true
		if read_err != nil do return copied, false
	}
}
