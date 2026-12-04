package main

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"
import "odin_test:contracts"
import domain "odin_test:hub/domain"

@(test)
test_wd_ticket_commit_and_confirmed_upstream_push :: proc(t: ^testing.T) {
	context.allocator=context.temp_allocator
	f: WD_Fixture
	if !wd_fixture_open(&f,t) do return
	defer wd_fixture_close(&f)
	g := WD_Git{run=wd_fixture_run,user=&f}
	ticket := fmt.tprintf("%s/ticket",f.path)
	remote := fmt.tprintf("%s/.git/fixture-remote",f.path)
	_ = wd_fixture_cmd(&f,"init","--bare",remote)
	_ = wd_fixture_cmd(&f,"worktree","add","-b","topic",ticket)
	_ = wd_fixture_cmd(&f,"remote","add","origin",remote)
	_ = wd_fixture_cmd(&f,"config","branch.topic.remote","origin")
	_ = wd_fixture_cmd(&f,"config","branch.topic.merge","refs/heads/release")
	_ = wd_fixture_cmd(&f,"config","core.excludesFile","/dev/null")
	_ = wd_fixture_cmd(&f,"config","remote.origin.push","refs/heads/main:refs/heads/wrong")
	testing.expect(t,os.write_entire_file_from_string(fmt.tprintf("%s/work.txt",ticket),"ticket work")==nil)
	testing.expect(t,os.write_entire_file_from_string(fmt.tprintf("%s/unrelated.txt",f.path),"do not commit")==nil)
	testing.expect(t,os.write_entire_file_from_string(fmt.tprintf("%s/.git/info/exclude",f.path),"ignored.txt\n")==nil)
	testing.expect(t,os.write_entire_file_from_string(fmt.tprintf("%s/ignored.txt",ticket),"ignored")==nil)
	cmd := contracts.Work_Delivery_Git_Command{root=f.path,branch="topic",action="commit",message="-m literal commit message"}
	result := wd_action_execute(g,cmd)
	testing.expect(t,result.ok,result.code)
	testing.expect_value(t,wd_fixture_cmd(&f,"log","-1","--format=%s","topic"),cmd.message)
	testing.expect_value(t,wd_fixture_cmd(&f,"ls-tree","--name-only","topic"),"work.txt")
	cmd.action="push"; cmd.message=""; cmd.preview=true
	result=wd_action_execute(g,cmd)
	testing.expect(t,result.ok,result.code)
	testing.expect_value(t,result.target,"origin/release")
	_, exists := wd_action_tip(g,remote,"refs/heads/release")
	testing.expect(t,!exists)
	cmd.preview=false; cmd.target="origin/main"
	testing.expect_value(t,wd_action_execute(g,cmd).code,"target_changed")
	cmd.target=result.target
	result=wd_action_execute(g,cmd)
	testing.expect(t,result.ok,result.code)
	remote_head, remote_ok := wd_action_tip(g,remote,"refs/heads/release")
	testing.expect(t,remote_ok)
	testing.expect_value(t,remote_head,wd_fixture_cmd(&f,"rev-parse","topic"))
	_, wrong_exists := wd_action_tip(g,remote,"refs/heads/wrong")
	testing.expect(t,!wrong_exists)
}

