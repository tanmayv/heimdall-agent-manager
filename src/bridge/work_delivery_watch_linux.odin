package main

import "core:c"
import "core:os"
import "core:path/filepath"
import "core:strings"

foreign import wd_inotify "system:c"

@(default_calling_convention="c")
foreign wd_inotify {
	@(link_name="inotify_init1")
	wd_inotify_init :: proc(flags: c.int) -> c.int ---
	@(link_name="inotify_add_watch")
	wd_inotify_add :: proc(fd: c.int, path: cstring, mask: u32) -> c.int ---
	@(link_name="read")
	wd_inotify_read :: proc(fd: c.int, out: rawptr, size: uintptr) -> int ---
	@(link_name="close")
	wd_inotify_close :: proc(fd: c.int) -> c.int ---
}

WD_Watch :: struct {
	fd: c.int,
	active, incomplete: bool,
	count: int,
}

wd_watch_close :: proc(w: ^WD_Watch) {
	if w.active do _=wd_inotify_close(w.fd)
	w^={}
}

wd_watch_reset :: proc(w: ^WD_Watch, repo: ^WD_Repo) {
	wd_watch_close(w)
	// Linux IN_NONBLOCK | IN_CLOEXEC.
	fd := wd_inotify_init(0x80800)
	if fd<0 { w.incomplete=true; return }
	w.fd,w.active=fd,true
	for _, tree in repo.trees do wd_watch_add_tree(w,tree.path,true)
	for tree in repo.detached do wd_watch_add_tree(w,tree.path,true)
	if repo.git_common!="" {
		wd_watch_add_one(w,repo.git_common)
		for child in ([]string{"refs","worktrees"}) {
			path, err := filepath.join({repo.git_common,child},context.temp_allocator)
			if err==nil && os.is_dir(path) do wd_watch_add_tree(w,path,false)
		}
	}
}

wd_watch_add_one :: proc(w: ^WD_Watch, path: string) -> bool {
	if w.count>=8192 { w.incomplete=true; return false }
	// Changes/create/move/delete, not access, and do not follow directory symlinks.
	if wd_inotify_add(w.fd,strings.clone_to_cstring(path,context.temp_allocator),0x03000fce)<0 {
		w.incomplete=true
		return false
	}
	w.count+=1
	return true
}

wd_watch_add_tree :: proc(w: ^WD_Watch, root: string, worktree: bool) {
	pending := make([dynamic]string,context.temp_allocator)
	append(&pending,root)
	for len(pending)>0 {
		path := pop(&pending)
		if !wd_watch_add_one(w,path) do continue
		entries, err := os.read_directory_by_path(path,-1,context.temp_allocator)
		if err!=nil { w.incomplete=true; continue }
		for entry in entries {
			if entry.type!=.Directory || (worktree && (entry.name==".git" || entry.name==".heimdall")) do continue
			next, join_err := filepath.join({path,entry.name},context.temp_allocator)
			if join_err==nil do append(&pending,next)
		}
	}
}

wd_watch_poll :: proc(w: ^WD_Watch) -> (changed, rebuild: bool) {
	if !w.active do return
	Event :: struct { wd: i32, mask, cookie, name_len: u32 }
	// Bounded drain so a busy worktree cannot starve the reporter.
	buffer: [64*1024]byte
	for _ in 0..<4 {
		n := wd_inotify_read(w.fd,&buffer,len(buffer))
		if n<=0 do break
		for offset:=0; offset+size_of(Event)<=n; {
			e := (^Event)(&buffer[offset])
			if e.mask & 0x4000 != 0 { changed=true; rebuild=true } // IN_Q_OVERFLOW
			if e.mask & 0x40000000 != 0 && e.mask & 0x3c0 != 0 do rebuild=true // directory topology
			if e.mask & 0x0fce != 0 do changed=true
			offset+=size_of(Event)+int(e.name_len)
		}
	}
	return
}

wd_watch_fallback :: proc(w: WD_Watch) -> bool { return !w.active || w.incomplete }
