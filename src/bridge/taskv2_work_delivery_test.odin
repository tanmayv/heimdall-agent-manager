package main

import "core:encoding/json"
import "core:fmt"
import "core:os"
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
