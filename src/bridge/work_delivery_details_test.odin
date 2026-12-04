package main

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:testing"
import domain "odin_test:hub/domain"

@(test)
test_wd_details_CX_B1_B3_scan_bounded_read_no_git :: proc(t: ^testing.T) {
	f: WD_Fixture
	defer wd_fixture_close(&f)
	if !wd_fixture_open(&f,t) do return
	base := wd_fixture_cmd(&f,"rev-parse","HEAD")
	g := WD_Git{run=wd_fixture_run,user=&f}
	for n in ([]int{1,500}) {
		branch := fmt.tprintf("refs_%d",n)
		head := wd_fixture_history(&f,base,branch,n)
		repo, found := wd_read_repo(g,f.path,"main","git",{root_sha=base,provider="git"})
		if !testing.expect(t,found) do return
		cache := wd_cache_open(":memory:")
		defer wd_cache_close(&cache)
		item := domain.Work_Inventory_Item{directory_id="dir",task_id="task",branch=branch,base_sha=base}
		f.calls=0
		row, diag := wd_scan_ref(g,cache,&repo,item,false,false)
		testing.expect_value(t,f.calls,3)
		testing.expect_value(t,diag.ahead,n)
		if stat, ok := diag.diffstat.?; testing.expect(t,ok) {
			testing.expect_value(t,stat.files,1)
			testing.expect_value(t,stat.insertions,1)
		}
		f.calls=0
		_, warm := wd_scan_ref(g,cache,&repo,item,false,false)
		testing.expect_value(t,f.calls,0)
		testing.expect_value(t,warm.diffstat,diag.diffstat)
		details: WD_Details_Cache
		defer delete(details.dirs)
		defer wd_details_swap(&details,"dir",nil)
		ref := WD_Tracked{key={"task",branch},observation=row,diagnostic=diag,detail_at=1_799_990_000_000}
		d := WD_Directory{id="dir",path=f.path,refs=make(map[WD_Key]^WD_Tracked,context.temp_allocator)}
		d.refs[ref.key]=&ref
		wd_details_publish(&details,&d)
		cmd := WD_Details_Command{command_id="test",directory_id=d.id,root=f.path,task_id="task"}
		for _ in 0..<2 {
			reply: domain.Work_Detail_Cache_Reply
			err := json.unmarshal_string(wd_details_reply(&details,cmd),&reply,allocator=context.temp_allocator)
			if !testing.expect(t,err==nil && reply.status=="ok" && len(reply.refs)==1) do return
			testing.expect_value(t,reply.refs[0].head_sha,head)
			testing.expect_value(t,reply.refs[0].ahead,Maybe(int)(n))
			testing.expect_value(t,reply.refs[0].landed_evidence,Maybe(string)("none"))
			testing.expect_value(t,reply.refs[0].diffstat,diag.diffstat)
		}
		cmd.root="/different/clone"
		reply: domain.Work_Detail_Cache_Reply
		testing.expect(t,json.unmarshal_string(wd_details_reply(&details,cmd),&reply,allocator=context.temp_allocator)==nil)
		testing.expect_value(t,reply.unavailable_reason,Maybe(string)("not_cached"))
		testing.expect_value(t,len(reply.refs),0)
		testing.expect_value(t,f.calls,0)
	}
}

