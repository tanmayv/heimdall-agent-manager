package main

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"
import domain "odin_test:hub/domain"

WD_Fixture :: struct {
	t: ^testing.T,
	path, git: string,
	calls, worktree_calls, refs_calls, fetch_calls, comparison_calls, diffstat_calls: int,
	last_refspecs: []string,
	fail_fetch, fail_diff_once: bool,
	fail_compare_head, fail_inventory_command: string,
}

wd_fixture_open :: proc(f: ^WD_Fixture, t: ^testing.T) -> bool {
	f.t=t
	f.git=bridge_runtime_find_on_path("git")
	if !testing.expect(t,f.git!="","Git is required for work-delivery fixture tests") do return false
	parent, parent_err := os.temp_directory(context.temp_allocator)
	if !testing.expect(t,parent_err==nil) do return false
	path, path_err := os.make_directory_temp(parent,"ham-wd-fixture-*",context.temp_allocator)
	f.path=path
	if !testing.expect(t,path_err==nil) do return false
	_ = wd_fixture_cmd(f,"init","-b","main")
	_ = wd_fixture_cmd(f,"commit","--allow-empty","-m","base")
	return true
}

wd_fixture_close :: proc(f: ^WD_Fixture) {
	if f.path!="" do _=os.remove_all(f.path)
	delete(f.git)
}

wd_fixture_args :: proc(f: ^WD_Fixture, argv: []string) -> []string {
	args := make([dynamic]string,context.temp_allocator)
	append(&args,f.git,"-c","user.name=WD Fixture","-c","user.email=wd@example.invalid","-c","commit.gpgSign=false","-c","core.hooksPath=/dev/null")
	append(&args,..argv[1:])
	return args[:]
}

wd_fixture_env :: proc(f: ^WD_Fixture) -> []string {
	return bridge_app_env({fmt.tprintf("HOME=%s",f.path),"GIT_CONFIG_NOSYSTEM=1",
		"GIT_CONFIG_GLOBAL=/dev/null","GIT_TERMINAL_PROMPT=0","GIT_ALLOW_PROTOCOL=file","LC_ALL=C"})
}

wd_fixture_run :: proc(user: rawptr, argv: []string, timeout: time.Duration, input: string) -> (string, int) {
	f := (^WD_Fixture)(user)
	f.calls+=1
	if len(argv)>3 && argv[3]=="diff" && f.fail_diff_once {
		f.fail_diff_once=false
		f.diffstat_calls+=1
		return "",-1 // the same status returned by the real runner on timeout
	}
	if len(argv)>3 && argv[3]==f.fail_inventory_command do return "",-1
	if len(argv)>5 && argv[3]=="merge-base" && argv[5]==f.fail_compare_head do return "",-1
	for arg in argv {
		switch arg {
		case "for-each-ref": f.refs_calls+=1
		case "worktree": f.worktree_calls+=1
		case "fetch":
			f.fetch_calls+=1
			specs := make([dynamic]string,context.temp_allocator)
			for value in argv do if strings.has_prefix(value,"+refs/heads/") do append(&specs,value)
			f.last_refspecs=specs[:]
		case "diff": f.diffstat_calls+=1
		case "merge-base","merge-tree","cherry": f.comparison_calls+=1
		case "rev-list":
			for flag in argv do if flag=="--left-right" do f.comparison_calls+=1
		}
	}
	in_file, input_dir, ok := wd_git_input(input)
	if !ok do return "",-1
	defer wd_git_input_close(in_file,input_dir)
	args := wd_fixture_args(f,argv)
	if f.fail_fetch && len(argv)>3 && argv[3]=="fetch" {
		// Git rejects the atomic fetch after a real advertisement because
		// this requested ref is absent. No fixture path or user ref changes.
		with_missing := make([dynamic]string,context.temp_allocator)
		append(&with_missing,..args)
		append(&with_missing,"refs/heads/deliberately-missing:refs/heimdall/remotes/failure-probe")
		args=with_missing[:]
	}
	run := bridge_app_exec(args,{cwd=f.path,stdin=in_file,env=wd_fixture_env(f),timeout=timeout,output_limit=BRIDGE_PROCESS_OUTPUT_LIMIT})
	return run.output,run.exit_code if run.end==.Exited else -1
}

wd_fixture_cmd :: proc(f: ^WD_Fixture, args: ..string) -> string {
	out, code := wd_git_call({run=wd_fixture_run,user=f},f.path,args)
	testing.expectf(f.t,code==0,"git %v returned %d: %s",args,code,out)
	return strings.trim_space(out)
}

wd_fixture_edit :: proc(f: ^WD_Fixture, name, content: string) {
	testing.expect(f.t,os.write_entire_file(fmt.tprintf("%s/%s",f.path,name),transmute([]byte)content)==nil)
	_ = wd_fixture_cmd(f,"add","--",name)
	_ = wd_fixture_cmd(f,"commit","-m",name)
}

WD_FIXTURE_NAMESPACE :: WD_REF_ROOT+"fixture/"

wd_fixture_scan :: proc(f: ^WD_Fixture, g: WD_Git, cache: WD_Cache, branch, base: string, rejected := false) -> (domain.Work_Observation, WD_Diagnostic) {
	repo, ok := wd_read_repo(g,f.path,"origin/main","git",{remote_url_norm="https://example.invalid/repo",provider="git"},source=WD_Origin{namespace=WD_FIXTURE_NAMESPACE},use_remote=true)
	testing.expect(f.t,ok)
	return wd_scan_ref(g,cache,&repo,{directory_id="dir_a",task_id="task_a",branch=branch,base_sha=base},rejected,false)
}

wd_fixture_history :: proc(f: ^WD_Fixture, base, branch: string, count: int) -> string {
	input := strings.builder_make(context.temp_allocator)
	for i in 0..<count {
		fmt.sbprintf(&input,"commit refs/heads/%s\ncommitter WD Fixture <wd@example.invalid> %d +0000\ndata %d\n%s\n",branch,1_700_000_000+i,len(branch),branch)
		if i==0 {
			fmt.sbprintf(&input,"from %s\nM 100644 inline delivered\ndata 6\nbranch\n",base)
		}
		strings.write_byte(&input,'\n')
	}
	path := fmt.tprintf("%s/.git/fixture-import",f.path)
	testing.expect(f.t,os.write_entire_file(path,transmute([]byte)strings.to_string(input))==nil)
	inp, err := os.open(path)
	if !testing.expect(f.t,err==nil) do return ""
	defer os.close(inp)
	args := wd_fixture_args(f,{"git","-C",f.path,"fast-import","--quiet"})
	child, start := os.process_start({command=args,env=wd_fixture_env(f),stdin=inp})
	if !testing.expect(f.t,start==nil) do return ""
	result, waited := os.process_wait(child,15*time.Second)
	if waited!=nil {
		_=os.process_kill(child)
		_,_=os.process_wait(child,time.Second)
	}
	testing.expect(f.t,waited==nil && result.success)
	return wd_fixture_cmd(f,"rev-parse",branch)
}

@(test)
test_wd_CX_B1_four_git_calls_at_one_and_500_commits :: proc(t: ^testing.T) {
	f: WD_Fixture
	defer wd_fixture_close(&f)
	if !wd_fixture_open(&f,t) do return
	base := wd_fixture_cmd(&f,"rev-parse","HEAD")
	short := wd_fixture_history(&f,base,"short",1)
	long := wd_fixture_history(&f,base,"long",500)
	for head, i in ([]string{short,long}) {
		f.calls=0
		pair, ok := wd_git_pair({run=wd_fixture_run,user=&f},f.path,head,base,"")
		testing.expect(t,ok)
		testing.expect_value(t,pair.ahead,1 if i==0 else 500)
		testing.expect_value(t,f.calls,4)
	}
}

@(test)
test_wd_CX_B2_one_porcelain_call_counts_rename_and_untracked :: proc(t: ^testing.T) {
	f: WD_Fixture
	defer wd_fixture_close(&f)
	if !wd_fixture_open(&f,t) do return
	wd_fixture_edit(&f,"before","fixture")
	_ = wd_fixture_cmd(&f,"mv","before","after")
	testing.expect(t,os.write_entire_file(fmt.tprintf("%s/%s",f.path,"untracked file"),[]byte{1})==nil)
	f.calls=0
	count, ok := wd_git_dirty({run=wd_fixture_run,user=&f},f.path)
	testing.expect(t,ok)
	testing.expect_value(t,count,2)
	testing.expect_value(t,f.calls,1)
}

@(test)
test_wd_CX_B3_B4_reopen_cache_hit_zero_git_and_one_pair_per_slot :: proc(t: ^testing.T) {
	f: WD_Fixture
	defer wd_fixture_close(&f)
	if !wd_fixture_open(&f,t) do return
	base := wd_fixture_cmd(&f,"rev-parse","HEAD")
	path := fmt.tprintf("%s/.git/wd.sqlite",f.path)
	cache := wd_cache_open(path)
	defer wd_cache_close(&cache)
	if !testing.expect(t,cache.db!=nil) do return
	g := WD_Git{run=wd_fixture_run,user=&f}
	head: string
	for i in 0..<10 {
		head=wd_fixture_history(&f,base,fmt.tprintf("ticket%d",i),1)
		_, ok := wd_cache_pair(cache,"one-slot",g,f.path,head,base,"")
		testing.expect(t,ok)
	}
	wd_cache_close(&cache)
	cache=wd_cache_open(path)
	f.calls=0
	got, cached := wd_cache_pair(cache,"one-slot",g,f.path,head,base,"")
	testing.expect(t,cached)
	testing.expect_value(t,got.ahead,1)
	testing.expect_value(t,f.calls,0)
	stmt := wd_cache_stmt(cache,"SELECT count(*) FROM wd_pairs")
	defer sqlite3_finalize(stmt)
	testing.expect_value(t,sqlite3_step(stmt),TASK_CHAIN_SEARCH_SQLITE_ROW)
	testing.expect_value(t,sqlite3_column_int64(stmt,0),i64(1))
}

