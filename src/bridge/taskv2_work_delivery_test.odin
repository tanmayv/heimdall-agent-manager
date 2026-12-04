package main

import "core:encoding/json"
import domain "odin_test:hub/domain"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

@(test)
test_taskv2_work_base_fetches_once_then_uses_tracking_fallback :: proc(t: ^testing.T) {
	remote, local: WD_Fixture
	defer wd_fixture_close(&remote)
	defer wd_fixture_close(&local)
	if !wd_fixture_open(&remote,t) || !wd_fixture_open(&local,t) do return
	wd_fixture_edit(&remote,"initial","initial")
	old := wd_fixture_cmd(&remote,"rev-parse","HEAD")
	_ = wd_fixture_cmd(&local,"remote","add","origin",remote.path)
	_ = wd_fixture_cmd(&local,"fetch","--no-tags","origin")
	wd_fixture_edit(&remote,"fresh","fresh")
	fresh := wd_fixture_cmd(&remote,"rev-parse","HEAD")
	wd_fixture_edit(&local,"shared-only","shared only")
	shared := wd_fixture_cmd(&local,"rev-parse","HEAD")
	g := WD_Git{run=wd_fixture_run,user=&local}
	local.fetch_calls=0
	result := taskv2_select_work_base(g,local.path,"origin/main")
	testing.expect_value(t,result.sha,fresh)
	testing.expect_value(t,result.source,"origin_fetched")
	testing.expect_value(t,local.fetch_calls,1)
	testing.expect_value(t,wd_fixture_cmd(&local,"rev-parse","refs/remotes/origin/main"),old)
	testing.expect_value(t,wd_fixture_cmd(&local,"rev-parse","HEAD"),shared)

	local.fail_fetch=true
	result=taskv2_select_work_base(g,local.path,"origin/main")
	testing.expect_value(t,result.sha,old)
	testing.expect_value(t,result.source,"remote_tracking_fallback")
	testing.expect_value(t,local.fetch_calls,2)
	_ = wd_fixture_cmd(&local,"update-ref","-d","refs/remotes/origin/main")
	result=taskv2_select_work_base(g,local.path,"origin/main")
	testing.expect_value(t,result.sha,"")
	testing.expect_value(t,local.fetch_calls,3)
}

@(test)
test_taskv2_submit_head_uses_worktree_ladder :: proc(t: ^testing.T) {
	f: WD_Fixture
	defer wd_fixture_close(&f)
	if !wd_fixture_open(&f,t) do return
	shared := wd_fixture_cmd(&f,"rev-parse","HEAD")
	branches := [?]string{"placed","explicit","registered","cwd"}
	paths: [4]string
	heads: [4]string
	g:=WD_Git{run=wd_fixture_run,user=&f}
	for branch,i in branches {
		paths[i]=fmt.tprintf("%s/.heimdall/%s",f.path,branch)
		_ = wd_fixture_cmd(&f,"worktree","add","-b",branch,paths[i],shared)
		_, rc := wd_git_call(g,paths[i],{"commit","--allow-empty","-m",branch})
		testing.expect_value(t,rc,0)
		heads[i]=taskv2_read_commit(g,paths[i],"HEAD")
		testing.expect(t,heads[i]!="" && heads[i]!=shared)
	}
	run_dir := fmt.tprintf("%s/.heimdall/managed-instance",f.path)
	testing.expect(t,bridge_make_directory_all(run_dir)==nil)
	params: struct {
		placement_workdir, workdir, registered_workdir, registered_branch, cwd: string,
	}
	params.registered_branch="registered"
	for rung in 0..<5 {
		params.placement_workdir=paths[0] if rung<=0 else ""
		params.workdir=paths[1] if rung<=1 else ""
		params.registered_workdir=paths[2] if rung<=2 else ""
		params.cwd=paths[3] if rung<=3 else run_dir
		raw, err := json.marshal(params,allocator=context.temp_allocator)
		if !testing.expect(t,err==nil) do return
		repo := bridge_taskv2_submit_repo(string(raw),f.path)
		if rung==4 {
			testing.expect(t,repo=="", "nested managed run directory cannot supply shared HEAD")
		} else {
			testing.expect_value(t,taskv2_read_commit(g,repo,"HEAD"),heads[rung])
		}
	}
	_ = os.remove_all(run_dir)
}

