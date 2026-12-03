package main

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import domain "odin_test:hub/domain"
import httpc "odin_test:lib/httpc"
import jsonx "odin_test:lib/jsonx"

taskv2_work_repo_identity :: proc(path: string) -> (domain.Work_Repo_Identity, bool) {
	g := WD_Git{run=wd_git_process}
	origin, ok := wd_read_origin(g,path)
	if !ok do return {},false
	if origin.url != "" do return {provider="git",remote_url_norm=origin.url},true
	out, status := wd_git_call(g,path,{"rev-list","--max-parents=0","HEAD"})
	if status != 0 do return {},false
	root := ""
	for sha in strings.split_lines_iterator(&out) {
		if wd_sha(sha) && (root=="" || sha<root) do root=sha
	}
	return {provider="git",root_sha=root},root!=""
}

bridge_taskv2_register_path_rpc :: proc(request_id, params: string, rec: Bridge_Local_Agent_Token_Record) -> string {
	path := jsonx.extract_string(params,"path","",true,context.temp_allocator)
	task := jsonx.extract_string(params,"task_id","",true,context.temp_allocator)
	branch := strings.trim_prefix(jsonx.extract_string(params,"branch","",true,context.temp_allocator),"refs/heads/")
	base := jsonx.extract_string(params,"base_sha","",true,context.temp_allocator)
	root, found := bridge_os_real_path(path)
	if !found || root != bridge_taskv2_git_toplevel(path) || !wd_fetch_branch(branch) {
		return bridge_local_response_error(request_id,"invalid_worktree","--path must name a Git worktree root")
	}
	g := WD_Git{run=wd_git_process}
	ref, rc := wd_git_call(g,root,{"symbolic-ref","-q","HEAD"})
	if rc != 0 || strings.trim_space(ref) != fmt.tprintf("refs/heads/%s",branch) {
		return bridge_local_response_error(request_id,"invalid_worktree","the requested branch is not checked out at --path")
	}
	repo, known := taskv2_work_repo_identity(root)
	if !known do return bridge_local_response_error(request_id,"invalid_worktree","could not identify the Git repository")
	body, err := json.marshal(domain.Work_Registration{path=root,branch=branch,base_sha=base,repo=repo},allocator=context.temp_allocator)
	if err != nil do return bridge_local_response_error(request_id,"internal","could not encode branch registration")
	relay := bridge_local_relay_raw(.POST, route_path("api","v1","tasks",task,"branch","register"),nil,string(body),rec)
	if !relay.ok do return bridge_local_relay_failure(request_id,"Hub relay failed",relay)
	if relay.status < 200 || relay.status >= 300 do return bridge_local_response_error(request_id,"hub_error",relay.body)
	return bridge_local_response_data(request_id, relay.body)
}

Taskv2_Created_Work :: struct {
	task_id: string,
	registration: domain.Work_Registration,
}

taskv2_created_post :: proc(work: Taskv2_Created_Work) -> bool {
	token, _ := bridge_credential_peek(context.temp_allocator)
	if token=="" do return false
	headers := [?]httpc.Header{httpc.bearer(token)}
	response, err := bridge_hub_http_send({
		method=.POST,url=bridge_hub_url(),path={"api","v1","bridges","work-delivery","register"},
		headers=headers[:],body=httpc.json_body(work),timeout_ms=10_000,
	})
	defer httpc.response_destroy(&response)
	return err==.None && response.status==200
}

// The administrative Git directory is outside the worktree's tracked files.
// Keep the immutable snapshot until the Hub acknowledges it so a repeated
// wake can register the original base even after the branch has advanced.
taskv2_register_created_work :: proc(repo, workdir, directory, task, branch: string, base: Taskv2_Work_Base) {
	if directory=="" || task=="" do return
	g := WD_Git{run=wd_git_process}
	dir, status := wd_git_call(g,workdir,{"rev-parse","--absolute-git-dir"})
	if status!=0 || strings.trim_space(dir)=="" do return
	path := fmt.tprintf("%s/heimdall-pending-registration.json",strings.trim_space(dir))
	if base.sha!="" {
		identity, ok := taskv2_work_repo_identity(repo)
		if !ok do return
		work := Taskv2_Created_Work{task,{directory_id=directory,branch=branch,base_sha=base.sha,base_source=base.source,destination_ref=base.destination,repo=identity}}
		body, err := json.marshal(work,allocator=context.temp_allocator)
		if err!=nil || !bridge_retry_atomic_write(path,body) do return
	}
	raw, read_err := os.read_entire_file(path,context.temp_allocator)
	if read_err!=nil do return
	work: Taskv2_Created_Work
	if json.unmarshal(raw,&work,allocator=context.temp_allocator)!=nil ||
	   work.task_id!=task || work.registration.directory_id!=directory || work.registration.branch!=branch {
		return
	}
	if taskv2_created_post(work) do _=os.remove(path)
}