@(test)
test_wd_CX_B5_startup_invocations_linear_in_refs :: proc(t: ^testing.T) {
	f: WD_Fixture
	defer wd_fixture_close(&f)
	if !wd_fixture_open(&f,t) do return
	base := wd_fixture_cmd(&f,"rev-parse","HEAD")
	head := wd_fixture_history(&f,base,"seed-ref",1)
	g := WD_Git{run=wd_fixture_run,user=&f}
	for n in ([]int{2,20}) {
		cache := wd_cache_open(":memory:")
		defer wd_cache_close(&cache)
		for i in 0..<n do _=wd_fixture_cmd(&f,"update-ref",fmt.tprintf("refs/heads/wd_%d",i),head)
		f.calls=0
		repo, ok := wd_read_repo(g,f.path,"main","git",{root_sha=base,provider="git"})
		testing.expect(t,ok)
		fixed := f.calls
		for i in 0..<n {
			row, _ := wd_scan_ref(g,cache,&repo,{directory_id="d",task_id="t",branch=fmt.tprintf("wd_%d",i),base_sha=base},false,false)
			testing.expect_value(t,row.bucket,"unpushed")
		}
		testing.expect_value(t,f.calls-fixed,3*n)
	}
}

@(test)
test_wd_CX_B6_100_events_coalesce_at_two_seconds :: proc(t: ^testing.T) {
	debounce: WD_Debounce
	rechecks := 0
	for now in 1000..<5000 {
		if now<2000 && now%10==0 do wd_changed(&debounce,i64(now))
		if wd_take_change(&debounce,i64(now)) {
			testing.expect_value(t,now,3000)
			rechecks+=1
		}
	}
	testing.expect_value(t,rechecks,1)
}

@(test)
test_wd_CX_B7_one_fetch_per_shared_clone_per_interval :: proc(t: ^testing.T) {
	calls := 0
	g := WD_Git{
		run=proc(ctx: rawptr, argv: []string, _: time.Duration, _: string)->(string,int) {
			if len(argv)<=3 do return "",1
			oid :: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
			switch argv[3] {
			case "ls-remote": return oid+"\trefs/heads/main\n",0
			case "fetch": (^int)(ctx)^+=1
			case "for-each-ref": return "refs/heimdall/remotes/test/main\x00"+oid+"\n",0
			}
			return "",0
		},
		user=&calls,
	}
	clone: WD_Fetch
	defer wd_fetch_clear_evidence(&clone)
	origin := WD_Origin{namespace="refs/heimdall/remotes/test/",refspecs={"+refs/heads/*:refs/remotes/origin/*"}}
	requested := make(map[string]bool)
	requested["main"]=true
	defer delete(requested)
	for _ in 0..<100 do _=wd_fetch_tick(&clone,g,{},"/fixture",1000,5000,300_000,origin,requested,false)
	testing.expect_value(t,calls,1)
	testing.expect_value(t,clone.fetched_at,i64(5000))
	testing.expect(t,wd_fetch_tick(&clone,g,{},"/fixture",301_000,305_000,300_000,origin,requested,false))
	testing.expect_value(t,calls,2)
}

@(test)
test_wd_CX_B8_orphan_scan_two_inventory_calls_and_changed_pair_only :: proc(t: ^testing.T) {
	f: WD_Fixture
	defer wd_fixture_close(&f)
	if !wd_fixture_open(&f,t) do return
	base := wd_fixture_cmd(&f,"rev-parse","HEAD")
	_ = wd_fixture_history(&f,base,"heimdall/task_orphan",1)
	_ = wd_fixture_history(&f,base,"claimed",1)
	g := WD_Git{run=wd_fixture_run,user=&f}
	cache := wd_cache_open(":memory:")
	defer wd_cache_close(&cache)
	claimed := make(map[string]bool)
	claimed["refs/heads/claimed"]=true
	defer delete(claimed)
	for pass in 0..<2 {
		f.worktree_calls,f.refs_calls=0,0
		repo, ok := wd_read_repo(g,f.path,"main","git",{root_sha=base,provider="git"})
		testing.expect(t,ok)
		testing.expect_value(t,f.worktree_calls,1)
		testing.expect_value(t,f.refs_calls,1)
		f.calls=0
		orphans, complete := wd_scan_orphans(g,cache,"dir",&repo,claimed)
		testing.expect(t,complete)
		if testing.expect_value(t,len(orphans),1) do testing.expect_value(t,orphans[0].possible_task,"task_orphan")
		testing.expect_value(t,f.calls,3 if pass==0 else 0)
	}
}

@(test)
test_wd_CX_B9_report_only_changes_retry_same_batch_and_reconnect_full :: proc(t: ^testing.T) {
	Trace :: struct {
		t: ^testing.T,
		attempts: int,
	}
	trace := Trace{t=t}
	post :: proc(user: rawptr, report: domain.Work_Report) -> bool {
		f := (^Trace)(user)
		f.attempts+=1
		switch f.attempts {
		case 1:
			testing.expect_value(f.t,report.kind,"full_snapshot")
			testing.expect_value(f.t,len(report.rows),2)
		case 2,3:
			testing.expect_value(f.t,report.inventory_revision,i64(3))
			testing.expect_value(f.t,report.kind,"delta")
			if testing.expect_value(f.t,len(report.rows),1) do testing.expect_value(f.t,report.rows[0].bucket,"unpushed")
		case 4:
			testing.expect_value(f.t,report.inventory_revision,i64(8))
			testing.expect_value(f.t,report.kind,"full_snapshot")
			testing.expect_value(f.t,len(report.rows),2)
		case: testing.expect(f.t,false,"unexpected report")
		}
		return f.attempts!=2
	}
	r := WD_Reporter{want_full=true}
	defer wd_report_destroy(&r)
	rows := [?]domain.Work_Observation{{task_id="t1",branch="b1",bucket="unknown"},{task_id="t2",branch="b2",bucket="unknown"}}
	header := domain.Work_Report{version=1,directory_id="d",destination_ref="main"}
	testing.expect(t,wd_report_tick(&r,header,rows[:],1000,post,&trace))
	testing.expect(t,!wd_report_tick(&r,header,rows[:],3000,post,&trace))
	rows[0].bucket="unpushed"
	header.inventory_revision=3
	testing.expect(t,!wd_report_tick(&r,header,rows[:],3100,post,&trace))
	rows[0].bucket="uncommitted"
	header.inventory_revision=8
	r.want_full=true
	testing.expect(t,!wd_report_tick(&r,header,rows[:],4000,post,&trace))
	testing.expect(t,wd_report_tick(&r,header,rows[:],5100,post,&trace))
	testing.expect(t,wd_report_tick(&r,header,rows[:],7100,post,&trace))
	testing.expect_value(t,trace.attempts,4)
}

@(test)
test_wd_fixture_remote_buckets_and_integration_causes :: proc(t: ^testing.T) {
	f: WD_Fixture
	defer wd_fixture_close(&f)
	if !wd_fixture_open(&f,t) do return
	g := WD_Git{run=wd_fixture_run,user=&f}
	base := wd_fixture_cmd(&f,"rev-parse","HEAD")
	_ = wd_fixture_cmd(&f,"update-ref","refs/heimdall/remotes/fixture/main",base)
	_ = wd_fixture_cmd(&f,"switch","-c","ticket")
	row, _ := wd_fixture_scan(&f,g,{},"ticket",base)
	testing.expect_value(t,row.bucket,"no_work")
	testing.expect(t,os.write_entire_file(fmt.tprintf("%s/dirty",f.path),[]byte{1})==nil)
	row, _ = wd_fixture_scan(&f,g,{},"ticket",base)
	testing.expect_value(t,row.bucket,"uncommitted")
	_ = os.remove(fmt.tprintf("%s/dirty",f.path))
	row, _ = wd_fixture_scan(&f,g,{},"missing",base)
	testing.expect_value(t,row.bucket,"unknown")
	wd_fixture_edit(&f,"delivered","ticket")
	head := wd_fixture_cmd(&f,"rev-parse","HEAD")
	row, _ = wd_fixture_scan(&f,g,{},"ticket",base)
	testing.expect_value(t,row.bucket,"unpushed")
	row, _ = wd_fixture_scan(&f,g,{},"ticket",base,true)
	testing.expect_value(t,row.cause,"push_rejected")
	_ = wd_fixture_cmd(&f,"update-ref","refs/heimdall/remotes/fixture/ticket",head)
	row, _ = wd_fixture_scan(&f,g,{},"ticket",base)
	testing.expect_value(t,row.bucket,"not_landed")
	testing.expect(t,!row.landed_local)
	_ = wd_fixture_cmd(&f,"update-ref","refs/heads/main",head)
	row, _ = wd_fixture_scan(&f,g,{},"ticket",base)
	testing.expect_value(t,row.bucket,"not_landed")
	testing.expect(t,row.landed_local)
	_ = wd_fixture_cmd(&f,"update-ref","refs/heads/main",base)
	row, _ = wd_fixture_scan(&f,g,{},"ticket","aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa")
	testing.expect_value(t,row.cause,"wrong_base")
	_ = wd_fixture_cmd(&f,"switch","main")
	wd_fixture_edit(&f,"independent","destination")
	main := wd_fixture_cmd(&f,"rev-parse","HEAD")
	_ = wd_fixture_cmd(&f,"update-ref","refs/heimdall/remotes/fixture/main",main)
	row, _ = wd_fixture_scan(&f,g,{},"ticket",base)
	testing.expect_value(t,row.bucket,"needs_integration")
	testing.expect_value(t,row.cause,"diverged")
	row, _ = wd_fixture_scan(&f,g,{},"ticket",head)
	testing.expect_value(t,row.cause,"")
	// The supplied base exists but is not part of the destination ancestry.
	other := wd_fixture_history(&f,base,"lost-base",1)
	row, _ = wd_fixture_scan(&f,g,{},"ticket",other)
	testing.expect_value(t,row.cause,"stale_base")
	wd_fixture_edit(&f,"delivered","different")
	main = wd_fixture_cmd(&f,"rev-parse","HEAD")
	_ = wd_fixture_cmd(&f,"update-ref","refs/heimdall/remotes/fixture/main",main)
	row, _ = wd_fixture_scan(&f,g,{},"ticket",base)
	testing.expect_value(t,row.cause,"conflict")
	_ = wd_fixture_cmd(&f,"update-ref","refs/heimdall/remotes/fixture/main",head)
	row, _ = wd_fixture_scan(&f,g,{},"ticket",base)
	testing.expect_value(t,row.bucket,"landed")
	repo, ok := wd_read_repo(g,f.path,"origin/main","jj",{remote_url_norm="https://example.invalid/repo",provider="jj"})
	testing.expect(t,ok)
	row, _ = wd_scan_ref(g,{},&repo,{task_id="t",branch="ticket",base_sha=base},false,false)
	testing.expect_value(t,row.bucket,"unknown")
}