@(test)
test_wd_ticket_local_merge_fast_forward_and_merge_commit_never_push :: proc(t: ^testing.T) {
	context.allocator=context.temp_allocator
	for scenario in ([]struct {fast, checked_out: bool}{{true,true},{false,true},{false,false}}) {
		f: WD_Fixture
		if !wd_fixture_open(&f,t) do return
		defer wd_fixture_close(&f)
		g := WD_Git{run=wd_fixture_run,user=&f}
		ticket := fmt.tprintf("%s/.git/ticket-wt",f.path)
		remote := fmt.tprintf("%s/.git/fixture-remote",f.path)
		_ = wd_fixture_cmd(&f,"init","--bare",remote)
		_ = wd_fixture_cmd(&f,"remote","add","origin",remote)
		_ = wd_fixture_cmd(&f,"push","origin","refs/heads/main:refs/heads/main")
		old_remote := wd_fixture_cmd(&f,"rev-parse","main")
		_ = wd_fixture_cmd(&f,"worktree","add","-b","topic",ticket)
		if !scenario.fast do wd_fixture_edit(&f,"parent.txt","different file")
		_ = wd_fixture_cmd(&f,"config","branch.main.mergeOptions","--squash")
		unrelated := fmt.tprintf("%s/unrelated.local",f.path)
		if scenario.checked_out && !scenario.fast {
			testing.expect(t,os.write_entire_file_from_string(fmt.tprintf("%s/.git/info/exclude",f.path),"unrelated.local\n")==nil)
			testing.expect(t,os.write_entire_file_from_string(unrelated,"unrelated private bytes\n")==nil)
		}
		if !scenario.checked_out do _ = wd_fixture_cmd(&f,"switch","--detach","main")
		testing.expect(t,os.write_entire_file_from_string(fmt.tprintf("%s/work.txt",ticket),"ticket work")==nil)
		result := wd_action_execute(g,{root=f.path,branch="topic",action="commit",message="ticket work"})
		testing.expect(t,result.ok,result.code)
		cmd := contracts.Work_Delivery_Git_Command{root=f.path,branch="topic",action="merge",destination="origin/main",preview=true}
		preview := wd_action_execute(g,cmd)
		testing.expect(t,preview.ok,preview.code)
		testing.expect_value(t,preview.target,"refs/heads/main")
		cmd.preview=false; cmd.target=preview.target
		worktrees := wd_fixture_cmd(&f,"worktree","list","--porcelain")
		result=wd_action_execute(g,cmd)
		testing.expect(t,result.ok,result.code)
		listed := wd_fixture_cmd(&f,"worktree","list","--porcelain")
		testing.expect_value(t,strings.count(listed,"worktree "),strings.count(worktrees,"worktree "))
		if scenario.checked_out && !scenario.fast {
			preserved, read_err := os.read_entire_file(unrelated,context.temp_allocator)
			testing.expect(t,read_err==nil)
			testing.expect_value(t,string(preserved),"unrelated private bytes\n")
		}
		testing.expect_value(t,wd_fixture_cmd(&f,"status","--porcelain"),"")
		parent := wd_fixture_cmd(&f,"rev-parse","main")
		tip := wd_fixture_cmd(&f,"rev-parse","topic")
		if scenario.fast {
			testing.expect_value(t,parent,tip)
		} else {
			testing.expect(t,strings.has_suffix(wd_fixture_cmd(&f,"rev-list","--parents","-1","main"),tip))
		}
		remote_head, _ := wd_action_tip(g,remote,"refs/heads/main")
		testing.expect_value(t,remote_head,old_remote)
		testing.expect(t,wd_action_clean(g,ticket))
	}
}

@(test)
test_wd_ticket_merge_conflict_leaves_both_worktrees_clean :: proc(t: ^testing.T) {
	context.allocator=context.temp_allocator
	f: WD_Fixture
	if !wd_fixture_open(&f,t) do return
	defer wd_fixture_close(&f)
	g := WD_Git{run=wd_fixture_run,user=&f}
	ticket := fmt.tprintf("%s/.git/ticket-wt",f.path)
	wd_fixture_edit(&f,"shared.txt","base\n")
	base := wd_fixture_cmd(&f,"rev-parse","main")
	_ = wd_fixture_cmd(&f,"worktree","add","-b","topic",ticket)
	wd_fixture_edit(&f,"shared.txt","parent\n")
	parent := wd_fixture_cmd(&f,"rev-parse","main")
	testing.expect(t,os.write_entire_file_from_string(fmt.tprintf("%s/shared.txt",ticket),"ticket\n")==nil)
	result := wd_action_execute(g,{root=f.path,branch="topic",action="commit",message="ticket conflict"})
	testing.expect(t,result.ok,result.code)
	tip := wd_fixture_cmd(&f,"rev-parse","topic")
	result=wd_action_execute(g,{root=f.path,branch="topic",action="merge",destination="origin/main",target="refs/heads/main"})
	testing.expect_value(t,result.code,"merge_conflict")
	testing.expect_value(t,wd_fixture_cmd(&f,"rev-parse","main"),parent)
	testing.expect_value(t,wd_fixture_cmd(&f,"rev-parse","topic"),tip)
	testing.expect(t,wd_action_clean(g,ticket) && wd_action_clean(g,f.path))
	repo, repo_ok := wd_read_repo(g,f.path,"origin/main","git",{provider="git",remote_url_norm="https://fixture.invalid/repo"})
	if !testing.expect(t,repo_ok) do return
	// No verified remote OID is needed to report the actual refused merge.
	repo.remote_sha=""
	item := domain.Work_Inventory_Item{task_id="task_conflict",branch="topic",base_sha=base}
	testing.expect(t,os.write_entire_file_from_string(fmt.tprintf("%s/followup.txt",ticket),"pending work")==nil)
	row, diag := wd_scan_ref(g,WD_Cache{},&repo,item,false,false)
	testing.expect_value(t,row.bucket,"needs_integration")
	testing.expect(t,diag.dirty_known)
	testing.expect_value(t,diag.dirty,1)
	testing.expect_value(t,row.cause,"conflict")
	testing.expect_value(t,row.dest_sha,parent)
	repo.local_sha=base
	row, _ = wd_scan_ref(g,WD_Cache{},&repo,item,false,false)
	testing.expect_value(t,row.bucket,"unknown")
	testing.expect(t,base!=parent && base!=tip)
}