@(test)
test_wd_details_CX_B4_diffstat_and_orphan_caps :: proc(t: ^testing.T) {
	f: WD_Fixture
	defer wd_fixture_close(&f)
	if !wd_fixture_open(&f,t) do return
	base := wd_fixture_cmd(&f,"rev-parse","HEAD")
	_ = wd_fixture_cmd(&f,"switch","-c","topic")
	for i in 0..<203 {
		name := fmt.tprintf("%s/file_%03d",f.path,i)
		if !testing.expect(t,os.write_entire_file_from_string(name,"content\n")==nil) do return
	}
	_ = wd_fixture_cmd(&f,"add",".")
	_ = wd_fixture_cmd(&f,"commit","-m","large topic")
	g := WD_Git{run=wd_fixture_run,user=&f}
	repo, found := wd_read_repo(g,f.path,"main","git",{root_sha=base,provider="git"})
	if !testing.expect(t,found) do return
	sql := wd_cache_open(":memory:")
	defer wd_cache_close(&sql)
	observation, d := wd_scan_ref(g,sql,&repo,{directory_id="dir",task_id="task",branch="topic",base_sha=base},false,false)
	stat, ok := d.diffstat.?
	if !testing.expect(t,ok) do return
	testing.expect_value(t,stat,domain.Work_Detail_Diffstat{200,200,0,true})
	stamp :: 1_799_990_000_000
	cache: WD_Details_Cache
	defer delete(cache.dirs)
	defer wd_details_swap(&cache,"dir",nil)
	dir := WD_Directory{id="dir",path=f.path,orphan_detail_at=stamp}
	dir.orphans=make([]WD_Orphan,101,context.temp_allocator)
	for &o,i in dir.orphans {
		o.tree={branch=fmt.tprintf("refs/heads/topic-%03d",i),sha=observation.head_sha}
		o.diag.ahead=1
	}
	dir.orphans[0].tree.path=f.path
	wd_details_publish(&cache,&dir)
	f.calls=0
	out: domain.Work_Detail_Cache_Reply
	payload := wd_details_reply(&cache,{command_id="test",directory_id="dir",root=f.path,orphans=true})
	if !testing.expect(t,json.unmarshal_string(payload,&out,allocator=context.temp_allocator)==nil) do return
	testing.expect_value(t,out.status,"ok")
	if testing.expect_value(t,len(out.orphans),100) {
		testing.expect_value(t,out.orphans[0].kind,"worktree")
		testing.expect_value(t,out.orphans[0].path,Maybe(string)(f.path))
		testing.expect_value(t,out.orphans[0].ahead,Maybe(int)(1))
		testing.expect_value(t,out.orphans[1].kind,"branch")
		testing.expect_value(t,out.orphans[1].path,nil)
	}
	testing.expect_value(t,f.calls,0)
}

@(test)
test_wd_details_compatibility_scan_defers_fifth_call :: proc(t: ^testing.T) {
	f: WD_Fixture
	defer wd_fixture_close(&f)
	if !wd_fixture_open(&f,t) do return
	root := wd_fixture_cmd(&f,"rev-parse","HEAD")
	wd_fixture_edit(&f,"local","local\n")
	_ = wd_fixture_cmd(&f,"switch","-c","remote",root)
	wd_fixture_edit(&f,"remote","remote\n")
	remote := wd_fixture_cmd(&f,"rev-parse","HEAD")
	_ = wd_fixture_cmd(&f,"update-ref",WD_FIXTURE_NAMESPACE+"main",remote)
	_ = wd_fixture_cmd(&f,"switch","-c","topic",root)
	wd_fixture_edit(&f,"old-base","base\n")
	base := wd_fixture_cmd(&f,"rev-parse","HEAD")
	wd_fixture_edit(&f,"changes","one\ntwo\n")
	_ = wd_fixture_cmd(&f,"switch","main")
	for mode in 0..<3 {
		sql := wd_cache_open(":memory:")
		defer wd_cache_close(&sql)
		g := WD_Git{run=wd_fixture_run,user=&f,single_merge=mode==1,degraded=mode==2}
		repo, ok := wd_read_repo(g,f.path,"origin/main","git",{remote_url_norm="https://example.invalid/repo",provider="git"},
			source=WD_Origin{namespace=WD_FIXTURE_NAMESPACE},use_remote=true)
		if !testing.expect(t,ok && repo.remote_sha==remote) do return
		item := domain.Work_Inventory_Item{directory_id="dir",task_id="task",branch="topic",base_sha=base}
		f.calls=0
		row, cold := wd_scan_ref(g,sql,&repo,item,false,false)
		testing.expect_value(t,row.cause,"stale_base")
		testing.expect_value(t,f.calls,4)
		if mode==0 {
			testing.expect(t,cold.diffstat_retry==.none)
			testing.expect_value(t,cold.diffstat,Maybe(domain.Work_Detail_Diffstat)(domain.Work_Detail_Diffstat{2,3,0,false}))
		} else {
			testing.expect(t,cold.diffstat_retry==.budget)
			testing.expect_value(t,cold.diffstat,nil)
		}
		f.calls=0
		after, warm := wd_scan_ref(g,sql,&repo,item,false,false)
		testing.expect_value(t,after,row)
		testing.expect_value(t,f.calls,0 if mode==0 else 1)
		testing.expect(t,warm.diffstat_retry==.none)
		testing.expect_value(t,warm.diffstat,Maybe(domain.Work_Detail_Diffstat)(domain.Work_Detail_Diffstat{2,3,0,false}))
	}
}