@(test)
test_wd_fixture_merge_squash_rebase_and_cherry_pick_containment :: proc(t: ^testing.T) {
	f: WD_Fixture
	defer wd_fixture_close(&f)
	if !wd_fixture_open(&f,t) do return
	g := WD_Git{run=wd_fixture_run,user=&f}
	base := wd_fixture_cmd(&f,"rev-parse","main")
	_ = wd_fixture_cmd(&f,"switch","-c","ticket")
	wd_fixture_edit(&f,"part-a","first")
	h1 := wd_fixture_cmd(&f,"rev-parse","HEAD")
	wd_fixture_edit(&f,"part-b","second")
	head := wd_fixture_cmd(&f,"rev-parse","HEAD")
	_ = wd_fixture_cmd(&f,"switch","main")
	wd_fixture_edit(&f,"main-only","unrelated")
	dest := wd_fixture_cmd(&f,"rev-parse","HEAD")
	for kind in ([]string{"merge","squash","rebase","pick"}) {
		_ = wd_fixture_cmd(&f,"switch","-C",kind,dest)
		switch kind {
		case "merge": _=wd_fixture_cmd(&f,"merge","--no-ff","--no-edit","ticket")
		case "squash":
			_=wd_fixture_cmd(&f,"merge","--squash","ticket")
			_=wd_fixture_cmd(&f,"commit","-m","squash")
		case "rebase":
			_=wd_fixture_cmd(&f,"switch","-C",kind,head)
			_=wd_fixture_cmd(&f,"rebase","--onto",dest,base)
		case "pick": _=wd_fixture_cmd(&f,"cherry-pick",h1,head)
		}
		tip := wd_fixture_cmd(&f,"rev-parse","HEAD")
		pair, ok := wd_git_pair(g,f.path,head,tip,"")
		testing.expectf(t,ok,"could not classify %s",kind)
		testing.expect_value(t,pair.match,WD_Match.ancestor if kind=="merge" else WD_Match.tree)
		if kind=="pick" || kind=="squash" {
			legacy := g
			legacy.degraded=true
			old, old_ok := wd_git_pair(legacy,f.path,head,tip,"")
			testing.expect(t,old_ok)
			testing.expect_value(t,old.match,WD_Match.patch if kind=="pick" else WD_Match.none)
		}
	}
	testing.expect(t,!wd_git_supports_merge_tree("git version 2.37.9"))
	testing.expect(t,wd_git_supports_merge_tree("git version 2.38.0"))
}

@(test)
test_wd_inventory_driver_paginates_missing_refs_and_reconnects_full :: proc(t: ^testing.T) {
	f: WD_Fixture
	defer wd_fixture_close(&f)
	if !wd_fixture_open(&f,t) do return
	Trace :: struct { fixture: ^WD_Fixture, posts: int, delta: bool }
	trace := Trace{fixture=&f}
	inventory :: proc(user: rawptr, since: i64, cursor: string) -> (domain.Work_Inventory, bool) {
		s := (^Trace)(user)
		item := domain.Work_Inventory_Item{directory_id="d",task_id="t",branch="missing",manual=true}
		rows := make([]domain.Work_Inventory_Item,1,context.temp_allocator)
		rows[0]=item
		if since==0 do return {},false
		if s.delta && since==2 {
			rows[0].removed=true
			return {inventory_revision=3,items=rows},true
		}
		if since!=-1 do return {},false
		if cursor=="" do return {inventory_revision=2,items=rows,next_cursor="last"},true
		rows[0]={directory_id="d",path=s.fixture.path,destination_ref="main",vcs_kind="git"}
		return {inventory_revision=2,items=rows},true
	}
	post :: proc(user: rawptr, report: domain.Work_Report) -> bool {
		s := (^Trace)(user)
		t := s.fixture.t
		s.posts+=1
		testing.expect_value(t,report.inventory_revision,i64(2))
		testing.expect_value(t,report.kind,"full_snapshot")
		if testing.expect_value(t,len(report.rows),1) {
			testing.expect_value(t,report.rows[0].branch,"missing")
			testing.expect_value(t,report.rows[0].bucket,"unknown")
		}
		return true
	}
	engine := WD_Engine{
		git={run=wd_fixture_run,user=&f},cache=wd_cache_open(":memory:"),
		post=post,inventory=inventory,user=&trace,fetch_ms=WD_FETCH_DEFAULT_MS,
		dirs=make(map[string]^WD_Directory),fetches=make(map[string]^WD_Fetch),
	}
	defer wd_engine_destroy(&engine)
	if !testing.expect(t,wd_inventory_load(&engine,true)) do return
	wd_engine_tick(&engine,1000,10_000)
	testing.expect_value(t,trace.posts,1)
	wd_engine_tick(&engine,3100,12_000)
	testing.expect_value(t,trace.posts,1)
	if !testing.expect(t,wd_inventory_load(&engine,true)) do return
	wd_engine_tick(&engine,5100,14_000)
	testing.expect_value(t,trace.posts,2)
	trace.delta=true
	if !testing.expect(t,wd_inventory_load(&engine,false)) do return
	testing.expect_value(t,engine.revision,i64(3))
	testing.expect_value(t,len(engine.dirs["d"].refs),0)
	wd_engine_tick(&engine,7400,16_000)
	testing.expect_value(t,trace.posts,2)
}

@(test)
test_wd_remote_identity_never_reports_credentials_or_local_paths :: proc(t: ^testing.T) {
	for example in ([][2]string{
		{"https://name:secret@Example.INVALID/org/repo.git?access=secret#token","https://example.invalid/org/repo"},
		{"git@Example.INVALID:org/repo.git","ssh://example.invalid/org/repo"},
		{"file:///home/fixture/repo",""},
		{"/home/fixture/repo",""},
		{"ext::/bin/not-git",""},
	}) {
		testing.expect_value(t,wd_normalize_remote(example[0]),example[1])
	}
}

@(test)
test_wd_CX_B1_complete_cold_observation_four_git_calls :: proc(t: ^testing.T) {
	f: WD_Fixture
	defer wd_fixture_close(&f)
	if !wd_fixture_open(&f,t) do return
	base := wd_fixture_cmd(&f,"rev-parse","HEAD")
	_ = wd_fixture_cmd(&f,"switch","-c","ticket")
	wd_fixture_edit(&f,"ticket-file","ticket")
	head := wd_fixture_cmd(&f,"rev-parse","HEAD")
	wd_fixture_edit(&f,"upstream-file","already pushed")
	upstream := wd_fixture_cmd(&f,"rev-parse","HEAD")
	_ = wd_fixture_cmd(&f,"switch","main")
	wd_fixture_edit(&f,"local-file","local only")
	_ = wd_fixture_cmd(&f,"switch","-c","destination")
	wd_fixture_edit(&f,"remote-file","remote only")
	remote := wd_fixture_cmd(&f,"rev-parse","HEAD")
	_ = wd_fixture_cmd(&f,"update-ref","refs/heads/ticket",head)
	_ = wd_fixture_cmd(&f,"update-ref","refs/heimdall/remotes/fixture/main",remote)
	_ = wd_fixture_cmd(&f,"update-ref","refs/heimdall/remotes/fixture/ticket",upstream)
	_ = wd_fixture_cmd(&f,"config","remote.origin.url","https://example.invalid/repo")
	_ = wd_fixture_cmd(&f,"config","remote.origin.fetch","+refs/heads/*:refs/remotes/origin/*")
	_ = wd_fixture_cmd(&f,"config","branch.ticket.remote","origin")
	_ = wd_fixture_cmd(&f,"config","branch.ticket.merge","refs/heads/ticket")
	for mode in 0..<3 {
		g := WD_Git{run=wd_fixture_run,user=&f,degraded=mode==0,single_merge=mode==1}
		cache := wd_cache_open(":memory:")
		defer wd_cache_close(&cache)
		repo, ok := wd_read_repo(g,f.path,"origin/main","git",{remote_url_norm="https://example.invalid/repo",provider="git"},source=WD_Origin{namespace=WD_FIXTURE_NAMESPACE},use_remote=true)
		if !testing.expect(t,ok) do return
		testing.expect_value(t,repo.refs[WD_FIXTURE_NAMESPACE+"ticket"].sha,upstream)
		item := domain.Work_Inventory_Item{directory_id="dir",task_id="task",branch="ticket",base_sha=base}
		f.calls=0
		row, _ := wd_scan_ref(g,cache,&repo,item,false,false)
		testing.expect_value(t,row.cause,"diverged")
		testing.expect_value(t,f.calls,4)
		f.calls=0
		again, warm := wd_scan_ref(g,cache,&repo,item,false,false)
		testing.expect_value(t,again,row)
		// The modes without a batched merge fill diffstat on a warm scan
		// instead of exceeding the four-call cold classification budget.
		testing.expect_value(t,f.calls,1 if mode<2 else 0)
		_, stats_known := warm.diffstat.?
		testing.expect(t,stats_known)
	}
}

