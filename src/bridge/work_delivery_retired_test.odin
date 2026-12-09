package main

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import domain "odin_test:hub/domain"

// Delivery must survive the task worktree going away after submit. These
// cover the three ways that happens: the worktree alone is removed, the
// worktree and its branch are removed and the objects are pruned, and an
// explicit-path registration loses its directory.

@(private="file")
Retired_Trace :: struct { reports: int, last: domain.Work_Report }

@(private="file")
retired_post :: proc(user: rawptr, report: domain.Work_Report) -> bool {
	s := (^Retired_Trace)(user)
	s.reports+=1
	s.last=report
	return true
}

@(private="file")
retired_submit :: proc(f: ^WD_Fixture, linked: string) -> (base, head: string) {
	base=wd_fixture_cmd(f,"rev-parse","main")
	_ = wd_fixture_cmd(f,"worktree","add","-b","ticket",linked,"main")
	testing.expect(f.t,os.write_entire_file_from_string(fmt.tprintf("%s/change",linked),"submitted")==nil)
	_ = wd_fixture_cmd(f,"-C",linked,"add","change")
	_ = wd_fixture_cmd(f,"-C",linked,"commit","-m","submitted")
	head=wd_fixture_cmd(f,"rev-parse","ticket")
	return
}

@(test)
test_wd_retired_worktree_keeps_submitted_delivery :: proc(t: ^testing.T) {
	f: WD_Fixture
	defer wd_fixture_close(&f)
	if !wd_fixture_open(&f,t) do return
	linked := fmt.tprintf("%s/.git/retired-linked",f.path)
	base, head := retired_submit(&f,linked)
	trace: Retired_Trace
	e := wd_fixture_inventory_engine(&f,retired_post,&trace)
	defer wd_engine_destroy(&e)
	wd_inventory_apply(&e,{
		{directory_id="d",path=f.path,destination_ref="refs/heads/main",vcs_kind="git"},
		{directory_id="d",task_id="t",branch="ticket",base_sha=base,submitted_event_id=7,submitted_head_sha=head},
	},true)
	r := e.dirs["d"].refs[WD_Key{"t","ticket"}]
	wd_engine_tick(&e,1000,10_000)
	testing.expect_value(t,r.observation.submitted_bucket,"not_landed")

	_ = wd_fixture_cmd(&f,"worktree","remove",linked)
	e.dirs["d"].needs_scan,e.dirs["d"].all_refs=true,true
	wd_engine_tick(&e,5000,14_000)
	testing.expect_value(t,r.observation.submitted_bucket,"not_landed")
	testing.expect_value(t,r.observation.head_sha,head)
}

@(test)
test_wd_pruned_branch_keeps_submitted_delivery_when_pinned :: proc(t: ^testing.T) {
	f: WD_Fixture
	defer wd_fixture_close(&f)
	if !wd_fixture_open(&f,t) do return
	linked := fmt.tprintf("%s/.git/pruned-linked",f.path)
	base, head := retired_submit(&f,linked)
	g := WD_Git{run=wd_fixture_run,user=&f}
	testing.expect(t,taskv2_pin_submission(g,linked,"t",head))
	trace: Retired_Trace
	e := wd_fixture_inventory_engine(&f,retired_post,&trace)
	defer wd_engine_destroy(&e)
	wd_inventory_apply(&e,{
		{directory_id="d",path=f.path,destination_ref="refs/heads/main",vcs_kind="git"},
		{directory_id="d",task_id="t",branch="ticket",base_sha=base,submitted_event_id=7,submitted_head_sha=head},
	},true)
	r := e.dirs["d"].refs[WD_Key{"t","ticket"}]

	// The worktree and branch go away and the repository is pruned: only
	// the pin keeps the submitted commit alive.
	_ = wd_fixture_cmd(&f,"worktree","remove","--force",linked)
	_ = wd_fixture_cmd(&f,"branch","-D","ticket")
	_ = wd_fixture_cmd(&f,"reflog","expire","--expire=now","--all")
	_ = wd_fixture_cmd(&f,"gc","--prune=now","--quiet")
	_ = wd_fixture_cmd(&f,"cat-file","-e",head)
	wd_engine_tick(&e,1000,10_000)
	testing.expect_value(t,r.observation.submitted_bucket,"not_landed")

	// Landing it later is still recognised.
	_ = wd_fixture_cmd(&f,"merge","--ff-only",head)
	e.dirs["d"].needs_scan,e.dirs["d"].all_refs=true,true
	wd_engine_tick(&e,5000,14_000)
	testing.expect_value(t,r.observation.submitted_bucket,"landed")
}