@(test)
test_wd_details_orphans_unavailable_until_verified :: proc(t: ^testing.T) {
	f: WD_Fixture
	defer wd_fixture_close(&f)
	if !wd_fixture_open(&f,t) do return
	base := wd_fixture_cmd(&f,"rev-parse","HEAD")
	cache: WD_Details_Cache
	defer delete(cache.dirs)
	post :: proc(_: rawptr, _: domain.Work_Report) -> bool { return true }
	e := wd_fixture_inventory_engine(&f,post,nil)
	e.details=&cache
	defer wd_engine_destroy(&e)
	items := [?]domain.Work_Inventory_Item{{directory_id="dir",path=f.path,destination_ref="missing",vcs_kind="git"}}
	cmd := WD_Details_Command{command_id="test",directory_id="dir",root=f.path,orphans=true}
	read :: proc(t: ^testing.T, f: ^WD_Fixture, cache: ^WD_Details_Cache, cmd: WD_Details_Command) -> domain.Work_Detail_Cache_Reply {
		prior := f.calls
		reply: domain.Work_Detail_Cache_Reply
		testing.expect(t,json.unmarshal_string(wd_details_reply(cache,cmd),&reply,allocator=context.temp_allocator)==nil)
		testing.expect_value(t,f.calls,prior)
		return reply
	}
	wd_inventory_apply(&e,items[:],true)
	stamp :: 1_799_990_000_000
	wd_engine_tick(&e,1000,stamp)
	missing := read(t,&f,&cache,cmd)
	testing.expect_value(t,missing.status,"unavailable")
	testing.expect_value(t,missing.unavailable_reason,Maybe(string)("not_cached"))
	testing.expect_value(t,missing.as_of,nil)

	items[0].destination_ref="main"
	wd_inventory_apply(&e,items[:],true)
	wd_engine_tick(&e,2000,stamp+1000)
	verified := read(t,&f,&cache,cmd)
	testing.expect_value(t,verified.status,"ok")
	testing.expect_value(t,verified.as_of,Maybe(string)(wd_detail_stamp(stamp+1000)))
	testing.expect_value(t,len(verified.orphans),0)

	_ = wd_fixture_history(&f,base,"good-orphan",1)
	f.fail_compare_head=wd_fixture_history(&f,base,"failed-orphan",2)
	d := e.dirs["dir"]
	d.needs_scan,d.scan_orphans=true,true
	wd_engine_tick(&e,3000,stamp+2000)
	incomplete := read(t,&f,&cache,cmd)
	testing.expect_value(t,incomplete.status,"unavailable")
	testing.expect_value(t,incomplete.unavailable_reason,Maybe(string)("not_cached"))
	testing.expect_value(t,incomplete.as_of,nil)
	testing.expect_value(t,len(incomplete.orphans),0)

	f.fail_compare_head=""
	wd_engine_tick(&e,3000+WD_INVENTORY_POLL_MS,stamp+2000+WD_INVENTORY_POLL_MS)
	recovered := read(t,&f,&cache,cmd)
	testing.expect_value(t,recovered.status,"ok")
	testing.expect_value(t,len(recovered.orphans),2)

	// Both inventory reads can fail before candidate comparisons begin.
	// Start each case with a verified nonempty snapshot and no pending retry.
	due := i64(3000+WD_INVENTORY_POLL_MS)
	offset := i64(2000+WD_INVENTORY_POLL_MS)
	for command in ([]string{"for-each-ref","worktree"}) {
		due+=1000
		offset+=1000
		testing.expect_value(t,d.orphan_retry_at,i64(0))
		f.fail_inventory_command=command
		d.needs_scan,d.all_refs=true,true
		wd_engine_tick(&e,due,stamp+offset)
		unreadable := read(t,&f,&cache,cmd)
		testing.expect_value(t,unreadable.status,"unavailable")
		testing.expect_value(t,unreadable.unavailable_reason,Maybe(string)("not_cached"))
		testing.expect_value(t,unreadable.as_of,nil)
		testing.expect_value(t,len(unreadable.orphans),0)
		testing.expect_value(t,d.orphan_retry_at,due+WD_INVENTORY_POLL_MS)

		f.fail_inventory_command=""
		due+=WD_INVENTORY_POLL_MS
		offset+=WD_INVENTORY_POLL_MS
		wd_engine_tick(&e,due,stamp+offset)
		again := read(t,&f,&cache,cmd)
		testing.expect_value(t,again.status,"ok")
		testing.expect_value(t,again.as_of,Maybe(string)(wd_detail_stamp(stamp+offset)))
		testing.expect_value(t,len(again.orphans),2)
	}

}