@(test)
test_wd_push_rejection_is_fenced_to_attempted_head :: proc(t: ^testing.T) {
	f: WD_Fixture
	defer wd_fixture_close(&f)
	if !wd_fixture_open(&f,t) do return
	head := wd_fixture_cmd(&f,"rev-parse","HEAD")
	g := WD_Git{run=wd_fixture_run,user=&f}
	_ = wd_fixture_cmd(&f,"update-ref","refs/heimdall/remotes/fixture/main",head)
	_ = wd_fixture_cmd(&f,"switch","-c","ticket")
	wd_fixture_edit(&f,"before-rejection","committed")
	attempted := wd_fixture_cmd(&f,"rev-parse","HEAD")
	testing.expect(t,wd_git_push_non_ff(" ! [rejected] main -> main (non-fast-forward)\n"))
	testing.expect(t,wd_git_push_non_ff(" ! [rejected] main -> main (fetch first)\n"))
	testing.expect(t,!wd_git_push_non_ff("fatal: Authentication failed\n"))
	bridge_work_delivery_note_push(f.path,attempted,true)
	defer bridge_work_delivery_note_push(f.path,attempted,false)
	row, _ := wd_fixture_scan(&f,g,{},"ticket",head)
	testing.expect_value(t,row.cause,"push_rejected")
	wd_fixture_edit(&f,"new-head","later change")
	row, _ = wd_fixture_scan(&f,g,{},"ticket",head)
	testing.expect_value(t,row.bucket,"unpushed")
	testing.expect_value(t,row.cause,"")
}

WD_Origin_Trace :: struct {
	t: ^testing.T,
	origin_a, origin_b, sha_a, sha_b: string,
	saw_a, saw_b, changed: bool,
}

wd_fixture_origin_alias :: proc(f: ^WD_Fixture, url, path: string) {
	// An exact insteadOf rule makes the real Git fetch local and hermetic.
	_ = wd_fixture_cmd(f,"config",fmt.tprintf("url.file://%s.insteadOf",path),url)
}

wd_fixture_inventory_engine :: proc(f: ^WD_Fixture, post: WD_Post, user: rawptr) -> WD_Engine {
	return {
		git={run=wd_fixture_run,user=f},cache=wd_cache_open(":memory:"),
		post=post,user=user,fetch_ms=WD_FETCH_DEFAULT_MS,
		dirs=make(map[string]^WD_Directory),fetches=make(map[string]^WD_Fetch),
	}
}

@(test)
test_wd_path_scope_reports_local_worktree_head_without_false_landed :: proc(t: ^testing.T) {
	wd_expect_head_only_path_report(t,false)
}

@(test)
test_wd_path_scope_reports_local_head_with_empty_origin :: proc(t: ^testing.T) {
	wd_expect_head_only_path_report(t,true)
}

wd_expect_head_only_path_report :: proc(t: ^testing.T, empty_origin: bool) {
	f: WD_Fixture
	defer wd_fixture_close(&f)
	if !wd_fixture_open(&f,t) do return
	url: string
	if empty_origin {
		bare := fmt.tprintf("%s/origin.git",f.path)
		_ = wd_fixture_cmd(&f,"init","--bare","-b","main",bare)
		url="https://example.invalid/empty"
		wd_fixture_origin_alias(&f,url,bare)
		_ = wd_fixture_cmd(&f,"remote","add","origin",url)
	}
	base := wd_fixture_cmd(&f,"rev-parse","refs/heads/main")
	head := wd_fixture_history(&f,base,"ticket/path",1)
	linked := fmt.tprintf("%s/linked-task",f.path)
	_ = wd_fixture_cmd(&f,"worktree","add",linked,"ticket/path")
	if !testing.expect(t,wd_sha(head) && head!=base) do return

	Trace :: struct { t: ^testing.T, base, head, url: string, reports: int }
	trace := Trace{t=t,base=base,head=head,url=url}
	post :: proc(user: rawptr, report: domain.Work_Report) -> bool {
		s := (^Trace)(user)
		s.reports+=1
		testing.expect_value(s.t,report.destination_ref,"")
		testing.expect_value(s.t,report.repo.remote_url_norm,s.url)
		testing.expect_value(s.t,report.repo.root_sha,s.base if s.url=="" else "")
		_, has_tip := report.origin_tip.?
		testing.expect(s.t,!has_tip)
		if !testing.expect_value(s.t,len(report.rows),1) do return false
		row := report.rows[0]
		testing.expect_value(s.t,row.head_sha,s.head)
		testing.expect_value(s.t,row.dest_sha,"")
		testing.expect_value(s.t,row.bucket,"unknown")
		return true
	}
	e := wd_fixture_inventory_engine(&f,post,&trace)
	defer wd_engine_destroy(&e)
	scope :: domain.WORK_PATH_SCOPE_PREFIX+"41:chain_a"
	wd_inventory_apply(&e,{
		{directory_id=scope,path=linked,vcs_kind="git"},
		{directory_id=scope,task_id="task_a",branch="ticket/path",base_sha=base,manual=true},
	},true)
	wd_engine_tick(&e,1000,10_000)
	testing.expect_value(t,trace.reports,1)
	if empty_origin {
		d := e.dirs[scope]
		testing.expect(t,d.origin_verified)
		testing.expect_value(t,d.fetch.attempts,1)
	}
	testing.expect_value(t,f.fetch_calls,0)
}

@(test)
test_wd_same_path_origin_change_fences_pending_report_and_tip :: proc(t: ^testing.T) {
	f, a, b: WD_Fixture
	defer wd_fixture_close(&f)
	defer wd_fixture_close(&a)
	defer wd_fixture_close(&b)
	if !wd_fixture_open(&f,t) || !wd_fixture_open(&a,t) || !wd_fixture_open(&b,t) do return
	wd_fixture_edit(&a,"from-a","origin A")
	wd_fixture_edit(&b,"from-b","origin B")
	origin_a, origin_b := "https://example.invalid/first","https://example.invalid/second"
	trace := WD_Origin_Trace{t=t,origin_a=origin_a,origin_b=origin_b,
		sha_a=wd_fixture_cmd(&a,"rev-parse","HEAD"),sha_b=wd_fixture_cmd(&b,"rev-parse","HEAD")}
	wd_fixture_origin_alias(&f,origin_a,a.path)
	wd_fixture_origin_alias(&f,origin_b,b.path)
	_ = wd_fixture_cmd(&f,"remote","add","origin",origin_a)
	post :: proc(user: rawptr, report: domain.Work_Report) -> bool {
		s := (^WD_Origin_Trace)(user)
		if s.changed {
			testing.expect_value(s.t,report.repo.remote_url_norm,s.origin_b)
			for row in report.rows do testing.expect(s.t,row.dest_sha!=s.sha_a)
		}
		if tip, set := report.origin_tip.?; set {
			switch report.repo.remote_url_norm {
			case s.origin_a:
				testing.expect_value(s.t,tip.sha,s.sha_a)
				s.saw_a=true
				return false // leave A's exact report pending when origin changes
			case s.origin_b:
				testing.expect_value(s.t,tip.sha,s.sha_b)
				s.saw_b=true
			case: testing.expect(s.t,false,"unexpected repo")
			}
		}
		return true
	}
	e := wd_fixture_inventory_engine(&f,post,&trace)
	defer wd_engine_destroy(&e)
	wd_inventory_apply(&e,{
		{directory_id="d",path=f.path,destination_ref="origin/main",vcs_kind="git"},
		{directory_id="d",task_id="t",branch="main",manual=true},
	},true)
	wd_engine_tick(&e,1000,10_000)
	wd_engine_tick(&e,4100,13_000)
	if !testing.expect(t,trace.saw_a && e.dirs["d"].reporter.pending.kind!="") do return
	trace.changed=true
	_ = wd_fixture_cmd(&f,"remote","set-url","origin",origin_b)
	wd_engine_tick(&e,7100,16_000)
	// A's private refs still exist. Neither those refs nor A's pending body
	// should be sent while waiting for the next regular fetch.
	testing.expect_value(t,f.fetch_calls,1)
	testing.expect(t,!trace.saw_b)
	wd_engine_tick(&e,310_000,319_000)
	wd_engine_tick(&e,313_000,322_000)
	testing.expect(t,trace.saw_b)
	testing.expect_value(t,f.fetch_calls,2)
}