@(test)
test_wd_pin_is_idempotent_and_namespaced :: proc(t: ^testing.T) {
	f: WD_Fixture
	defer wd_fixture_close(&f)
	if !wd_fixture_open(&f,t) do return
	linked := fmt.tprintf("%s/.git/pin-linked",f.path)
	_, head := retired_submit(&f,linked)
	g := WD_Git{run=wd_fixture_run,user=&f}
	testing.expect(t,taskv2_pin_submission(g,linked,"task_1",head))
	testing.expect(t,taskv2_pin_submission(g,linked,"task_1",head))
	refs := wd_fixture_cmd(&f,"for-each-ref","--format=%(refname) %(objectname)","refs/heimdall/tasks/")
	testing.expect_value(t,refs,fmt.tprintf("refs/heimdall/tasks/task_1/%s %s",head,head))
	// Hostile task ids and non-commits are refused without writing.
	testing.expect(t,!taskv2_pin_submission(g,linked,"../x",head))
	testing.expect(t,!taskv2_pin_submission(g,linked,"task_1","not-a-sha"))
}

@(test)
test_wd_path_scope_survives_deleted_worktree :: proc(t: ^testing.T) {
	f: WD_Fixture
	defer wd_fixture_close(&f)
	if !wd_fixture_open(&f,t) do return
	linked := fmt.tprintf("%s/.git/scope-linked",f.path)
	base, head := retired_submit(&f,linked)
	trace: Retired_Trace
	e := wd_fixture_inventory_engine(&f,retired_post,&trace)
	defer wd_engine_destroy(&e)
	scope :: domain.WORK_PATH_SCOPE_PREFIX+"9:chain_a"
	wd_inventory_apply(&e,{
		{directory_id=scope,path=linked,vcs_kind="git"},
		{directory_id=scope,task_id="t",branch="ticket",base_sha=base,manual=true},
	},true)
	wd_engine_tick(&e,1000,10_000)
	before := trace.reports
	testing.expect(t,before>=1)

	_ = wd_fixture_cmd(&f,"worktree","remove",linked)
	d := e.dirs[scope]
	d.needs_scan,d.all_refs=true,true
	d.report_dirty=true
	wd_engine_tick(&e,40_000,49_000)
	// The shared clone still answers for the branch.
	testing.expect(t,trace.reports>before)
	r := d.refs[WD_Key{"t","ticket"}]
	testing.expect_value(t,r.observation.head_sha,head)
}

@(test)
test_wd_pin_after_submit_uses_accepted_task_and_placed_head :: proc(t: ^testing.T) {
	f: WD_Fixture
	defer wd_fixture_close(&f)
	if !wd_fixture_open(&f,t) do return
	linked := fmt.tprintf("%s/.git/after-linked",f.path)
	_, head := retired_submit(&f,linked)
	g := WD_Git{run=wd_fixture_run,user=&f}
	enriched := fmt.tprintf(`{{"summary":"s","vcs":{{"kind":"git","head":"%s","dirty":false,"workdir":"%s","branch":"ticket","submitted_commits":{{"base_sha":"","state":"complete","commits":[]}},"files":[]}}}}`,head,linked)
	response := `{"outcome":"submitted","task":{"task_id":"task_9","state":"in_review"}}`
	testing.expect(t,bridge_taskv2_pin_after_submit(g,enriched,response))
	testing.expect_value(t,wd_fixture_cmd(&f,"rev-parse",fmt.tprintf("refs/heimdall/tasks/task_9/%s",head)),head)
	// Legacy enrichment without delivery evidence is not pinned.
	legacy := fmt.tprintf(`{{"vcs":{{"kind":"git","head":"%s","dirty":false,"workdir":"%s","files":[]}}}}`,head,linked)
	testing.expect(t,!bridge_taskv2_pin_after_submit(g,legacy,`{"task":{"task_id":"task_8"}}`))
}

@(test)
test_head_pushed_reads_local_remote_tracking_refs_only :: proc(t: ^testing.T) {
	f: WD_Fixture
	defer wd_fixture_close(&f)
	if !wd_fixture_open(&f,t) do return
	linked := fmt.tprintf("%s/.git/pushed-linked",f.path)
	_, head := retired_submit(&f,linked)
	g := WD_Git{run=wd_fixture_run,user=&f}
	testing.expect_value(t,bridge_taskv2_head_pushed(g,linked,head),0)
	_ = wd_fixture_cmd(&f,"update-ref","refs/remotes/origin/ticket",head)
	testing.expect_value(t,bridge_taskv2_head_pushed(g,linked,head),1)
	testing.expect_value(t,bridge_taskv2_head_pushed(g,linked,"nope"),-1)
	obj := bridge_taskv2_vcs_object_json(head,false,"[]","/w","ticket","","",1)
	defer delete(obj)
	testing.expect(t,strings.contains(obj,`"pushed":true`))
	legacy := bridge_taskv2_vcs_object_json(head,false,"[]")
	defer delete(legacy)
	testing.expect(t,!strings.contains(legacy,`"pushed"`))
}
