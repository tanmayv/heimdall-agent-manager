package main

import "core:encoding/json"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:time"
import domain "odin_test:hub/domain"
import platform "odin_test:hub/platform"

WD_Details_Cache :: struct {
	mutex: sync.Mutex,
	dirs: map[string]^WD_Details_Directory,
}

WD_Details_Directory :: struct {
	id, path, orphan_stamp: string,
	unsupported: bool,
	tasks: map[string][dynamic]domain.Work_Detail_Ref,
	orphans: [dynamic]domain.Work_Detail_Orphan,
}

WD_Details_Command :: struct {
	command_id, root, directory_id, task_id: string,
	orphans: bool,
}

bridge_wd_details: WD_Details_Cache

wd_detail_stamp :: proc(ms: i64) -> string {
	return platform.format_rfc3339_utc(time.unix(ms/1000,0)) if ms>0 else ""
}

wd_details_release :: proc(d: ^WD_Details_Directory) {
	if d==nil do return
	for key, rows in d.tasks {
		for r in rows {
			delete(r.branch)
			delete(r.head_sha)
			if stamp, ok := r.as_of.?; ok do delete(stamp)
		}
		delete(rows)
		delete(key)
	}
	delete(d.tasks)
	for o in d.orphans {
		delete(o.name)
		delete(o.head_sha)
		if path, ok := o.path.?; ok do delete(path)
	}
	delete(d.orphans)
	delete(d.orphan_stamp)
	delete(d.path)
	delete(d.id)
	free(d)
}

wd_details_swap :: proc(cache: ^WD_Details_Cache, id: string, next: ^WD_Details_Directory) {
	if cache==nil do return
	sync.mutex_lock(&cache.mutex)
	old := cache.dirs[id]
	delete_key(&cache.dirs,id)
	if next!=nil do cache.dirs[next.id]=next
	sync.mutex_unlock(&cache.mutex)
	wd_details_release(old)
}

wd_details_publish :: proc(cache: ^WD_Details_Cache, d: ^WD_Directory) {
	if cache==nil do return
	next := new(WD_Details_Directory)
	next.id=strings.clone(d.id)
	next.path=strings.clone(d.path)
	next.unsupported=d.identity.provider=="jj" || d.kind=="jj"
	next.orphan_stamp=strings.clone(wd_detail_stamp(d.orphan_detail_at))
	// Pick the first 50 branches in the same byte order as the Hub index.
	// Building the view is a scanner operation, never a command-path scan.
	groups := make(map[string][dynamic]^WD_Tracked,context.temp_allocator)
	for key, r in d.refs {
		if r.detail_at==0 do continue
		rows := groups[key.task_id]
		if len(rows)==domain.WORK_DETAILS_REF_LIMIT {
			max_idx := 0
			for existing, i in rows {
				if existing.key.branch>rows[max_idx].key.branch do max_idx=i
			}
			if rows[max_idx].key.branch>key.branch do rows[max_idx]=r
		} else {
			if cap(rows)==0 do rows=make([dynamic]^WD_Tracked,context.temp_allocator)
			append(&rows,r)
			groups[key.task_id]=rows
		}
	}
	for task, rows in groups {
		slice.sort_by(rows[:],proc(a,b:^WD_Tracked)->bool { return a.key.branch<b.key.branch })
		out := make([dynamic]domain.Work_Detail_Ref,0,len(rows))
		for r in rows {
			diag := r.diagnostic
			row := domain.Work_Detail_Ref{
				branch=strings.clone(r.key.branch),head_sha=strings.clone(r.observation.head_sha),
				diffstat=diag.diffstat,as_of=strings.clone(wd_detail_stamp(r.detail_at)),
			}
			if diag.counts_known {
				row.ahead,row.behind=diag.ahead,diag.behind
				row.landed_evidence="none"
				if diag.evidence==.ancestor do row.landed_evidence="ancestor"
				if diag.evidence==.tree || diag.evidence==.patch do row.landed_evidence="content"
			}
			if diag.dirty_known do row.dirty_files=diag.dirty
			append(&out,row)
		}
		next.tasks[strings.clone(task)]=out
	}
	orphans := make([dynamic]domain.Work_Detail_Orphan)
	wire_size := 512
	for o in d.orphans {
		if len(orphans)==domain.WORK_DETAILS_ORPHAN_LIMIT do break
		branch := strings.trim_prefix(o.tree.branch,"refs/heads/")
		name := branch if branch!="" else filepath.base(o.tree.path)
		if name=="" || len(name)>255 || len(o.tree.path)>4096 do continue
		// Leave room for the fixed fields and worst-case JSON escapes.
		row_bytes := 512+6*(len(name)+len(o.tree.path))
		if wire_size+row_bytes>BRIDGE_DISPATCH_COMMAND_BYTES_LIMIT do continue
		wire_size+=row_bytes
		row := domain.Work_Detail_Orphan{
			kind="branch",name=strings.clone(name),head_sha=strings.clone(o.tree.sha),
			ahead=o.diag.ahead,as_of=next.orphan_stamp,
		}
		if o.tree.path!="" {
			row.kind="worktree"
			row.path=strings.clone(o.tree.path)
		}
		append(&orphans,row)
	}
	// The dynamic backing storage is owned by the snapshot.
	next.orphans=orphans
	wd_details_swap(cache,d.id,next)
}

wd_details_reply :: proc(cache: ^WD_Details_Cache, cmd: WD_Details_Command) -> string {
	reply := domain.Work_Detail_Cache_Reply{
		type="vcs_delivery_details_result",command_id=cmd.command_id,
		status="unavailable",unavailable_reason="not_cached",
	}
	sync.mutex_lock(&cache.mutex)
	defer sync.mutex_unlock(&cache.mutex)
	d := cache.dirs[cmd.directory_id]
	if d!=nil && d.path==cmd.root {
		if d.unsupported {
			reply.unavailable_reason="unsupported_vcs"
		} else if cmd.orphans {
			if d.orphan_stamp!="" {
				reply.status,reply.unavailable_reason,reply.as_of="ok",nil,d.orphan_stamp
				reply.orphans=d.orphans[:]
			}
		} else if rows := d.tasks[cmd.task_id]; len(rows)>0 {
			stamp := ""
			for row in rows do if seen, ok := row.as_of.?; ok && seen>stamp do stamp=seen
			reply.status,reply.unavailable_reason,reply.as_of="ok",nil,stamp
			reply.refs=rows[:]
		} else if d.orphan_stamp!="" {
			reply.as_of=d.orphan_stamp
		}
	}
	body,_ := json.marshal(reply,allocator=context.temp_allocator)
	return string(body)
}