@(test)
test_wd_CX_B7_engine_shares_fetch_across_linked_worktrees :: proc(t: ^testing.T) {
	f, origin: WD_Fixture
	defer wd_fixture_close(&f)
	defer wd_fixture_close(&origin)
	if !wd_fixture_open(&f,t) || !wd_fixture_open(&origin,t) do return
	url := "https://example.invalid/clone"
	wd_fixture_origin_alias(&f,url,origin.path)
	_ = wd_fixture_cmd(&f,"remote","add","origin",url)
	_ = wd_fixture_cmd(&origin,"branch","secondary")
	_ = wd_fixture_cmd(&origin,"branch","unrelated")
	linked := fmt.tprintf("%s/linked",f.path)
	_ = wd_fixture_cmd(&f,"worktree","add","-b","linked",linked)
	e := wd_fixture_inventory_engine(&f,proc(_: rawptr,_: domain.Work_Report)->bool{return true},nil)
	defer wd_engine_destroy(&e)
	wd_inventory_apply(&e,{
		{directory_id="primary",path=f.path,destination_ref="origin/main",vcs_kind="git"},
		{directory_id="linked",path=linked,destination_ref="origin/secondary",vcs_kind="git"},
	},true)
	wd_engine_tick(&e,1000,10_000)
	wd_engine_tick(&e,4100,13_000)
	testing.expect_value(t,f.fetch_calls,1)
	testing.expect_value(t,len(f.last_refspecs),2)
	for spec in f.last_refspecs {
		testing.expect(t,strings.has_prefix(spec,"+refs/heads/main:") ||
			strings.has_prefix(spec,"+refs/heads/secondary:"))
		testing.expect(t,!strings.contains(spec,"*"))
	}
	testing.expect(t,e.dirs["primary"].fetch==e.dirs["linked"].fetch)
	head := wd_fixture_cmd(&origin,"rev-parse","HEAD")
	testing.expect_value(t,e.dirs["primary"].tip.sha,head)
	testing.expect_value(t,e.dirs["linked"].tip.sha,head)
	// A remap during the interval must not reset the physical clone's cooldown.
	wd_inventory_apply(&e,{},true)
	wd_engine_tick(&e,10_000,19_000)
	wd_inventory_apply(&e,{{directory_id="remapped",path=linked,destination_ref="origin/main",vcs_kind="git"}},true)
	wd_engine_tick(&e,210_000,219_000)
	testing.expect_value(t,f.fetch_calls,1)
	wd_fixture_edit(&origin,"fast-forward","origin advanced")
	next_head := wd_fixture_cmd(&origin,"rev-parse","HEAD")
	wd_engine_tick(&e,310_000,319_000)
	testing.expect_value(t,f.fetch_calls,2)
	testing.expect_value(t,e.dirs["remapped"].tip.sha,next_head)
	fetched_at := strings.clone(e.dirs["remapped"].tip.fetched_at,context.temp_allocator)
	wd_engine_tick(&e,620_000,629_000)
	testing.expect_value(t,f.fetch_calls,3)
	testing.expect_value(t,e.dirs["remapped"].tip.sha,next_head)
	testing.expect(t,e.dirs["remapped"].tip.fetched_at!=fetched_at)
}

@(test)
test_wd_origin_change_inside_fetch_discards_unbound_result :: proc(t: ^testing.T) {
	f, a, b: WD_Fixture
	defer wd_fixture_close(&f)
	defer wd_fixture_close(&a)
	defer wd_fixture_close(&b)
	if !wd_fixture_open(&f,t) || !wd_fixture_open(&a,t) || !wd_fixture_open(&b,t) do return
	wd_fixture_edit(&b,"only-b","target")
	Race :: struct {
		fixture: ^WD_Fixture,
		next, sha: string,
		swapped, posted_tip: bool,
		posts: int,
	}
	first, second := "https://example.invalid/before","https://example.invalid/after"
	race := Race{fixture=&f,next=second,sha=wd_fixture_cmd(&b,"rev-parse","HEAD")}
	wd_fixture_origin_alias(&f,first,a.path)
	wd_fixture_origin_alias(&f,second,b.path)
	_ = wd_fixture_cmd(&f,"remote","add","origin",first)
	run :: proc(user: rawptr, argv: []string, timeout: time.Duration, input: string) -> (string,int) {
		r := (^Race)(user)
		if !r.swapped && len(argv)>3 && argv[3]=="fetch" {
			r.swapped=true
			_ = wd_fixture_cmd(r.fixture,"remote","set-url","origin",r.next)
		}
		return wd_fixture_run(r.fixture,argv,timeout,input)
	}
	post :: proc(user: rawptr, report: domain.Work_Report) -> bool {
		r := (^Race)(user)
		r.posts+=1
		testing.expect_value(r.fixture.t,report.repo.remote_url_norm,r.next)
		if tip, set := report.origin_tip.?; set {
			testing.expect_value(r.fixture.t,tip.sha,r.sha)
			r.posted_tip=true
		}
		return true
	}
	e := wd_fixture_inventory_engine(&f,post,&race)
	e.git.run,e.git.user=run,&race
	defer wd_engine_destroy(&e)
	wd_inventory_apply(&e,{{directory_id="d",path=f.path,destination_ref="origin/main",vcs_kind="git"}},true)
	wd_engine_tick(&e,1000,10_000)
	testing.expect(t,race.swapped)
	testing.expect_value(t,f.fetch_calls,1)
	testing.expect_value(t,race.posts,0)
	wd_engine_tick(&e,4100,13_000)
	testing.expect(t,!race.posted_tip)
	wd_engine_tick(&e,310_000,319_000)
	testing.expect_value(t,f.fetch_calls,2)
	testing.expect(t,race.posted_tip)
}

@(test)
test_wd_successful_fetch_cannot_attest_missing_or_excluded_dest :: proc(t: ^testing.T) {
	for missing in ([]bool{true,false}) {
		f, a, b: WD_Fixture
		defer wd_fixture_close(&f)
		defer wd_fixture_close(&a)
		defer wd_fixture_close(&b)
		if !wd_fixture_open(&f,t) || !wd_fixture_open(&a,t) || !wd_fixture_open(&b,t) do return
		wd_fixture_edit(&a,"a","old main")
		wd_fixture_edit(&b,"b","new origin")
		if missing do _=wd_fixture_cmd(&b,"branch","-m","trunk")
		else do _=wd_fixture_cmd(&b,"branch","trunk")
		a_url,b_url := "https://example.invalid/previous","https://example.invalid/current"
		wd_fixture_origin_alias(&f,a_url,a.path)
		wd_fixture_origin_alias(&f,b_url,b.path)
		_ = wd_fixture_cmd(&f,"remote","add","origin",a_url)
		Trace :: struct { t: ^testing.T, old_url, new_url, old_sha: string, saw_old, saw_new: bool }
		trace := Trace{t,a_url,b_url,wd_fixture_cmd(&a,"rev-parse","main"),false,false}
		post :: proc(user: rawptr, report: domain.Work_Report) -> bool {
			s := (^Trace)(user)
			if report.repo.remote_url_norm==s.old_url {
				if tip, set := report.origin_tip.?; set {
					s.saw_old=true
					testing.expect_value(s.t,tip.sha,s.old_sha)
				}
			}
			if report.repo.remote_url_norm==s.new_url {
				s.saw_new=true
				testing.expect(s.t,report.origin_tip==nil,"a successful fetch alone is not evidence for origin/main")
				if testing.expect_value(s.t,len(report.rows),1) {
					testing.expect_value(s.t,report.rows[0].dest_sha,"")
					testing.expect_value(s.t,report.rows[0].bucket,"unknown")
				}
			}
			return true
		}
		e := wd_fixture_inventory_engine(&f,post,&trace)
		defer wd_engine_destroy(&e)
		wd_inventory_apply(&e,{
			{directory_id="d",path=f.path,destination_ref="origin/main",vcs_kind="git"},
			{directory_id="d",task_id="t",branch="trunk",manual=true},
		},true)
		_ = wd_fixture_cmd(&f,"fetch","origin")
		f.fetch_calls=0
		wd_engine_tick(&e,1000,10_000)
		if !testing.expect(t,trace.saw_old) do return
		_ = wd_fixture_cmd(&f,"remote","set-url","origin",b_url)
		if !missing do _=wd_fixture_cmd(&f,"config","--add","remote.origin.fetch","^refs/heads/main")
		wd_engine_tick(&e,310_000,319_000)
		testing.expect(t,trace.saw_new)
		testing.expect_value(t,f.fetch_calls,2)
		testing.expect(t,!e.dirs["d"].fetch.failed)
		testing.expect_value(t,len(f.last_refspecs),1)
		if len(f.last_refspecs)==1 do testing.expect(t,strings.has_prefix(f.last_refspecs[0],"+refs/heads/trunk:"))
		testing.expect_value(t,wd_fixture_cmd(&f,"rev-parse","refs/remotes/origin/main"),trace.old_sha)
	}
}

@(test)
test_wd_CX_B3_engine_startup_reopens_matching_disk_comparisons :: proc(t: ^testing.T) {
	f: WD_Fixture
	defer wd_fixture_close(&f)
	if !wd_fixture_open(&f,t) do return
	base := wd_fixture_cmd(&f,"rev-parse","main")
	_ = wd_fixture_cmd(&f,"switch","-c","ticket")
	wd_fixture_edit(&f,"work","delta")
	path := fmt.tprintf("%s/.git/startup-cache.sqlite",f.path)
	linked := fmt.tprintf("%s/linked",f.path)
	// Keep the nested fixture checkout out of the primary worktree's status.
	testing.expect(t,os.write_entire_file_from_string(fmt.tprintf("%s/.git/info/exclude",f.path),"/linked/\n")==nil)
	_ = wd_fixture_cmd(&f,"worktree","add",linked,"main")
	items := [?]domain.Work_Inventory_Item{
		{directory_id="d",path=f.path,destination_ref="main",vcs_kind="git"},
		{directory_id="d",task_id="t",branch="ticket",manual=true,base_sha=base},
	}
	post :: proc(_: rawptr, _: domain.Work_Report) -> bool { return true }
	for generation in 0..<3 {
		if generation==2 do items[0].path=linked
		e := wd_fixture_inventory_engine(&f,post,nil)
		defer wd_engine_destroy(&e)
		wd_cache_close(&e.cache)
		e.cache=wd_cache_open(path)
		f.comparison_calls,f.diffstat_calls=0,0
		wd_inventory_apply(&e,items[:],true)
		wd_engine_tick(&e,1000,10_000)
		testing.expect_value(t,e.dirs["d"].refs[WD_Key{"t","ticket"}].observation.bucket,"unpushed")
		testing.expect_value(t,f.comparison_calls,0 if generation==1 else 2)
		testing.expect_value(t,f.diffstat_calls,0 if generation==1 else 1)
	}
}

