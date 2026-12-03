package main

import "core:os"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import "core:path/filepath"
import domain "odin_test:hub/domain"
import platform "odin_test:hub/platform"

WD_FETCH_DEFAULT_MS :: 300_000
WD_INVENTORY_POLL_MS :: 30_000
WD_DEBOUNCE_MS :: 2_000

WD_Fetch :: struct {
	next, fetched_at, attempts: i64,
	failed: bool,
	users: int,
}

wd_fetch_tick :: proc(f: ^WD_Fetch, g: WD_Git, path: string, now, utc_ms, interval: i64) -> bool {
	if now<f.next do return false
	f.next=now+interval
	f.attempts+=1
	_, status := wd_git_call(g,path,{"fetch","--no-recurse-submodules","--no-auto-gc","origin"},30*time.Second)
	f.failed=status!=0
	if !f.failed do f.fetched_at=utc_ms
	return true
}

WD_Debounce :: struct { due, checked: i64 }
wd_changed :: proc(d: ^WD_Debounce, now: i64) {
	if d.due==0 do d.due=max(now+WD_DEBOUNCE_MS,d.checked+WD_DEBOUNCE_MS)
}
wd_take_change :: proc(d: ^WD_Debounce, now: i64) -> bool {
	if d.due==0 || now<d.due do return false
	d.due=0
	d.checked=now
	return true
}

WD_Tracked :: struct {
	key: WD_Key,
	base, head, bucket: string,
	manual, needs_scan, push_rejected: bool,
	seen: i64,
	observation: domain.Work_Observation,
	diagnostic: WD_Diagnostic,
}

WD_Directory :: struct {
	id,path,destination,kind:string,
	seen: i64,
	refs: map[WD_Key]^WD_Tracked,
	reporter: WD_Reporter,
	identity: domain.Work_Repo_Identity,
	tip: domain.Work_Origin_Tip,
	fetch: ^WD_Fetch,
	last_fetch, last_fetch_attempt: i64,
	orphans: []WD_Orphan,
	debounce: WD_Debounce,
	watch: WD_Watch,
	needs_scan, all_refs, scan_orphans, rebuild_watch, report_dirty: bool,
	fallback_after: i64,
}

WD_Engine :: struct {
	git: WD_Git,
	cache: WD_Cache,
	post: WD_Post,
	inventory: WD_Inventory_Page,
	user: rawptr,
	dirs: map[string]^WD_Directory,
	fetches: map[string]^WD_Fetch,
	revision, sequence, poll_at, fetch_ms: i64,
	poll_failures: uint,
	push_sequence: u64,
}

wd_orphans_clear :: proc(d: ^WD_Directory) {
	for o in d.orphans {
		delete(o.tree.path); delete(o.tree.branch); delete(o.tree.sha); delete(o.possible_task)
	}
	delete(d.orphans)
	d.orphans=nil
}

wd_reset_identity :: proc(d: ^WD_Directory) {
	delete(d.identity.remote_url_norm); delete(d.identity.root_sha); delete(d.identity.provider)
	delete(d.tip.sha); delete(d.tip.fetched_at)
	d.tip={}
	d.identity={}
	d.last_fetch,d.last_fetch_attempt=0,0
}

wd_forget_ref :: proc(d: ^WD_Directory, r: ^WD_Tracked) {
	delete_key(&d.refs,r.key)
	wd_report_forget(&d.reporter,r.key)
	wd_delete_observation(r.observation)
	delete(r.key.task_id); delete(r.key.branch)
	delete(r.base); delete(r.head); delete(r.bucket)
	free(r)
}

wd_release_fetch :: proc(e: ^WD_Engine, d: ^WD_Directory) {
	if d.fetch==nil do return
	d.fetch.users-=1
	if d.fetch.users==0 {
		for path, f in e.fetches {
			if f==d.fetch {
				delete_key(&e.fetches,path)
				delete(path)
				break
			}
		}
		free(d.fetch)
	}
	d.fetch=nil
}

wd_forget_directory :: proc(e: ^WD_Engine, d: ^WD_Directory) {
	delete_key(&e.dirs,d.id)
	for _, r in d.refs do wd_forget_ref(d,r)
	delete(d.refs)
	wd_watch_close(&d.watch)
	wd_orphans_clear(d)
	wd_report_destroy(&d.reporter)
	wd_reset_identity(d)
	wd_release_fetch(e,d)
	delete(d.id); delete(d.path); delete(d.destination); delete(d.kind)
	free(d)
}