@(test)
test_wd_ticket_merge_preserves_ignored_parent_collision :: proc(t: ^testing.T) {
	context.allocator=context.temp_allocator
	for diverged in ([]bool{false,true}) {
		f: WD_Fixture
		if !wd_fixture_open(&f,t) do return
		defer wd_fixture_close(&f)
		g := WD_Git{run=wd_fixture_run,user=&f}
		ticket := fmt.tprintf("%s/.git/ticket-wt",f.path)
		_ = wd_fixture_cmd(&f,"worktree","add","-b","topic",ticket)
		if diverged do wd_fixture_edit(&f,"independent.txt","independent parent commit")
		parent := wd_fixture_cmd(&f,"rev-parse","main")
		name := "local.settings"
		parent_file := fmt.tprintf("%s/%s",f.path,name)
		testing.expect(t,os.write_entire_file_from_string(parent_file,"private settings\n")==nil)
		testing.expect(t,os.write_entire_file_from_string(fmt.tprintf("%s/.git/info/exclude",f.path),"local.settings\n")==nil)
		testing.expect(t,os.write_entire_file_from_string(fmt.tprintf("%s/%s",ticket,name),"track these bytes\n")==nil)
		_, added := wd_git_call(g,ticket,{"add","-f","--",name})
		testing.expect_value(t,added,0)
		committed := wd_action_execute(g,{root=f.path,branch="topic",action="commit",message="add new settings"})
		if !testing.expect(t,committed.ok,committed.code) do return
		tip := wd_fixture_cmd(&f,"rev-parse","topic")
		testing.expect(t,wd_action_clean(g,f.path),"Git status intentionally ignores the colliding file")
		worktrees := wd_fixture_cmd(&f,"worktree","list","--porcelain")
		merged := wd_action_execute(g,{root=f.path,branch="topic",action="merge",destination="origin/main",target="refs/heads/main"})
		testing.expect_value(t,wd_fixture_cmd(&f,"worktree","list","--porcelain"),worktrees)
		testing.expectf(t,!merged.ok,"expected ignored path refusal, diverged=%v, result=%v",diverged,merged)
		got, err := os.read_entire_file(parent_file,context.temp_allocator)
		testing.expect(t,err==nil)
		testing.expect_value(t,string(got),"private settings\n")
		testing.expect_value(t,wd_fixture_cmd(&f,"rev-parse","main"),parent)
		testing.expect_value(t,wd_fixture_cmd(&f,"rev-parse","topic"),tip)
		testing.expect(t,wd_action_clean(g,f.path) && wd_action_clean(g,ticket))
		_, in_progress := wd_action_tip(g,f.path,"MERGE_HEAD")
		testing.expect(t,!in_progress)
	}
}