@(test)
test_wd_origin_change_matrix_uses_only_private_push_and_destination_refs :: proc(t: ^testing.T) {
	Case :: struct { name: string, tracked, present, excluded, rewrite: bool }
	for example in ([]Case{
		{"untracked absent",false,false,false,false},
		{"tracked absent",true,false,false,false},
		{"untracked present",false,true,false,false},
		{"untracked excluded",false,false,true,false},
		{"tracked excluded after transport rewrite",true,false,true,true},
	}) {
		f, a, b: WD_Fixture
		defer wd_fixture_close(&f)
		defer wd_fixture_close(&a)
		defer wd_fixture_close(&b)
		if !wd_fixture_open(&f,t) || !wd_fixture_open(&a,t) || !wd_fixture_open(&b,t) do return
		a_url,b_url := "https://example.invalid/a","https://example.invalid/b"
		if example.rewrite do b_url=a_url
		wd_fixture_origin_alias(&f,a_url,a.path)
		_ = wd_fixture_cmd(&f,"remote","add","origin",a_url)
		base := wd_fixture_cmd(&f,"rev-parse","main")
		_ = wd_fixture_cmd(&f,"switch","-c","ticket")
		wd_fixture_edit(&f,"ticket-file","ticket")
		head := wd_fixture_cmd(&f,"rev-parse","HEAD")
		for remote in ([]^WD_Fixture{&a,&b}) {
			_ = wd_fixture_cmd(&f,"push",remote.path,fmt.tprintf("%s:refs/heads/shared",base))
		}
		_ = wd_fixture_cmd(&f,"push",a.path,"ticket")
		if example.present || example.excluded do _=wd_fixture_cmd(&f,"push",b.path,"ticket")
		// Plant stale user refs in the clone, including a misleading remote
		// default. They must remain untouched through every engine fetch.
		_ = wd_fixture_cmd(&f,"fetch","origin")
		user_fetch_head := wd_fixture_cmd(&f,"rev-parse","FETCH_HEAD")
		_ = wd_fixture_cmd(&f,"symbolic-ref","refs/remotes/origin/HEAD","refs/remotes/origin/ticket")
		if example.tracked {
			_ = wd_fixture_cmd(&f,"config","branch.ticket.remote","origin")
			_ = wd_fixture_cmd(&f,"config","branch.ticket.merge","refs/heads/ticket")
		}
		post :: proc(_: rawptr, _: domain.Work_Report) -> bool { return true }
		e := wd_fixture_inventory_engine(&f,post,nil)
		defer wd_engine_destroy(&e)
		wd_inventory_apply(&e,{
			{directory_id="d",path=f.path,destination_ref="origin/shared",vcs_kind="git"},
			{directory_id="d",task_id="t",branch="ticket",manual=true,base_sha=base},
		},true)
		d := e.dirs["d"]
		ref := d.refs[WD_Key{"t","ticket"}]
		wd_engine_tick(&e,1000,10_000)
		testing.expect_value(t,d.tip.sha,base)
		testing.expect_value(t,ref.observation.bucket,"not_landed")
		a_source, _ := wd_read_origin(e.git,f.path)
		testing.expect_value(t,wd_fixture_cmd(&f,"rev-parse",fmt.tprintf("%sticket",a_source.namespace)),head)

		if example.rewrite {
			_ = wd_fixture_cmd(&f,"config","--unset-all",fmt.tprintf("url.file://%s.insteadOf",a.path))
		}
		wd_fixture_origin_alias(&f,b_url,b.path)
		_ = wd_fixture_cmd(&f,"remote","set-url","origin",b_url)
		if example.excluded do _=wd_fixture_cmd(&f,"config","--add","remote.origin.fetch","^refs/heads/ticket")
		d.needs_scan=true // Model the debounced config event deterministically.
		wd_engine_tick(&e,4000,13_000)
		testing.expect_value(t,d.tip.sha,"")
		testing.expect_value(t,ref.observation.bucket,"unknown")
		wd_engine_tick(&e,310_000,319_000)
		expected := "not_landed" if example.present else "unpushed"
		testing.expectf(t,d.tip.sha==base && ref.observation.bucket==expected,"%s: expected %s with witnessed destination: %v",example.name,expected,ref.observation)
		testing.expect(t,!d.fetch.failed)
		testing.expect_value(t,wd_fixture_cmd(&f,"rev-parse","refs/remotes/origin/ticket"),head)
		if !example.rewrite do testing.expect_value(t,wd_fixture_cmd(&f,"rev-parse",fmt.tprintf("%sticket",a_source.namespace)),head)
		testing.expect_value(t,wd_fixture_cmd(&f,"symbolic-ref","refs/remotes/origin/HEAD"),"refs/remotes/origin/ticket")

		if example.excluded do _=wd_fixture_cmd(&f,"config","--unset-all","remote.origin.fetch","^\\^refs/heads/ticket$")
		else if !example.present do _=wd_fixture_cmd(&f,"push",b.path,"ticket")
		wd_engine_tick(&e,620_000,629_000)
		testing.expect_value(t,ref.observation.bucket,"not_landed")
		current, _ := wd_read_origin(e.git,f.path)
		private_ticket := fmt.tprintf("%sticket",current.namespace)
		testing.expect_value(t,wd_fixture_cmd(&f,"rev-parse",private_ticket),head)

		// An unchanged fetch still witnesses the exact same private OID.
		wd_engine_tick(&e,930_000,939_000)
		testing.expect_value(t,ref.observation.bucket,"not_landed")
		testing.expect_value(t,wd_fixture_cmd(&f,"rev-parse",private_ticket),head)

		// An unavailable transport may preserve the last observation but
		// must mark it stale and never advance the successful-fetch time.
		before := strings.clone(d.tip.fetched_at,context.temp_allocator)
		f.fail_fetch=true
		wd_engine_tick(&e,1_240_000,1_249_000)
		f.fail_fetch=false
		testing.expect(t,d.fetch.failed)
		testing.expect_value(t,ref.observation.bucket,"not_landed")
		testing.expect(t,ref.observation.stale_base_possible)
		testing.expect_value(t,d.tip.fetched_at,before)

		// A force-pushed branch is not pushed unless the new OID matches.
		_ = wd_fixture_cmd(&f,"push",b.path,fmt.tprintf("+%s:refs/heads/ticket",base))
		wd_engine_tick(&e,1_550_000,1_559_000)
		testing.expect_value(t,ref.observation.bucket,"unpushed")
		testing.expect(t,!ref.observation.stale_base_possible)
		testing.expect_value(t,wd_fixture_cmd(&f,"rev-parse",private_ticket),base)

		_ = wd_fixture_cmd(&b,"branch","-D","ticket")
		wd_engine_tick(&e,1_860_000,1_869_000)
		testing.expect_value(t,d.tip.sha,base)
		testing.expect_value(t,ref.observation.bucket,"unpushed")
		_, code := wd_git_call(e.git,f.path,{"show-ref","--verify","--quiet",private_ticket})
		testing.expect_value(t,code,1)
		testing.expect_value(t,wd_fixture_cmd(&f,"rev-parse","refs/remotes/origin/ticket"),head)
		testing.expect_value(t,wd_fixture_cmd(&f,"rev-parse","FETCH_HEAD"),user_fetch_head)
		testing.expect_value(t,f.fetch_calls,8) // one seed, six successes, one real fetch failure

	}
}

@(test)
test_wd_proposes_only_current_private_remote_default :: proc(t: ^testing.T) {
	f, origin: WD_Fixture
	defer wd_fixture_close(&f)
	defer wd_fixture_close(&origin)
	if !wd_fixture_open(&f,t) || !wd_fixture_open(&origin,t) do return
	_ = wd_fixture_cmd(&origin,"branch","-m","trunk")
	head := wd_fixture_cmd(&origin,"rev-parse","HEAD")
	url := "https://example.invalid/default"
	wd_fixture_origin_alias(&f,url,origin.path)
	_ = wd_fixture_cmd(&f,"remote","add","origin",url)
	_ = wd_fixture_cmd(&f,"update-ref","refs/remotes/origin/main",head)
	_ = wd_fixture_cmd(&f,"symbolic-ref","refs/remotes/origin/HEAD","refs/remotes/origin/main")
	e := wd_fixture_inventory_engine(&f,proc(_: rawptr,_: domain.Work_Report)->bool{return true},nil)
	defer wd_engine_destroy(&e)
	scope :: domain.WORK_PATH_SCOPE_PREFIX+"41:chain_a"
	wd_inventory_apply(&e,{
		{directory_id="d",path=f.path,vcs_kind="git"},
		{directory_id=scope,path=f.path,vcs_kind="git"},
	},true)
	wd_engine_tick(&e,1000,10_000)
	for id in ([]string{"d",scope}) {
		testing.expect_value(t,e.dirs[id].destination,"origin/trunk")
		testing.expect_value(t,e.dirs[id].tip.sha,head)
	}
	testing.expect_value(t,f.fetch_calls,1)
}


