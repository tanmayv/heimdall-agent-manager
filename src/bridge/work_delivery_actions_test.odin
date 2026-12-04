package main

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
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
		if !scenario.checked_out do _ = wd_fixture_cmd(&f,"switch","--detach","main")
		testing.expect(t,os.write_entire_file_from_string(fmt.tprintf("%s/work.txt",ticket),"ticket work")==nil)
		result := wd_action_execute(g,{root=f.path,branch="topic",action="commit",message="ticket work"})
		testing.expect(t,result.ok,result.code)
		cmd := contracts.Work_Delivery_Git_Command{root=f.path,branch="topic",action="merge",destination="origin/main",preview=true}
		preview := wd_action_execute(g,cmd)
		testing.expect(t,preview.ok,preview.code)
		testing.expect_value(t,preview.target,"refs/heads/main")
		cmd.preview=false; cmd.target=preview.target
		result=wd_action_execute(g,cmd)
		testing.expect(t,result.ok,result.code)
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
	row, _ := wd_scan_ref(g,WD_Cache{},&repo,item,false,false)
	testing.expect_value(t,row.bucket,"needs_integration")
	testing.expect_value(t,row.cause,"conflict")
	testing.expect_value(t,row.dest_sha,parent)
	repo.local_sha=base
	row, _ = wd_scan_ref(g,WD_Cache{},&repo,item,false,false)
	testing.expect_value(t,row.bucket,"unknown")
	testing.expect(t,base!=parent && base!=tip)
}