@(test)
test_taskv2_creation_recovers_original_base_after_marker_failures :: proc(t: ^testing.T) {
	f: WD_Fixture
	defer wd_fixture_close(&f)
	if !wd_fixture_open(&f,t) do return
	base := wd_fixture_cmd(&f,"rev-parse","HEAD")
	workdir := fmt.tprintf("%s/.heimdall/worktrees/task_r",f.path)
	branch :: "heimdall/task_r"
	bad_write :: proc(_: string, _: []byte) -> bool { return false }
	post :: proc(_: Taskv2_Created_Work) -> bool { return true }
	if !testing.expect(t,!taskv2_ensure_named_worktree(f.path,workdir,"dir_r","task_r",branch,"main",write_intent=bad_write,post=post)) do return
	testing.expect(t,!bridge_taskv2_branch_exists(f.path,branch),"failed intent write cannot create a branch")
	testing.expect(t,!bridge_taskv2_is_checkout_root(workdir))
	// The file may already be durable when the writer reports a failure.
	// Retrying after a destination move must use the saved intent, not fetch
	// and install a different base.
	late_failure :: proc(path: string, body: []byte) -> bool {
		_ = taskv2_write_creation(path,body)
		return false
	}
	testing.expect(t,!taskv2_ensure_named_worktree(f.path,workdir,"dir_r","task_r",branch,"main",write_intent=late_failure,post=post))
	testing.expect(t,!bridge_taskv2_branch_exists(f.path,branch))
	wd_fixture_edit(&f,"advanced","the destination moved")
	testing.expect(t,wd_fixture_cmd(&f,"rev-parse","HEAD")!=base)
	// A failed acknowledgement write after branch creation must also leave
	// the same base available for an idempotent registration replay.
	if !testing.expect(t,taskv2_ensure_named_worktree(f.path,workdir,"dir_r","task_r",branch,"main",post=post,write_ack=bad_write)) do return
	work, path, prepared := taskv2_prepare_creation(f.path,workdir,"dir_r","task_r",branch,"main",write=bad_write)
	if !testing.expect(t,prepared) do return
	testing.expect_value(t,work.registration.base_sha,base)
	testing.expect(t,!os.exists(fmt.tprintf("%s.registered",path)))
	testing.expect(t,taskv2_ensure_named_worktree(f.path,workdir,"dir_r","task_r",branch,"main",post=post))
	testing.expect(t,os.exists(fmt.tprintf("%s.registered",path)))
	testing.expect_value(t,taskv2_checkpoint_base(workdir,branch),base)
}