wd_engine_destroy :: proc(e: ^WD_Engine) {
	for _, d in e.dirs do wd_forget_directory(e,d)
	delete(e.dirs)
	delete(e.fetches)
	wd_cache_close(&e.cache)
}

wd_string_update :: proc(s: ^string, value: string) {
	if s^==value do return
	next := strings.clone(value)
	delete(s^)
	s^=next
}

wd_inventory_apply :: proc(e: ^WD_Engine, items: []domain.Work_Inventory_Item, full: bool) {
	e.sequence+=1
	for item in items {
		d := e.dirs[item.directory_id]
		if item.task_id=="" {
			if item.removed {
				wd_cache_prune(e.cache,item.directory_id,nil)
				if d!=nil do wd_forget_directory(e,d)
				continue
			}
			if !filepath.is_abs(item.path) {
				if d!=nil do wd_forget_directory(e,d)
				continue
			}
			if d==nil {
				d=new(WD_Directory)
				d.refs=make(map[WD_Key]^WD_Tracked)
				d.id=strings.clone(item.directory_id)
				e.dirs[d.id]=d
			}
			// A directory identity is local to the currently assigned path, but
			// a return to the same path can revive its retained refs.
			if d.path!=item.path || d.kind!=item.vcs_kind || (item.destination_ref!="" && d.destination!=item.destination_ref) {
				if d.path!=item.path {
					wd_release_fetch(e,d)
					f := e.fetches[item.path]
					if f==nil {
						f=new(WD_Fetch)
						e.fetches[strings.clone(item.path)]=f
					}
					f.users+=1
					d.fetch=f
				}
				wd_reset_identity(d)
				for _, r in d.refs {
					wd_delete_observation(r.observation)
					r.observation={}
					r.diagnostic={}
					wd_string_update(&r.bucket,"")
				}
				wd_report_destroy(&d.reporter)
				d.reporter.want_full=true
				wd_watch_close(&d.watch)
				wd_string_update(&d.path,item.path)
				wd_string_update(&d.destination,item.destination_ref)
				wd_string_update(&d.kind,item.vcs_kind)
				d.needs_scan,d.all_refs,d.rebuild_watch=true,true,true
			}
			d.seen=e.sequence
			continue
		}
		if d==nil do continue
		key := WD_Key{item.task_id,item.branch}
		r := d.refs[key]
		if item.removed {
			if r!=nil {
				wd_forget_ref(d,r)
				d.needs_scan,d.scan_orphans=true,true
			}
			continue
		}
		if r==nil {
			r=new(WD_Tracked)
			r.key={strings.clone(item.task_id),strings.clone(item.branch)}
			d.refs[r.key]=r
			r.needs_scan=true
		}
		if r.base!=item.base_sha || r.manual!=item.manual do r.needs_scan=true
		wd_string_update(&r.base,item.base_sha)
		wd_string_update(&r.head,item.head_sha)
		wd_string_update(&r.bucket,item.bucket)
		r.manual,r.seen=item.manual,e.sequence
		d.needs_scan=d.needs_scan || r.needs_scan
	}
	if !full do return
	for _, d in e.dirs {
		if d.seen!=e.sequence { wd_forget_directory(e,d); continue }
		for _, r in d.refs {
			if r.seen!=e.sequence do wd_forget_ref(d,r)
		}
		d.needs_scan,d.all_refs,d.reporter.want_full=true,true,true
	}
	wd_cache_prune_disconnected(e.cache,e.dirs)
}

// Complete a paginated response before advancing the watermark. Directory
// records precede ref records on the bridge even when their revisions differ.
wd_inventory_load :: proc(e: ^WD_Engine, full: bool) -> bool {
	since := -1 if full else e.revision
	items := make([dynamic]domain.Work_Inventory_Item,context.temp_allocator)
	dirs := make([dynamic]domain.Work_Inventory_Item,context.temp_allocator)
	cursor := ""
	revision := i64(-1)
	for {
		page, ok := e.inventory(e.user,since,cursor)
		if !ok || (revision>=0 && revision!=page.inventory_revision) || page.inventory_revision<max(0,since) do return false
		revision=page.inventory_revision
		for item in page.items {
			if item.task_id=="" do append(&dirs,item)
			else do append(&items,item)
		}
		if page.next_cursor=="" do break
		if cursor==page.next_cursor || len(page.items)==0 do return false
		cursor=page.next_cursor
	}
	append(&dirs,..items[:])
	wd_inventory_apply(e,dirs[:],full)
	e.revision=revision
	return true
}