@(test)
test_wd_ticket_push_rejection_and_success_refresh_only_affected_clone :: proc(t: ^testing.T) {
	context.allocator=context.temp_allocator
	f, other: WD_Fixture
	if !wd_fixture_open(&f,t) do return
	defer wd_fixture_close(&f)
	if !wd_fixture_open(&other,t) do return
	defer wd_fixture_close(&other)
	remote := fmt.tprintf("%s/.git/fixture-remote",f.path)
	ticket := fmt.tprintf("%s/.git/ticket-wt",f.path)
	_ = wd_fixture_cmd(&f,"init","--bare",remote)
	_ = wd_fixture_cmd(&f,"remote","add","origin",remote)
	_ = wd_fixture_cmd(&f,"worktree","add","-b","topic",ticket)
	_ = wd_fixture_cmd(&f,"config","branch.topic.remote","origin")
	_ = wd_fixture_cmd(&f,"config","branch.topic.merge","refs/heads/release")
	wd_fixture_edit(&f,"parent.txt","parent work")
	_ = wd_fixture_cmd(&f,"push","origin","refs/heads/main:refs/heads/release")
	g := WD_Git{run=wd_fixture_run,user=&f}
	testing.expect(t,os.write_entire_file_from_string(fmt.tprintf("%s/work.txt",ticket),"ticket work")==nil)
	commit := wd_action_execute(g,{root=f.path,branch="topic",action="commit",message="ticket changes"})
	if !testing.expect(t,commit.ok,commit.code) do return
	head := wd_fixture_cmd(&f,"rev-parse","topic")

	Fixtures :: struct { main, unrelated: ^WD_Fixture }
	fixtures := Fixtures{&f,&other}
	run :: proc(user: rawptr, argv: []string, timeout: time.Duration, input: string) -> (string,int) {
		fx := (^Fixtures)(user)
		which := fx.unrelated if len(argv)>2 && strings.has_prefix(argv[2],fx.unrelated.path) else fx.main
		return wd_fixture_run(which,argv,timeout,input)
	}
	post :: proc(_: rawptr, _: domain.Work_Report) -> bool { return true }
	e := wd_fixture_inventory_engine(&f,post,nil)
	defer wd_engine_destroy(&e)
	e.git={run=run,user=&fixtures}
	wd_inventory_apply(&e,{
		{directory_id="target",path=f.path,destination_ref="main",vcs_kind="git"},
		{directory_id="target",task_id="target_task",branch="topic",manual=true},
		{directory_id="unrelated",path=other.path,destination_ref="main",vcs_kind="git"},
		{directory_id="unrelated",task_id="unrelated_task",branch="main",manual=true},
	},true)
	wd_engine_tick(&e,1000,1000)
	wd_engine_tick(&e,4000,4000)
	wd_engine_tick(&e,7000,7000)
	before := other.worktree_calls
	target_before := f.worktree_calls
	if !testing.expect(t,before>0,"unrelated directory really scanned at startup") do return
	push := contracts.Work_Delivery_Git_Command{root=f.path,branch="topic",action="push",target="origin/release"}
	reject := wd_action_execute(g,push)
	if !testing.expect_value(t,reject.code,"push_rejected") do return
	defer bridge_work_delivery_note_push(ticket,head,false,scoped=true)
	testing.expect(t,bridge_work_delivery_push_rejected(ticket,head))
	wd_engine_tick(&e,8000,8000)
	wd_engine_tick(&e,11_000,11_000)
	testing.expect_value(t,other.worktree_calls,before)
	testing.expect(t,f.worktree_calls>target_before,"rejection refreshes the affected clone")

	// Make the real remote accept a normal fast-forward of the same ticket
	// head. Only the temporary fixture remote is changed here.
	base := wd_fixture_cmd(&f,"rev-parse","topic^")
	_, reset := wd_git_call(g,remote,{"update-ref","refs/heads/release",base})
	testing.expect_value(t,reset,0)
	success := wd_action_execute(g,push)
	if !testing.expect(t,success.ok,success.code) do return
	testing.expect(t,!bridge_work_delivery_push_rejected(ticket,head))
	target_before=f.worktree_calls
	wd_engine_tick(&e,12_000,12_000)
	wd_engine_tick(&e,15_000,15_000)
	testing.expect_value(t,other.worktree_calls,before)
	testing.expect(t,f.worktree_calls>target_before,"successful push refreshes this clone and clears rejection evidence")
}