@(test)
test_taskv2_submit_enrichment_uses_creation_base_despite_later_peek :: proc(t: ^testing.T) {
	f: WD_Fixture
	defer wd_fixture_close(&f)
	if !wd_fixture_open(&f,t) do return
	g:=WD_Git{run=wd_fixture_run,user=&f}
	wd_fixture_edit(&f,"pre-task","already in the destination")
	base := wd_fixture_cmd(&f,"rev-parse","HEAD")
	workdir := fmt.tprintf("%s/.heimdall/worktrees/task_s",f.path)
	branch :: "heimdall/task_s"
	post :: proc(_: Taskv2_Created_Work) -> bool { return true }
	if !testing.expect(t,taskv2_ensure_named_worktree(f.path,workdir,"dir_s","task_s",branch,"main",post=post)) do return
	wd_fixture_edit(&f,"shared-only","not part of the task")
	commit :: proc(t: ^testing.T, g: WD_Git, path, name: string) -> string {
		testing.expect(t,os.write_entire_file_from_string(fmt.tprintf("%s/%s",path,name),name)==nil)
		_, added:=wd_git_call(g,path,{"add","--",name})
		_, saved:=wd_git_call(g,path,{"commit","-m",name})
		testing.expect(t,added==0 && saved==0)
		return taskv2_read_commit(g,path,"HEAD")
	}
	first := commit(t,g,workdir,"task-first.txt")
	peek_params := strings.concatenate({`{"cwd":"`,workdir,`"}`},context.temp_allocator)
	peek := bridge_taskv2_enrich_lease_params("agent.lease.next",peek_params,{agent_instance_id="test_wd3_submit"})
	defer delete(peek)
	testing.expect(t,strings.contains(peek,first))
	head := commit(t,g,workdir,"task-second.txt")
	testing.expect(t,head!=first && first!=base && head!=wd_fixture_cmd(&f,"rev-parse","HEAD"))
	params := strings.concatenate({`{"placement_workdir":"`,workdir,`","cwd":"`,f.path,`"}`},context.temp_allocator)
	enriched := bridge_taskv2_enrich_lease_params("agent.lease.submit",params,{agent_instance_id="test_wd3_submit"})
	defer delete(enriched)
	testing.expect(t,strings.contains(enriched,head))
	testing.expect(t,strings.contains(enriched,"task-first.txt") && strings.contains(enriched,"task-second.txt"),enriched)
	testing.expect(t,!strings.contains(enriched,"shared-only") && !strings.contains(enriched,"pre-task"),enriched)
	override := strings.concatenate({params[:len(params)-1],`,"vcs_base":"`,first,`"}`},context.temp_allocator)
	narrow := bridge_taskv2_enrich_lease_params("agent.lease.submit",override,{agent_instance_id="test_wd3_submit"})
	defer delete(narrow)
	testing.expect(t,!strings.contains(narrow,"task-first.txt") && strings.contains(narrow,"task-second.txt"),narrow)

	// The legacy file diff can be overridden, but immutable delivery evidence
	// always uses the placed worktree's recorded base and captured HEAD.
	captured: struct { vcs: struct { submitted_commits: domain.Work_Submitted_Commits } }
	if !testing.expect(t,json.unmarshal_string(narrow,&captured,allocator=context.temp_allocator)==nil) do return
	evidence := captured.vcs.submitted_commits
	testing.expect_value(t,evidence.state,"complete")
	testing.expect_value(t,evidence.base_sha,base)
	testing.expect_value(t,len(evidence.commits),2)
	if len(evidence.commits)==2 {
		testing.expect_value(t,evidence.commits[0],head)
		testing.expect_value(t,evidence.commits[1],first)
	}
	// Legacy/manual registration can know the clone root even when the
	// selected task branch is checked out in a linked worktree elsewhere.
	testing.expect(t,os.remove(taskv2_creation_path(workdir,branch))==nil)
	missing := bridge_taskv2_enrich_lease_params("agent.lease.submit",override,{agent_instance_id="test_wd3_submit"})
	defer delete(missing)
	testing.expect(t,strings.contains(missing,`"state":"missing_base"`),missing)
	registered := strings.concatenate({
		`{"registered_workdir":"`,f.path,`","registered_branch":"`,branch,
		`","registered_base_sha":"`,base,`","cwd":"`,f.path,`"}`,
	},context.temp_allocator)
	manual := bridge_taskv2_enrich_lease_params("agent.lease.submit",registered,{agent_instance_id="test_wd3_submit"})
	defer delete(manual)
	testing.expect(t,strings.contains(manual,head) && strings.contains(manual,"task-first.txt"),manual)
	testing.expect(t,strings.contains(manual,strings.concatenate({`"clone_path":"`,f.path,`"`},context.temp_allocator)),manual)
}