wd_read_directory_state :: proc(e: ^WD_Engine, d: ^WD_Directory, now: i64) {
	repo, ok := wd_read_repo(e.git,d.path,d.destination,d.kind,d.identity)
	if ok {
		wd_string_update(&d.identity.remote_url_norm,repo.identity.remote_url_norm)
		wd_string_update(&d.identity.root_sha,repo.identity.root_sha)
		wd_string_update(&d.identity.provider,repo.identity.provider)
		if d.destination=="" do wd_string_update(&d.destination,repo.destination)
		if d.fetch!=nil && d.fetch.fetched_at>d.last_fetch {
			d.last_fetch=d.fetch.fetched_at
			if repo.remote_sha!="" && d.identity.remote_url_norm!="" {
				wd_string_update(&d.tip.sha,repo.remote_sha)
				stamp := platform.format_rfc3339_utc(time.unix(d.last_fetch/1000,0))
				wd_string_update(&d.tip.fetched_at,stamp)
			}
		}
		if d.rebuild_watch {
			wd_watch_reset(&d.watch,&repo)
			d.rebuild_watch=false
		}
	}
	for _, r in d.refs {
		if !d.all_refs && !r.needs_scan do continue
		r.needs_scan=false
		if r.bucket=="landed" || r.observation.bucket=="landed" do continue
		item := domain.Work_Inventory_Item{directory_id=d.id,task_id=r.key.task_id,branch=r.key.branch,base_sha=r.base}
		row := domain.Work_Observation{task_id=item.task_id,branch=item.branch,base_sha=item.base_sha,bucket="unknown"}
		diag: WD_Diagnostic
		if ok do row,diag=wd_scan_ref(e.git,e.cache,&repo,item,r.push_rejected,d.fetch!=nil && d.fetch.failed)
		if row!=r.observation {
			next := wd_clone_observation(row)
			wd_delete_observation(r.observation)
			r.observation=next
			d.report_dirty=true
		}
		r.diagnostic=diag
	}
	if ok && (d.all_refs || d.scan_orphans) {
		claimed := make(map[string]bool,context.temp_allocator)
		slots := make(map[string]bool,context.temp_allocator)
		for key, r in d.refs {
			ref := strings.concatenate({"refs/heads/",strings.trim_prefix(key.branch,"refs/heads/")},context.temp_allocator)
			claimed[ref]=true
			if r.bucket!="landed" && r.observation.bucket!="landed" && ref in repo.refs {
				for role in ([]string{"dest","local","base"}) do slots[wd_ref_slot(d.id,ref,role)]=true
			}
		}
		orphans := wd_scan_orphans(e.git,e.cache,d.id,&repo,claimed,&slots)
		wd_orphans_clear(d)
		d.orphans=make([]WD_Orphan,len(orphans))
		for orphan, i in orphans {
			d.orphans[i]=orphan
			d.orphans[i].tree.path=strings.clone(orphan.tree.path)
			d.orphans[i].tree.branch=strings.clone(orphan.tree.branch)
			d.orphans[i].tree.sha=strings.clone(orphan.tree.sha)
			d.orphans[i].possible_task=strings.clone(orphan.possible_task)
		}
		wd_cache_prune(e.cache,d.id,slots)
	}
	d.needs_scan,d.all_refs,d.scan_orphans=false,false,false
	d.debounce.checked=now
}

