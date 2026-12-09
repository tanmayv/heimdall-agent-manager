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
	base, head, bucket, creation_id, submitted_head: string,
	submitted_event_id: i64,
	inventory_revision: i64,
	manual, needs_scan, push_rejected: bool,
	seen, detail_at, detail_retry_at: i64,
	observation: domain.Work_Observation,
	diagnostic: WD_Diagnostic,
}

WD_Directory :: struct {
	id,path,destination,kind:string,
	seen, inventory_revision: i64,
	refs: map[WD_Key]^WD_Tracked,
	reporter: WD_Reporter,
	identity: domain.Work_Repo_Identity,
	tip: domain.Work_Origin_Tip,
	common: string,
	origin: [32]byte,
	source_known, origin_verified: bool,
	fetch: ^WD_Fetch,
	last_fetch, last_fetch_attempt: i64,
	orphans: []WD_Orphan,
	orphan_detail_at, orphan_retry_at, detail_retry_at: i64,
	debounce: WD_Debounce,
	watch: WD_Watch,
	needs_scan, all_refs, scan_orphans, rebuild_watch, report_dirty: bool,
	fallback_after, source_retry_after: i64,
}

WD_Engine :: struct {
	git: WD_Git,
	cache: WD_Cache,
	details: ^WD_Details_Cache,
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
	d.orphan_detail_at,d.orphan_retry_at=0,0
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
	delete(r.base); delete(r.head); delete(r.bucket); delete(r.creation_id); delete(r.submitted_head)
	free(r)
}

wd_release_fetch :: proc(e: ^WD_Engine, d: ^WD_Directory) {
	if f := d.fetch; f!=nil {
		delete_key(&f.members,d)
		d.fetch=nil
	}
	delete(d.common)
	d.common=""
}

wd_prune_fetches :: proc(e: ^WD_Engine, now: i64) {
	for common, f in e.fetches {
		if len(f.members)!=0 || now<f.next do continue
		delete_key(&e.fetches,common)
		delete(f.common)
		delete(f.default_branch)
		delete(f.default_sha)
		delete(f.members)
		wd_fetch_clear_evidence(f)
		free(f)
	}
}

wd_bind_fetch :: proc(e: ^WD_Engine, d: ^WD_Directory, common: string) {
	wd_release_fetch(e,d)
	d.common=strings.clone(common)
	f := e.fetches[common]
	if f==nil {
		f=new(WD_Fetch)
		f.common=strings.clone(common)
		f.members=make(map[^WD_Directory]bool)
		e.fetches[f.common]=f
	}
	f.members[d]=true
	d.fetch=f
}

wd_clear_delivery_observations :: proc(d: ^WD_Directory, new_identity := false) {
	for _, r in d.refs {
		wd_delete_observation(r.observation)
		r.observation={}
		r.diagnostic={}
		r.detail_at,r.detail_retry_at=0,0
		if new_identity {
			wd_string_update(&r.head,"")
			wd_string_update(&r.bucket,"")
		}
	}
	d.detail_retry_at=0
	last_attempt := d.reporter.last_attempt
	wd_report_destroy(&d.reporter)
	d.reporter.last_attempt=last_attempt
	d.reporter.want_full=true
	wd_orphans_clear(d)
	d.all_refs=true
}

wd_invalidate_source_observations :: proc(e: ^WD_Engine, d: ^WD_Directory, new_identity := true) {
	wd_details_swap(e.details,d.id,nil)
	wd_reset_identity(d)
	d.origin_verified=false
	wd_clear_delivery_observations(d,new_identity)
	wd_cache_prune(e.cache,d.id,nil)
	d.needs_scan=true
}