@(test)
test_wd_expired_private_namespace_is_pruned_after_cache_reopen :: proc(t: ^testing.T) {
	f, a, b: WD_Fixture
	defer wd_fixture_close(&f)
	defer wd_fixture_close(&a)
	defer wd_fixture_close(&b)
	if !wd_fixture_open(&f,t) || !wd_fixture_open(&a,t) || !wd_fixture_open(&b,t) do return
	a_url,b_url := "https://example.invalid/retired","https://example.invalid/current"
	wd_fixture_origin_alias(&f,a_url,a.path)
	wd_fixture_origin_alias(&f,b_url,b.path)
	_ = wd_fixture_cmd(&f,"remote","add","origin",a_url)
	g := WD_Git{run=wd_fixture_run,user=&f}
	old, ok := wd_read_origin(g,f.path)
	if !testing.expect(t,ok) do return
	old_ref := fmt.tprintf("%smain",old.namespace)
	db := fmt.tprintf("%s/.git/wd-namespaces.sqlite",f.path)
	post :: proc(_: rawptr, _: domain.Work_Report) -> bool { return true }
	first_seen :: i64(1000)
	for pass in 0..<2 {
		e := wd_fixture_inventory_engine(&f,post,nil)
		defer wd_engine_destroy(&e)
		wd_cache_close(&e.cache)
		e.cache=wd_cache_open(db)
		wd_inventory_apply(&e,{{directory_id="d",path=f.path,destination_ref="origin/main",vcs_kind="git"}},true)
		wd_engine_tick(&e,1000,first_seen if pass==0 else first_seen+WD_NAMESPACE_TTL_MS)
		_, status := wd_git_call(g,f.path,{"show-ref","--verify","--quiet",old_ref})
		testing.expect_value(t,status,pass)
		testing.expect(t,e.dirs["d"].tip.sha!="")
		if pass==0 {
			_ = wd_fixture_cmd(&f,"remote","set-url","origin",b_url)
			wd_engine_tick(&e,310_000,first_seen+WD_NAMESPACE_TTL_MS-1)
			_, retained := wd_git_call(g,f.path,{"show-ref","--verify","--quiet",old_ref})
			testing.expect_value(t,retained,0)
		}
	}
}


@(test)
test_wd_new_inventory_ref_waits_for_its_first_private_fetch :: proc(t: ^testing.T) {
	f, remote: WD_Fixture
	defer wd_fixture_close(&f)
	defer wd_fixture_close(&remote)
	if !wd_fixture_open(&f,t) || !wd_fixture_open(&remote,t) do return
	origin := "https://example.invalid/pending"
	wd_fixture_origin_alias(&f,origin,remote.path)
	_ = wd_fixture_cmd(&f,"remote","add","origin",origin)
	base := wd_fixture_cmd(&f,"rev-parse","HEAD")
	_ = wd_fixture_cmd(&f,"push",remote.path,fmt.tprintf("%s:refs/heads/destination",base))
	_ = wd_fixture_cmd(&f,"switch","-c","late")
	wd_fixture_edit(&f,"late","ticket")
	_ = wd_fixture_cmd(&f,"push",remote.path,"late")
	e := wd_fixture_inventory_engine(&f,proc(_: rawptr,_: domain.Work_Report)->bool{return true},nil)
	defer wd_engine_destroy(&e)
	wd_inventory_apply(&e,{{directory_id="d",path=f.path,destination_ref="origin/destination",vcs_kind="git"}},true)
	wd_engine_tick(&e,1000,10_000)
	testing.expect_value(t,len(f.last_refspecs),1)
	wd_inventory_apply(&e,{{directory_id="d",task_id="t",branch="late",manual=true,base_sha=base}},false)
	wd_engine_tick(&e,4000,13_000)
	d := e.dirs["d"]
	row := d.refs[WD_Key{"t","late"}]
	testing.expect_value(t,d.tip.sha,base)
	testing.expect_value(t,row.observation.bucket,"unknown")
	testing.expect_value(t,f.fetch_calls,1)
	wd_engine_tick(&e,310_000,319_000)
	testing.expect_value(t,row.observation.bucket,"not_landed")
	testing.expect_value(t,f.fetch_calls,2)
}

@(test)
test_wd_private_ref_hierarchy_transitions_recover_with_one_fetch :: proc(t: ^testing.T) {
	for parent_first in ([]bool{true,false}) {
		f, remote: WD_Fixture
		defer wd_fixture_close(&f)
		defer wd_fixture_close(&remote)
		if !wd_fixture_open(&f,t) || !wd_fixture_open(&remote,t) do return
		a, b := "topic","topic/next"
		if !parent_first do a,b=b,a
		url := "https://example.invalid/ref-hierarchy"
		wd_fixture_origin_alias(&f,url,remote.path)
		_ = wd_fixture_cmd(&f,"remote","add","origin",url)
		base := wd_fixture_cmd(&f,"rev-parse","main")
		_ = wd_fixture_cmd(&f,"push",remote.path,fmt.tprintf("%s:refs/heads/destination",base))
		_ = wd_fixture_cmd(&f,"switch","-c",a)
		wd_fixture_edit(&f,"work","ticket")
		head := wd_fixture_cmd(&f,"rev-parse","HEAD")
		_ = wd_fixture_cmd(&f,"push",remote.path,a)
		e := wd_fixture_inventory_engine(&f,proc(_: rawptr,_: domain.Work_Report)->bool{return true},nil)
		defer wd_engine_destroy(&e)
		header := domain.Work_Inventory_Item{directory_id="d",path=f.path,destination_ref="origin/destination",vcs_kind="git"}
		wd_inventory_apply(&e,{header,{directory_id="d",task_id="t",branch=a,manual=true,base_sha=base}},true)
		wd_engine_tick(&e,1000,10_000)
		d := e.dirs["d"]
		testing.expect_value(t,d.tip.sha,base)
		testing.expect_value(t,d.refs[WD_Key{"t",a}].observation.bucket,"not_landed")
		if !parent_first do _=wd_fixture_cmd(&f,"pack-refs","--all")

		_ = wd_fixture_cmd(&f,"switch","main")
		_ = wd_fixture_cmd(&f,"branch","-D",a)
		_ = wd_fixture_cmd(&f,"switch","-c",b,head)
		_ = wd_fixture_cmd(&remote,"branch","-D",a)
		_ = wd_fixture_cmd(&f,"push",remote.path,b)
		_ = wd_fixture_cmd(&remote,"switch","destination")
		wd_fixture_edit(&remote,"independent","origin advanced")
		advanced := wd_fixture_cmd(&remote,"rev-parse","HEAD")
		wd_inventory_apply(&e,{header,{directory_id="d",task_id="t",branch=b,manual=true,base_sha=base}},true)
		row := d.refs[WD_Key{"t",b}]
		current, _ := wd_read_origin(e.git,f.path)
		stamp := strings.clone(d.tip.fetched_at,context.temp_allocator)
		now, utc, fetches := i64(310_000),i64(319_000),2
		if !parent_first {
			f.fail_fetch=true
			wd_engine_tick(&e,now,utc)
			f.fail_fetch=false
			testing.expect(t,d.fetch.failed)
			testing.expect(t,row.observation.stale_base_possible)
			testing.expect_value(t,row.observation.bucket,"unknown")
			testing.expect_value(t,d.tip.sha,base)
			testing.expect_value(t,d.tip.fetched_at,stamp)
			testing.expect_value(t,wd_fixture_cmd(&f,"rev-parse",wd_private_ref(current.namespace,"destination")),base)
			testing.expect_value(t,f.fetch_calls,fetches)
			now,utc,fetches=620_000,629_000,3
		}
		wd_engine_tick(&e,now,utc)
		testing.expect(t,!d.fetch.failed)
		testing.expect(t,!row.observation.stale_base_possible)
		testing.expect_value(t,row.observation.dest_sha,advanced)
		testing.expect_value(t,row.observation.cause,"diverged")
		testing.expect_value(t,d.tip.sha,advanced)
		testing.expect(t,d.tip.fetched_at!=stamp)
		testing.expect_value(t,f.fetch_calls,fetches)
		_, gone := wd_git_call(e.git,f.path,{"show-ref","--verify","--quiet",fmt.tprintf("%s%s",current.namespace,a)})
		testing.expect_value(t,gone,1)
		testing.expect_value(t,wd_fixture_cmd(&f,"rev-parse",fmt.tprintf("%s%s",current.namespace,b)),head)
	}
}

@(test)
test_wd_destination_prefixes_preserve_origin_named_local_branch :: proc(t: ^testing.T) {
	f, remote: WD_Fixture
	defer wd_fixture_close(&f)
	defer wd_fixture_close(&remote)
	if !wd_fixture_open(&f,t) || !wd_fixture_open(&remote,t) do return
	url := "https://example.invalid/dest-prefix"
	wd_fixture_origin_alias(&f,url,remote.path)
	_ = wd_fixture_cmd(&f,"remote","add","origin",url)
	base := wd_fixture_cmd(&f,"rev-parse","main")
	_ = wd_fixture_cmd(&f,"switch","-c","ticket")
	wd_fixture_edit(&f,"ticket","work")
	head := wd_fixture_cmd(&f,"rev-parse","HEAD")
	_ = wd_fixture_cmd(&f,"push",remote.path,fmt.tprintf("%s:refs/heads/release",base),"ticket:refs/heads/origin/release","ticket")
	e := wd_fixture_inventory_engine(&f,proc(_: rawptr,_: domain.Work_Report)->bool{return true},nil)
	defer wd_engine_destroy(&e)
	Cases :: [?][2]string{
		{"refs/heads/origin/release","landed"},
		{"refs/remotes/origin/origin/release","landed"},
		{"origin/release","not_landed"},
		{"refs/remotes/origin/release","not_landed"},
		{"refs/heads/release","not_landed"},
		{"release","not_landed"},
	}
	for example in Cases {
		wd_inventory_apply(&e,{
			{directory_id=example[0],path=f.path,destination_ref=example[0],vcs_kind="git"},
			{directory_id=example[0],task_id="t",branch="ticket",manual=true,base_sha=base},
		},false)
	}
	wd_engine_tick(&e,1000,10_000)
	testing.expect_value(t,f.fetch_calls,1)
	testing.expect_value(t,len(f.last_refspecs),3)
	for example in Cases {
		d := e.dirs[example[0]]
		dest := head if example[1]=="landed" else base
		row := d.refs[WD_Key{"t","ticket"}].observation
		testing.expectf(t,row.dest_sha==dest && row.bucket==example[1],"%s: expected %s against %s, got %v",example[0],example[1],dest,row)
		testing.expect_value(t,d.tip.sha,dest)
	}
}