@(test)
test_wd_details_diffstat_execution_failure_retries_same_pair :: proc(t: ^testing.T) {
	f: WD_Fixture
	defer wd_fixture_close(&f)
	if !wd_fixture_open(&f,t) do return
	base := wd_fixture_cmd(&f,"rev-parse","HEAD")
	head := wd_fixture_history(&f,base,"topic",1)
	cache: WD_Details_Cache
	defer delete(cache.dirs)
	post :: proc(_: rawptr, _: domain.Work_Report) -> bool { return true }
	e := wd_fixture_inventory_engine(&f,post,nil)
	e.details=&cache
	defer wd_engine_destroy(&e)
	items := [?]domain.Work_Inventory_Item{
		{directory_id="dir",path=f.path,destination_ref="main",vcs_kind="git"},
		{directory_id="dir",task_id="task",branch="topic",base_sha=base},
	}
	wd_inventory_apply(&e,items[:],true)
	stamp :: 1_799_990_000_000
	f.fail_diff_once=true
	wd_engine_tick(&e,1000,stamp)
	testing.expect_value(t,f.diffstat_calls,1)
	d := e.dirs["dir"]
	testing.expect_value(t,d.detail_retry_at,i64(1000+WD_INVENTORY_POLL_MS))
	stmt := wd_cache_stmt(e.cache,"SELECT count(*) FROM wd_diffstats")
	if !testing.expect(t,stmt!=nil) do return
	testing.expect_value(t,sqlite3_step(stmt),TASK_CHAIN_SEARCH_SQLITE_ROW)
	testing.expect_value(t,sqlite3_column_int64(stmt,0),i64(0))
	_=sqlite3_finalize(stmt)
	cmd := WD_Details_Command{command_id="test",directory_id="dir",root=f.path,task_id="task"}
	f.calls=0
	before: domain.Work_Detail_Cache_Reply
	if !testing.expect(t,json.unmarshal_string(wd_details_reply(&cache,cmd),&before,allocator=context.temp_allocator)==nil && len(before.refs)==1) do return
	testing.expect_value(t,before.refs[0].head_sha,head)
	testing.expect_value(t,before.refs[0].diffstat,nil)
	testing.expect_value(t,f.calls,0)

	wd_engine_tick(&e,2000,stamp+1000)
	testing.expect_value(t,f.diffstat_calls,1)
	wd_engine_tick(&e,1000+WD_INVENTORY_POLL_MS,stamp+WD_INVENTORY_POLL_MS)
	testing.expect_value(t,f.diffstat_calls,2)
	testing.expect_value(t,d.detail_retry_at,i64(0))
	f.calls=0
	after: domain.Work_Detail_Cache_Reply
	if !testing.expect(t,json.unmarshal_string(wd_details_reply(&cache,cmd),&after,allocator=context.temp_allocator)==nil && len(after.refs)==1) do return
	testing.expect_value(t,after.refs[0].head_sha,head)
	testing.expect_value(t,after.refs[0].diffstat,Maybe(domain.Work_Detail_Diffstat)(domain.Work_Detail_Diffstat{1,1,0,false}))
	testing.expect_value(t,f.calls,0)
}