@(test)
test_taskv2_reopen_after_merge_fetches_and_registers_new_lifetime :: proc(t: ^testing.T) {
	origin, local: WD_Fixture
	defer wd_fixture_close(&origin)
	defer wd_fixture_close(&local)
	if !wd_fixture_open(&origin,t) || !wd_fixture_open(&local,t) do return
	wd_fixture_edit(&origin,"first-origin","first origin")
	first_origin := wd_fixture_cmd(&origin,"rev-parse","HEAD")
	_ = wd_fixture_cmd(&local,"remote","add","origin",origin.path)
	_ = wd_fixture_cmd(&local,"fetch","origin")
	_ = wd_fixture_cmd(&local,"reset","--hard","refs/remotes/origin/main")
	workdir := fmt.tprintf("%s/.heimdall/worktrees/task_reopen",local.path)
	branch :: "heimdall/task_reopen"
	post :: proc(work: Taskv2_Created_Work) -> bool {
		return work.registration.base_source=="origin_fetched" && work.registration.creation_id!=""
	}
	dest :: "origin/main"
	if !testing.expect(t,taskv2_ensure_named_worktree(local.path,workdir,"dir_reopen","task_reopen",branch,dest,post=post)) do return
	path := taskv2_creation_path(local.path,branch)
	before, saved := taskv2_read_creation(path)
	if !testing.expect(t,saved) do return
	first_id := before.registration.creation_id
	testing.expect_value(t,before.registration.base_sha,first_origin)
	testing.expect(t,taskv2_creation_marker_matches(path,"registered",first_id))

	g := WD_Git{run=wd_fixture_run,user=&local}
	_, committed := wd_git_call(g,workdir,{"commit","--allow-empty","-m","task result"})
	testing.expect_value(t,committed,0)
	merged := bridge_taskv2_merge_task_worktree(local.path,workdir,branch,"task_reopen")
	if !testing.expect(t,merged.ok,merged.detail) do return
	testing.expect(t,!bridge_taskv2_branch_exists(local.path,branch))
	testing.expect(t,!bridge_taskv2_is_checkout_root(workdir))
	testing.expect(t,taskv2_creation_marker_matches(path,"retired",first_id))

	wd_fixture_edit(&origin,"new-origin","the remote advanced")
	new_origin := wd_fixture_cmd(&origin,"rev-parse","HEAD")
	testing.expect(t,new_origin!=first_origin && new_origin!=merged.head)
	if !testing.expect(t,taskv2_ensure_named_worktree(local.path,workdir,"dir_reopen","task_reopen",branch,dest,post=post)) do return
	reopened, ready := taskv2_read_creation(path)
	if !testing.expect(t,ready) do return
	testing.expect_value(t,taskv2_read_commit(g,workdir,"HEAD"),new_origin)
	testing.expect_value(t,reopened.registration.base_sha,new_origin)
	testing.expect_value(t,reopened.registration.previous_creation_id,first_id)
	testing.expect(t,reopened.registration.creation_id!=first_id)
	testing.expect(t,taskv2_creation_marker_matches(path,"registered",reopened.registration.creation_id))
	testing.expect_value(t,wd_fixture_cmd(&local,"rev-parse","refs/remotes/origin/main"),first_origin)

	// A changed destination is not a retry of an active branch, but it is
	// valid once that branch has completed and its checkout is removed.
	_, _, redirected := taskv2_prepare_creation(local.path,workdir,"dir_reopen","task_reopen",branch,"origin/alternate")
	testing.expect(t,!redirected)
	if !testing.expect(t,bridge_taskv2_merge_task_worktree(local.path,workdir,branch,"task_reopen").ok) do return
	_ = wd_fixture_cmd(&origin,"switch","-c","alternate")
	wd_fixture_edit(&origin,"alternate-tip","new configured destination")
	alternate:=wd_fixture_cmd(&origin,"rev-parse","HEAD")
	if !testing.expect(t,taskv2_ensure_named_worktree(local.path,workdir,"dir_reopen","task_reopen",branch,"origin/alternate",post=post)) do return
	testing.expect_value(t,taskv2_read_commit(g,workdir,"HEAD"),alternate)
}