@(test)
test_wd_inventory_new_lifetime_discards_old_report_even_at_same_base :: proc(t: ^testing.T) {
	e := WD_Engine{dirs=make(map[string]^WD_Directory),fetches=make(map[string]^WD_Fetch)}
	defer wd_engine_destroy(&e)
	items := [?]domain.Work_Inventory_Item{
		{directory_id="d",path="/fixture",destination_ref="main",vcs_kind="git"},
		{directory_id="d",task_id="task_t",branch="heimdall/task_t",base_sha="same",bucket="landed",creation_id="life1",revision=3},
	}
	wd_inventory_apply(&e,items[:],true)
	d := e.dirs["d"]
	ref := d.refs[WD_Key{"task_t","heimdall/task_t"}]
	if !testing.expect(t,ref!=nil) do return
	row := domain.Work_Observation{task_id=ref.key.task_id,branch=ref.key.branch,base_sha="same",bucket="landed"}
	ref.observation=wd_clone_observation(row)
	fail_post :: proc(_: rawptr, _: domain.Work_Report) -> bool { return false }
	header := domain.Work_Report{version=1,directory_id="d",destination_ref="main"}
	testing.expect(t,!wd_report_tick(&d.reporter,header,{row},1000,fail_post,nil))
	testing.expect(t,len(d.reporter.pending.rows)==1)
	items[1].creation_id,items[1].bucket,items[1].revision="life2","unknown",8
	wd_inventory_apply(&e,items[1:],false)
	testing.expect(t,ref.needs_scan && d.needs_scan)
	testing.expect_value(t,ref.bucket,"unknown")
	testing.expect_value(t,ref.observation.bucket,"")
	testing.expect_value(t,d.reporter.pending.kind,"")
	testing.expect(t,d.reporter.want_full)
}

@(test)
test_wd_directory_rebind_discards_pending_even_when_path_is_unchanged :: proc(t: ^testing.T) {
	e := WD_Engine{dirs=make(map[string]^WD_Directory),fetches=make(map[string]^WD_Fetch)}
	defer wd_engine_destroy(&e)
	items := [?]domain.Work_Inventory_Item{
		{directory_id="d",path="/fixture",destination_ref="main",vcs_kind="git",revision=2},
		{directory_id="d",task_id="t",branch="ticket",bucket="unknown",revision=3},
	}
	wd_inventory_apply(&e,items[:],true)
	d := e.dirs["d"]
	ref := d.refs[WD_Key{"t","ticket"}]
	if !testing.expect(t,ref!=nil) do return
	row := domain.Work_Observation{task_id="t",branch="ticket",bucket="landed"}
	ref.observation=wd_clone_observation(row)
	fail_post :: proc(_: rawptr, _: domain.Work_Report) -> bool { return false }
	header := domain.Work_Report{version=1,directory_id="d",destination_ref="main",inventory_revision=3}
	testing.expect(t,!wd_report_tick(&d.reporter,header,{row},1000,fail_post,nil))
	testing.expect_value(t,len(d.reporter.pending.rows),1)

	// A rapid move away and back can surface only the latest key revision.
	items[0].revision=8
	wd_inventory_apply(&e,items[:],false)
	testing.expect_value(t,d.path,"/fixture")
	testing.expect_value(t,d.reporter.pending.kind,"")
	testing.expect_value(t,ref.observation.bucket,"")
	testing.expect(t,d.needs_scan && d.all_refs && d.reporter.want_full)
}

@(test)
test_wd_submitted_delivery_survives_retired_worktree_and_ignores_later_commits :: proc(t: ^testing.T) {
	f: WD_Fixture
	defer wd_fixture_close(&f)
	if !wd_fixture_open(&f,t) do return
	base := wd_fixture_cmd(&f,"rev-parse","main")
	linked := fmt.tprintf("%s/.git/delivery-linked",f.path)
	_ = wd_fixture_cmd(&f,"worktree","add","-b","ticket",linked,"main")
	testing.expect(t,os.write_entire_file_from_string(fmt.tprintf("%s/change",linked),"submitted")==nil)
	_ = wd_fixture_cmd(&f,"-C",linked,"add","change")
	_ = wd_fixture_cmd(&f,"-C",linked,"commit","-m","submitted")
	head := wd_fixture_cmd(&f,"rev-parse","ticket")
	_ = wd_fixture_cmd(&f,"-C",linked,"commit","--allow-empty","-m","later")
	live := wd_fixture_cmd(&f,"rev-parse","ticket")

	post :: proc(_: rawptr, _: domain.Work_Report) -> bool { return true }
	e := wd_fixture_inventory_engine(&f,post,nil)
	defer wd_engine_destroy(&e)
	item := domain.Work_Inventory_Item{directory_id="d",task_id="t",branch="ticket",base_sha=base,
		submitted_event_id=7,submitted_head_sha=head}
	wd_inventory_apply(&e,{{directory_id="d",path=f.path,destination_ref="refs/heads/main",vcs_kind="git"},item},true)
	d := e.dirs["d"]
	r := d.refs[WD_Key{"t","ticket"}]
	wd_engine_tick(&e,1000,10_000)
	testing.expect_value(t,r.observation.submitted_bucket,"not_landed")
	testing.expect_value(t,r.observation.head_sha,live)

	// Equivalent content on the wrong commit is not exact ancestry.
	_ = wd_fixture_cmd(&f,"cherry-pick","-x",head)
	d.needs_scan,d.all_refs=true,true
	wd_engine_tick(&e,5000,14_000)
	testing.expect_value(t,r.observation.submitted_bucket,"not_landed")
	_ = wd_fixture_cmd(&f,"worktree","remove",linked)
	_ = wd_fixture_cmd(&f,"branch","-D","ticket")
	_ = wd_fixture_cmd(&f,"reset","--hard",head)
	_ = wd_fixture_cmd(&f,"commit","--allow-empty","-m","destination advanced")
	tip := wd_fixture_cmd(&f,"rev-parse","main")
	d.needs_scan,d.all_refs=true,true
	wd_engine_tick(&e,9000,18_000)
	testing.expect_value(t,r.observation.submitted_bucket,"landed")
	testing.expect_value(t,r.observation.submitted_dest_sha,tip)
	testing.expect_value(t,r.observation.head_sha,"")
}

@(test)
test_wd_submitted_remote_target_requires_fresh_witness :: proc(t: ^testing.T) {
	f, origin: WD_Fixture
	defer wd_fixture_close(&f)
	defer wd_fixture_close(&origin)
	if !wd_fixture_open(&f,t) || !wd_fixture_open(&origin,t) do return
	url := "https://example.invalid/submitted"
	wd_fixture_origin_alias(&f,url,origin.path)
	_ = wd_fixture_cmd(&f,"remote","add","origin",url)
	_ = wd_fixture_cmd(&f,"fetch","origin")
	_ = wd_fixture_cmd(&f,"reset","--hard","origin/main")
	base := wd_fixture_cmd(&f,"rev-parse","main")
	_ = wd_fixture_cmd(&f,"switch","-c","ticket")
	wd_fixture_edit(&f,"change","submitted")
	head := wd_fixture_cmd(&f,"rev-parse","ticket")
	_ = wd_fixture_cmd(&f,"switch","main")
	// Local main containing HEAD isn't evidence for origin/main.
	_ = wd_fixture_cmd(&f,"merge","--ff-only","ticket")
	post :: proc(_: rawptr, _: domain.Work_Report) -> bool { return true }
	e := wd_fixture_inventory_engine(&f,post,nil)
	defer wd_engine_destroy(&e)
	wd_inventory_apply(&e,{
		{directory_id="d",path=f.path,destination_ref="origin/main",vcs_kind="git"},
		{directory_id="d",task_id="t",branch="ticket",base_sha=base,submitted_event_id=3,submitted_head_sha=head},
	},true)
	r := e.dirs["d"].refs[WD_Key{"t","ticket"}]
	wd_engine_tick(&e,1000,10_000)
	testing.expect_value(t,r.observation.submitted_bucket,"not_landed")
	// Use a different checked-out branch in the owned remote fixture.
	_ = wd_fixture_cmd(&origin,"switch","-c","other")
	_ = wd_fixture_cmd(&f,"push","origin","main")
	_ = wd_fixture_cmd(&f,"branch","-d","ticket")
	wd_engine_tick(&e,310_000,319_000)
	testing.expect_value(t,r.observation.submitted_bucket,"landed")
	testing.expect_value(t,r.observation.head_sha,"")
	f.fail_fetch=true
	wd_engine_tick(&e,620_000,629_000)
	testing.expect_value(t,r.observation.submitted_bucket,"unknown")
	testing.expect_value(t,r.observation.submitted_dest_sha,"")
	f.fail_fetch=false
	_ = wd_fixture_cmd(&origin,"branch","-D","main")
	wd_engine_tick(&e,930_000,939_000)
	testing.expect_value(t,r.observation.submitted_bucket,"unknown")
	// An explicit local ref remains verifiable even with that origin missing.
	wd_inventory_apply(&e,{{directory_id="d",path=f.path,destination_ref="refs/heads/main",vcs_kind="git",revision=2}},false)
	wd_engine_tick(&e,934_000,943_000)
	testing.expect_value(t,r.observation.submitted_bucket,"landed")
}