wd_engine_tick :: proc(e: ^WD_Engine, now, utc_ms: i64) {
	push_sequence := sync.atomic_load(&bridge_wd_push_sequence)
	for _, d in e.dirs {
		if push_sequence!=e.push_sequence do wd_changed(&d.debounce,now)
		if d.fetch!=nil && d.identity.provider=="git" && d.identity.remote_url_norm!="" {
			_ = wd_fetch_tick(d.fetch,e.git,d.path,now,utc_ms,e.fetch_ms)
			if d.fetch.attempts!=d.last_fetch_attempt {
				d.last_fetch_attempt=d.fetch.attempts
				d.needs_scan,d.all_refs=true,true
			}
		}
		changed, rebuild := wd_watch_poll(&d.watch)
		if changed do wd_changed(&d.debounce,now)
		d.rebuild_watch=d.rebuild_watch || rebuild
		if wd_take_change(&d.debounce,now) { d.needs_scan=true; d.all_refs=true }
		if wd_watch_fallback(d.watch) && now>=d.fallback_after {
			d.fallback_after=now+WD_INVENTORY_POLL_MS
			d.needs_scan,d.all_refs,d.rebuild_watch=true,true,true
		}
		if d.needs_scan do wd_read_directory_state(e,d,now)
		if d.identity.provider=="" || d.destination=="" do continue
		if d.reporter.last_attempt!=0 && now-d.reporter.last_attempt<WD_REPORT_INTERVAL_MS do continue
		heartbeat := d.reporter.last_ack==0 || now-d.reporter.last_ack>=WD_REPORT_HEARTBEAT_MS
		if !(heartbeat || d.report_dirty || d.reporter.want_full || d.reporter.pending.kind!="") do continue
		rows := make([dynamic]domain.Work_Observation,context.temp_allocator)
		for _, r in d.refs {
			if r.observation.task_id!="" do append(&rows,r.observation)
		}
		report := domain.Work_Report{version=1,directory_id=d.id,destination_ref=d.destination,repo=d.identity}
		if d.tip.sha!="" do report.origin_tip=d.tip
		retry := d.reporter.pending.kind!=""
		_ = wd_report_tick(&d.reporter,report,rows[:],now,e.post,e.user)
		// A successful retry may acknowledge an older batch than these rows.
		if !retry do d.report_dirty=false
	}
	e.push_sequence=push_sequence
}

bridge_wd_generation: u64
bridge_wd_running: bool

bridge_work_delivery_connected :: proc() {
	_ = sync.atomic_add(&bridge_wd_generation,1)
	if !sync.atomic_exchange(&bridge_wd_running,true) do thread.run(bridge_work_delivery_worker)
}

bridge_work_delivery_worker :: proc() {
	defer sync.atomic_store(&bridge_wd_running,false)
	e := WD_Engine{git={run=wd_git_process},post=wd_report_http,inventory=wd_inventory_http,fetch_ms=WD_FETCH_DEFAULT_MS}
	defer wd_engine_destroy(&e)
	cache_dir, found := bridge_vault_bridge_dir(bridge_config.daemon_id)
	defer delete(cache_dir)
	if found {
		path, err := filepath.join({cache_dir,"work-delivery-v1.sqlite"},context.temp_allocator)
		if err==nil && os.is_dir(cache_dir) do e.cache=wd_cache_open(path)
	}
	if e.cache.db==nil do e.cache=wd_cache_open(":memory:")
	if override, valid := strconv.parse_i64(os.get_env("HEIMDALL_WORK_DELIVERY_FETCH_SECONDS",context.temp_allocator)); valid && override>=30 && override<=86400 {
		e.fetch_ms=override*1000
	}
	version, status := e.git.run(e.git.user,{"git","version"},3*time.Second,"")
	e.git.degraded=status!=0 || !wd_git_supports_merge_tree(version)
	e.git.single_merge=!e.git.degraded && !wd_git_at_least(version,2,39)
	generation, observed_generation := u64(0),u64(0)
	e.dirs=make(map[string]^WD_Directory)
	e.fetches=make(map[string]^WD_Fetch)
	for !sync.atomic_load(&bridge_hub_traffic_stopped) {
		wanted := sync.atomic_load(&bridge_wd_generation)
		if wanted!=observed_generation { observed_generation=wanted; e.poll_at=0; e.poll_failures=0 }
		now := time.tick_now()._nsec / i64(time.Millisecond)
		if sync.atomic_load(&bridge_hub_runtime_up) {
			full := generation!=wanted
			if now>=e.poll_at {
				if wd_inventory_load(&e,full) {
					generation=wanted
					e.poll_failures=0
					e.poll_at=now+WD_INVENTORY_POLL_MS
				} else {
					e.poll_at=now+min(WD_INVENTORY_POLL_MS,i64(WD_REPORT_INTERVAL_MS)<<e.poll_failures)
					e.poll_failures=min(e.poll_failures+1,4)
				}
			}
			if generation==wanted {
				wd_engine_tick(&e,now,bridge_now_unix_ms())
			}
		} else {
			e.poll_at=0
		}
		free_all(context.temp_allocator)
		time.sleep(200*time.Millisecond)
	}
}
