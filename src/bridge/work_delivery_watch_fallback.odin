package main

import "core:hash"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:time"

when ODIN_OS != .Linux {
	// A bounded metadata watcher for platforms without inotify. It wakes Git
	// only when a watched path changes. If the budget is exhausted, the engine
	// also reconciles periodically so changes beyond the cap aren't lost.
	WD_Watch :: struct {
		trees: [dynamic]string,
		git_dir: string,
		fingerprint: u64,
		last_poll: i64,
		incomplete: bool,
	}
	wd_watch_close :: proc(w: ^WD_Watch) {
		for path in w.trees do delete(path)
		delete(w.trees)
		delete(w.git_dir)
		w^={}
	}
	wd_watch_reset :: proc(w: ^WD_Watch, repo: ^WD_Repo) {
		wd_watch_close(w)
		for _, tree in repo.trees do append(&w.trees,strings.clone(tree.path))
		for tree in repo.detached do append(&w.trees,strings.clone(tree.path))
		w.git_dir=strings.clone(repo.git_common)
		w.fingerprint,w.incomplete=wd_watch_fingerprint(w)
	}
	wd_watch_fingerprint :: proc(w: ^WD_Watch) -> (fingerprint: u64, incomplete: bool) {
		Item :: struct { path: string, git_meta: bool, recurse: bool }
		pending := make([dynamic]Item,context.temp_allocator)
		for path in w.trees do append(&pending,Item{path,false,true})
		if w.git_dir!="" do append(&pending,Item{w.git_dir,true,false})
		budget := 8192
		for len(pending)>0 && budget>0 {
			item := pop(&pending)
			entries, err := os.read_directory_by_path(item.path,budget,context.temp_allocator)
			if err!=nil && len(entries)==0 { incomplete=true; continue }
			budget-=len(entries)
			for entry in entries {
				if item.git_meta && !item.recurse &&
					entry.name!="HEAD" && entry.name!="index" && entry.name!="packed-refs" &&
					entry.name!="refs" && entry.name!="worktrees" && entry.name!="config" && entry.name!="config.worktree" { continue }
				if !item.git_meta && (entry.name==".git" || entry.name==".heimdall") do continue
				path, join_err := filepath.join({item.path,entry.name},context.temp_allocator)
				if join_err!=nil do continue
				stamp := time.to_unix_nanoseconds(entry.modification_time)
				fingerprint ~= hash.fnv64a(transmute([]byte)path) * (u64(stamp) | 1) + u64(entry.size)
				if entry.type==.Directory do append(&pending,Item{path,item.git_meta,true})
			}
		}
		incomplete=incomplete || budget==0
		return
	}
	wd_watch_poll :: proc(w: ^WD_Watch) -> (changed, rebuild: bool) {
		now := time.tick_now()._nsec / i64(time.Millisecond)
		if now-w.last_poll<WD_DEBOUNCE_MS do return
		w.last_poll=now
		next, incomplete := wd_watch_fingerprint(w)
		changed=next!=w.fingerprint
		w.fingerprint,w.incomplete=next,incomplete
		// A worktree may have been added or moved. Refresh roots after status.
		return changed,changed
	}
	wd_watch_fallback :: proc(w: WD_Watch) -> bool { return w.incomplete || len(w.trees)==0 }
}
