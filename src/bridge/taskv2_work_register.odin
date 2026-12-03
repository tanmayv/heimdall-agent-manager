package main

import "core:encoding/json"
import "core:encoding/hex"
import hash "core:crypto/hash"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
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

// Store the immutable creation intent in the shared Git administration
// directory, before creating any branch. A failed write cannot create an
// unrecoverable checkout. Once saved, subsequent attempts reuse the same
// OID and provenance even if origin advances.
taskv2_creation_path :: proc(repo, branch: string) -> string {
	if branch == "" do return ""
	common, ok := wd_git_common_directory(WD_Git{run=wd_git_process},repo)
	if !ok do return ""
	digest: [32]byte
	hash.hash_string_to_buffer(.SHA256,branch,digest[:])
	key, _ := hex.encode(digest[:],context.temp_allocator)
	return fmt.tprintf("%s/heimdall-work-bases/%s.json",common,key)
}

taskv2_read_creation :: proc(path: string) -> (Taskv2_Created_Work, bool) {
	if path == "" do return {},false
	raw, err := os.read_entire_file(path,context.temp_allocator)
	if err!=nil do return {},false
	work: Taskv2_Created_Work
	if json.unmarshal(raw,&work,allocator=context.temp_allocator)!=nil ||
	   !wd_sha(work.registration.base_sha) {
		return {},false
	}
	return work,true
}

taskv2_write_creation :: proc(path: string, body: []byte) -> bool {
	if split := strings.last_index_byte(path,'/'); split>0 {
		if bridge_make_directory_all(path[:split])!=nil do return false
	}
	return bridge_retry_atomic_write(path,body)
}

taskv2_write_creation_proc :: #type proc(path: string, body: []byte) -> bool
taskv2_send_creation_proc :: #type proc(work: Taskv2_Created_Work) -> bool
taskv2_creation_mutex: sync.Mutex

taskv2_prepare_creation :: proc(repo, workdir, directory, task, branch, destination: string,
	write: taskv2_write_creation_proc = taskv2_write_creation) -> (Taskv2_Created_Work, string, bool) {
	path := taskv2_creation_path(repo,branch)
	if path=="" do return {},"",false
	if work, recorded := taskv2_read_creation(path); recorded {
		r := work.registration
		if work.task_id!=task || r.directory_id!=directory || r.branch!=branch ||
		   (destination!="" && destination!=r.destination_ref) {
			return {},"",false
		}
		return work,path,true
	}
	// Legacy worktrees are not rewritten. For new work, there must be a
	// usable and durably saved intent before either branch or checkout exists.
	if os.exists(path) do return {},"",false
	if bridge_taskv2_is_checkout_root(workdir) || bridge_taskv2_branch_exists(repo,branch) do return {},path,true
	identity, known := taskv2_work_repo_identity(repo)
	if !known do return {},"",false
	base := taskv2_select_work_base(WD_Git{run=wd_git_process},repo,destination)
	if base.sha=="" do return {},"",false
	work := Taskv2_Created_Work{task,{directory_id=directory,branch=branch,base_sha=base.sha,base_source=base.source,destination_ref=base.destination,repo=identity}}
	body, err := json.marshal(work,allocator=context.temp_allocator)
	// Concurrent wakes must not replace the first persisted intent. Keep
	// fetch outside the mutex and consult what won before installing.
	sync.mutex_guard(&taskv2_creation_mutex)
	if prior, recorded := taskv2_read_creation(path); recorded {
		r := prior.registration
		if prior.task_id!=task || r.directory_id!=directory || r.branch!=branch ||
		   (destination!="" && destination!=r.destination_ref) {
			return {},"",false
		}
		return prior,path,true
	}
	if os.exists(path) do return {},"",false
	if err!=nil || !write(path,body) {
		return {},"",false
	}
	return work,path,true
}

taskv2_checkpoint_base :: proc(repo, branch: string) -> string {
	work, ok := taskv2_read_creation(taskv2_creation_path(repo,branch))
	if ok && work.registration.branch==branch do return work.registration.base_sha
	return ""
}