wd_forget_directory :: proc(e: ^WD_Engine, d: ^WD_Directory) {
	wd_details_swap(e.details,d.id,nil)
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
	wd_prune_fetches(e,max(i64))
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
			initial_binding := d==nil
			if initial_binding {
				d=new(WD_Directory)
				d.refs=make(map[WD_Key]^WD_Tracked)
				d.id=strings.clone(item.directory_id)
				e.dirs[d.id]=d
			}
			// An unseen move away and back can preserve the path string, but
			// not the binding revision. Never re-stamp those observations.
			if d.inventory_revision!=item.revision || d.path!=item.path || d.kind!=item.vcs_kind ||
			   (item.destination_ref!="" && d.destination!=item.destination_ref) {
				if d.path!=item.path {
					wd_release_fetch(e,d)
					d.source_known=false
				}
				if initial_binding do d.reporter.want_full=true
				else do wd_invalidate_source_observations(e,d)
				wd_watch_close(&d.watch)
				wd_string_update(&d.path,item.path)
				wd_string_update(&d.destination,item.destination_ref)
				wd_string_update(&d.kind,item.vcs_kind)
				d.needs_scan,d.all_refs,d.rebuild_watch=true,true,true
			}
			d.seen,d.inventory_revision=e.sequence,item.revision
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
		if item.creation_id!=r.creation_id || (item.creation_id!="" && item.revision!=r.inventory_revision) ||
			r.submitted_event_id!=item.submitted_event_id || r.submitted_head!=item.submitted_head_sha {
			// Reopen can reuse the same name and base. A retained ref can
			// also be re-announced after a remap. In either case the old
			// evidence must not be sent under the new watermark.
			wd_report_forget(&d.reporter,r.key)
			wd_delete_observation(r.observation)
			r.observation={}
			r.diagnostic={}
			r.push_rejected=false
			r.needs_scan=true
			wd_string_update(&r.creation_id,item.creation_id)
		}
		if r.base!=item.base_sha || r.manual!=item.manual do r.needs_scan=true
		r.submitted_event_id=item.submitted_event_id
		wd_string_update(&r.submitted_head,item.submitted_head_sha)
		wd_string_update(&r.base,item.base_sha)
		wd_string_update(&r.head,item.head_sha)
		wd_string_update(&r.bucket,item.bucket)
		r.manual,r.seen,r.inventory_revision=item.manual,e.sequence,item.revision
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

wd_retry_diffstat_at :: proc(retry: WD_Diffstat_Retry, now: i64) -> i64 {
	switch retry {
	case .budget: return now+WD_DEBOUNCE_MS
	case .transient: return now+WD_INVENTORY_POLL_MS
	case .none: return 0
	}
	return 0
}

wd_note_detail_retry :: proc(d: ^WD_Directory, retry_at: i64) {
	if retry_at!=0 && (d.detail_retry_at==0 || retry_at<d.detail_retry_at) do d.detail_retry_at=retry_at
}

// wd_directory_git_path is where Git runs for a directory. A linked worktree
// that was removed (typically after its task finished) leaves the shared
// clone behind: its refs, objects and pins still answer every delivery
// question, so the scan continues there instead of going silent.
wd_directory_git_path :: proc(d: ^WD_Directory) -> (string,string) {
	path, provider := wd_git_working_path(d.path,d.kind)
	if provider!="jj" && d.common!="" && !os.exists(path) && os.is_dir(d.common) do return d.common,provider
	return path,provider
}

wd_read_directory_state :: proc(e: ^WD_Engine, d: ^WD_Directory, now: i64, origin: WD_Origin, utc_ms: i64 = 0) {
	f := d.fetch
	use_remote := d.origin_verified && f!=nil
	branch, sha: string
	observed: map[string]string
	if use_remote do branch,sha,observed=f.default_branch,f.default_sha,f.observed
	// Path registration checks out the task branch. That HEAD is not evidence
	// of where the work integrates. Use the verified remote default, if any.
	path_scope := strings.has_prefix(d.id,domain.WORK_PATH_SCOPE_PREFIX)
	configured := "" if path_scope else d.destination
	git_path, _ := wd_directory_git_path(d)
	repo, ok := wd_read_repo(e.git,git_path,configured,d.kind,d.identity,d.common,origin,use_remote,branch,sha,observed,allow_head_fallback=!path_scope)
	witnessed := ok && use_remote && repo.remote_sha!=""
	observe := ok && (origin.url=="" || repo.identity.provider!="git" || witnessed)
	if !witnessed && d.tip.sha!="" {
		wd_string_update(&d.tip.sha,"")
		wd_string_update(&d.tip.fetched_at,"")
		d.last_fetch=0
		wd_clear_delivery_observations(d)
	}
	if ok {
		repo.cache_scope=wd_cache_scope(d.path,&repo,origin)
		wd_string_update(&d.identity.remote_url_norm,repo.identity.remote_url_norm)
		wd_string_update(&d.identity.root_sha,repo.identity.root_sha)
		wd_string_update(&d.identity.provider,repo.identity.provider)
		if path_scope || d.destination=="" do wd_string_update(&d.destination,repo.destination)
		if witnessed && d.fetch.fetched_at>d.last_fetch {
			d.last_fetch=d.fetch.fetched_at
			wd_string_update(&d.tip.sha,repo.remote_sha)
			stamp := platform.format_rfc3339_utc(time.unix(d.last_fetch/1000,0))
			wd_string_update(&d.tip.fetched_at,stamp)
		}
		if d.rebuild_watch {
			wd_watch_reset(&d.watch,&repo)
			d.rebuild_watch=false
		}
	}
	d.detail_retry_at=0
	for _, r in d.refs {
		retry_due := r.detail_retry_at!=0 && now>=r.detail_retry_at
		if r.submitted_event_id==0 && (r.bucket=="landed" || r.observation.bucket=="landed") {
			// Complete pending stats for the last observation without reviving
			// delivery tracking or updating the other historical diagnostics.
			if retry_due {
				old := r.observation
				if observe && wd_sha(old.head_sha) && wd_sha(old.dest_sha) {
					ref := strings.concatenate({"refs/heads/",strings.trim_prefix(r.key.branch,"refs/heads/")},context.temp_allocator)
					slot := wd_ref_slot(d.id,ref,"dest",repo.cache_scope)
					r.diagnostic.diffstat,r.diagnostic.diffstat_retry=wd_diffstat(e.git,e.cache,slot,repo.path,old.head_sha,old.dest_sha,true)
					r.detail_retry_at=wd_retry_diffstat_at(r.diagnostic.diffstat_retry,now)
				} else do r.detail_retry_at=now+WD_INVENTORY_POLL_MS
			}
			wd_note_detail_retry(d,r.detail_retry_at)
			continue
		}
		if !d.all_refs && !r.needs_scan && !retry_due {
			wd_note_detail_retry(d,r.detail_retry_at)
			continue
		}
		r.needs_scan=false
		item := domain.Work_Inventory_Item{directory_id=d.id,task_id=r.key.task_id,branch=r.key.branch,base_sha=r.base,submitted_event_id=r.submitted_event_id,submitted_head_sha=r.submitted_head}
		fetch_failed := d.fetch!=nil && d.fetch.failed
		row := domain.Work_Observation{task_id=item.task_id,branch=item.branch,base_sha=item.base_sha,bucket="unknown",stale_base_possible=fetch_failed}
		diag: WD_Diagnostic
		branch_checked := origin.url==""
		name := strings.trim_prefix(item.branch,"refs/heads/")
		if use_remote && name in f.checked {
			// A pre-fetch ref hierarchy cleanup can remove positive evidence
			// before a failed fetch. Missing evidence is not proved absence.
			oid := f.observed[name]
			branch_checked=oid=="" || repo.refs[wd_private_ref(repo.remote_namespace,name)].sha==oid
		}
		if ok && path_scope && !witnessed {
			// Local ref evidence does not depend on a verified remote default.
			// Keep the destination unset and do not classify delivery.
			ref := strings.concatenate({"refs/heads/",name},context.temp_allocator)
			row.head_sha=repo.refs[ref].sha
		} else if observe && branch_checked {
			row,diag=wd_scan_ref(e.git,e.cache,&repo,item,r.push_rejected,fetch_failed)
		}
		if item.submitted_event_id>0 {
			// Exact proof neither needs a live source ref nor depends on
			// whether the origin fetch also checked that source branch.
			if ok {
				ref := strings.concatenate({"refs/heads/",name},context.temp_allocator)
				row.head_sha=repo.refs[ref].sha
				wd_scan_submission(e.git,e.cache,&repo,item,configured!="" || (path_scope && witnessed),witnessed && !fetch_failed,&row)
			} else {
				row.submitted_event_id,row.submitted_bucket=item.submitted_event_id,"unknown"
			}
			if row.submitted_bucket!=r.observation.submitted_bucket || row.submitted_dest_sha!=r.observation.submitted_dest_sha {
				// An unacked proof cannot be retried past a newer scan of
				// the same submission (including a failed refresh).
				wd_report_forget(&d.reporter,r.key)
			}
		}
		if row!=r.observation {
			next := wd_clone_observation(row)
			wd_delete_observation(r.observation)
			r.observation=next
			d.report_dirty=true
		}
		r.diagnostic=diag
		r.detail_retry_at=wd_retry_diffstat_at(diag.diffstat_retry,now)
		wd_note_detail_retry(d,r.detail_retry_at)
		r.detail_at=utc_ms if ok && row.head_sha!="" else 0
	}
	if observe && (d.all_refs || d.scan_orphans) {
		claimed := make(map[string]bool,context.temp_allocator)
		slots := make(map[string]bool,context.temp_allocator)
		for key, r in d.refs {
			ref := strings.concatenate({"refs/heads/",strings.trim_prefix(key.branch,"refs/heads/")},context.temp_allocator)
			claimed[ref]=true
			if r.submitted_head!="" do slots[wd_ref_slot(d.id,key.branch,"submitted",repo.cache_scope)]=true
			if (r.detail_retry_at!=0 || (r.bucket!="landed" && r.observation.bucket!="landed")) && ref in repo.refs {
				for role in ([]string{"dest","local","base"}) do slots[wd_ref_slot(d.id,ref,role,repo.cache_scope)]=true
			}
		}
		orphans, complete := wd_scan_orphans(e.git,e.cache,d.id,&repo,claimed,&slots)
		wd_orphans_clear(d)
		if complete {
			d.orphan_detail_at=utc_ms
			d.orphans=make([]WD_Orphan,len(orphans))
			for orphan, i in orphans {
				d.orphans[i]=orphan
				d.orphans[i].tree.path=strings.clone(orphan.tree.path)
				d.orphans[i].tree.branch=strings.clone(orphan.tree.branch)
				d.orphans[i].tree.sha=strings.clone(orphan.tree.sha)
				d.orphans[i].possible_task=strings.clone(orphan.possible_task)
			}
		} else if repo.identity.provider=="git" {
			// An empty or partial failed scan is not a verified empty inventory.
			d.orphan_retry_at=now+WD_INVENTORY_POLL_MS
		}
		wd_cache_prune(e.cache,d.id,slots)
	} else if d.all_refs || d.scan_orphans {
		// We attempted a full/orphan scan but could not observe its inputs.
		// Invalidate the old success even if no retry was previously pending.
		wd_orphans_clear(d)
		if d.kind!="jj" && d.identity.provider!="jj" do d.orphan_retry_at=now+WD_INVENTORY_POLL_MS
	}
	d.needs_scan,d.all_refs,d.scan_orphans=false,false,false
	d.debounce.checked=now
}

wd_wants_report :: proc(d: ^WD_Directory, now: i64) -> bool {
	if d.reporter.last_attempt!=0 && now-d.reporter.last_attempt<WD_REPORT_INTERVAL_MS do return false
	return d.reporter.last_ack==0 || now-d.reporter.last_ack>=WD_REPORT_HEARTBEAT_MS ||
		d.report_dirty || d.reporter.want_full || d.reporter.pending.kind!=""
}

wd_refresh_source :: proc(e: ^WD_Engine, d: ^WD_Directory, now, utc_ms: i64) -> (WD_Origin,bool) {
	path, provider := wd_directory_git_path(d)
	common, located := wd_git_common_directory(e.git,path)
	origin, read := wd_read_origin(e.git,path)
	if !located || !read do return {},false
	if d.source_known && (d.common!=common || d.origin!=origin.source) do wd_invalidate_source_observations(e,d)
	if d.common!=common {
		wd_bind_fetch(e,d,common)
		d.rebuild_watch=true
	}
	d.source_known,d.origin=true,origin.source
	can_fetch := provider!="jj" && origin.url!=""
	f := d.fetch
	if can_fetch && now>=f.next {
		requested := make(map[string]bool,context.temp_allocator)
		want_default := false
		for member in f.members {
			if branch, ok := wd_destination_branch(member.destination); ok do requested[branch]=true
			want_default=want_default || member.destination=="" || strings.has_prefix(member.id,domain.WORK_PATH_SCOPE_PREFIX)
			for key, tracked in member.refs {
				if tracked.bucket=="landed" do continue
				branch := strings.trim_prefix(key.branch,"refs/heads/")
				if wd_fetch_branch(branch) do requested[branch]=true
			}
		}
		_=wd_fetch_tick(f,e.git,e.cache,path,now,utc_ms,e.fetch_ms,origin,requested,want_default)
		// The source can change while Git runs. An unbound fetch cannot
		// authorize any worktree in this shared clone to send those refs.
		after, checked := wd_read_origin(e.git,path)
		after_common, still_here := wd_git_common_directory(e.git,path)
		if !checked || !still_here || after.source!=origin.source || after_common!=common {
			f.verified,f.fetched_at=false,0
			f.failed=true
			wd_fetch_clear_evidence(f)
			wd_invalidate_source_observations(e,d,false)
			return {},false
		}
		if !f.failed {
			f.verified,f.origin=true,origin.source
		}
	}
	verified := can_fetch && f.verified && f.origin==origin.source
	if d.origin_verified && !verified do wd_invalidate_source_observations(e,d,false)
	d.origin_verified=verified
	if f.attempts!=d.last_fetch_attempt {
		d.last_fetch_attempt=f.attempts
		d.needs_scan,d.all_refs=true,true
	}
	return origin,true
}

wd_engine_tick :: proc(e: ^WD_Engine, now, utc_ms: i64) {
	push_sequence := sync.atomic_load(&bridge_wd_push_sequence)
	refresh := bridge_wd_take_actions()
	// Register all new worktrees before the first one can fetch. The shared
	// fetch can then include every linked directory's inventory in one batch.
	for _, d in e.dirs {
		if d.fetch!=nil || now<d.source_retry_after do continue
		path, _ := wd_directory_git_path(d)
		if common, ok := wd_git_common_directory(e.git,path); ok do wd_bind_fetch(e,d,common)
	}
	for _, d in e.dirs {
		if push_sequence!=e.push_sequence do wd_changed(&d.debounce,now)
		if fetch, requested := refresh[d.path]; requested {
			wd_changed(&d.debounce,now)
			// A confirmed push can make the last verified origin snapshot stale.
			// Use the shared clone fetch slot, not a second fetch per worktree.
			if fetch && d.fetch!=nil do d.fetch.next=0
		}
		changed, rebuild := wd_watch_poll(&d.watch)
		if changed do wd_changed(&d.debounce,now)
		d.rebuild_watch=d.rebuild_watch || rebuild
		if wd_take_change(&d.debounce,now) { d.needs_scan=true; d.all_refs=true }
		if wd_watch_fallback(d.watch) && now>=d.fallback_after {
			d.fallback_after=now+WD_INVENTORY_POLL_MS
			d.needs_scan,d.all_refs,d.rebuild_watch=true,true,true
		}
		fetch_check := d.fetch!=nil && (d.fetch.attempts!=d.last_fetch_attempt ||
			(d.identity.provider=="git" && d.identity.remote_url_norm!="" && now>=d.fetch.next))
		if d.detail_retry_at!=0 && now>=d.detail_retry_at do d.needs_scan=true
		if d.orphan_retry_at!=0 && now>=d.orphan_retry_at do d.needs_scan,d.scan_orphans=true,true
		if !d.needs_scan && !fetch_check && !wd_wants_report(d,now) do continue
		if now<d.source_retry_after do continue
		origin, valid := wd_refresh_source(e,d,now,utc_ms)
		if !valid {
			d.source_retry_after=now+WD_REPORT_INTERVAL_MS
			continue
		}
		scan := d.needs_scan
		if scan do wd_read_directory_state(e,d,now,origin,utc_ms)
		will_report := d.identity.provider!="" && (d.destination!="" || strings.has_prefix(d.id,domain.WORK_PATH_SCOPE_PREFIX)) && wd_wants_report(d,now)
		if scan && (e.details!=nil || will_report) {
			// Don't publish newly read refs if the clone or its source
			// moved during scanning.
			path, _ := wd_directory_git_path(d)
			after, checked := wd_read_origin(e.git,path)
			common, located := wd_git_common_directory(e.git,path)
			if !checked || !located || after.source!=origin.source || common!=d.common {
				wd_invalidate_source_observations(e,d,false)
				d.source_retry_after=now+WD_REPORT_INTERVAL_MS
				continue
			}
			wd_details_publish(e.details,d)
		}
		if !will_report do continue
		rows := make([dynamic]domain.Work_Observation,context.temp_allocator)
		for _, r in d.refs {
			if r.observation.task_id!="" do append(&rows,r.observation)
		}
		report := domain.Work_Report{version=1,directory_id=d.id,destination_ref=d.destination,repo=d.identity,inventory_revision=e.revision}
		if d.tip.sha!="" do report.origin_tip=d.tip
		retry := d.reporter.pending.kind!=""
		_ = wd_report_tick(&d.reporter,report,rows[:],now,e.post,e.user)
		// A successful retry may acknowledge an older batch than these rows.
		if !retry do d.report_dirty=false
	}
	e.push_sequence=push_sequence
	wd_prune_fetches(e,now)
}

bridge_wd_generation: u64
bridge_wd_running: bool

bridge_work_delivery_connected :: proc() {
	_ = sync.atomic_add(&bridge_wd_generation,1)
	if !sync.atomic_exchange(&bridge_wd_running,true) do thread.run(bridge_work_delivery_worker)
}

bridge_work_delivery_worker :: proc() {
	defer sync.atomic_store(&bridge_wd_running,false)
	e := WD_Engine{git={run=wd_git_process,run_exact=wd_git_exact_process},post=wd_report_http,inventory=wd_inventory_http,details=&bridge_wd_details,fetch_ms=WD_FETCH_DEFAULT_MS}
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
