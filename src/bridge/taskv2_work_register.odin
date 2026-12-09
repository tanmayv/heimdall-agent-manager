package main

import "core:encoding/json"
import "core:crypto"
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

// Submitted commits are pinned under refs/heimdall/tasks/<task>/<head>, so
// removing the task worktree or branch (or a later gc) cannot lose the
// evidence delivery tracking compares against the destination. One ref per
// submitted head keeps every attempt; writing the same pin twice is a no-op.
TASKV2_PIN_ROOT :: "refs/heimdall/tasks/"

taskv2_pin_task_id_ok :: proc(task: string) -> bool {
	if len(task)==0 || len(task)>128 || task[0]=='.' || strings.contains(task,"..") do return false
	for b in transmute([]byte)task {
		ok := (b>='a' && b<='z') || (b>='A' && b<='Z') || (b>='0' && b<='9') || b=='_' || b=='-' || b=='.'
		if !ok do return false
	}
	return !strings.has_suffix(task,".lock")
}

taskv2_pin_submission :: proc(g: WD_Git, path, task, head: string) -> bool {
	if strings.trim_space(path)=="" || !taskv2_pin_task_id_ok(task) || !wd_sha(head) do return false
	ref := strings.concatenate({TASKV2_PIN_ROOT,task,"/",head},context.temp_allocator)
	_, code := wd_git_call(g,path,{"update-ref",ref,head})
	return code==0
}

// bridge_taskv2_pin_after_submit pins the head an accepted submit carried as
// delivery evidence. It runs only after the Hub accepted the submit, and only
// for submissions that carry submitted_commits (placed or registered work).
bridge_taskv2_pin_after_submit :: proc(g: WD_Git, enriched, response: string) -> bool {
	vcs, has_vcs := jsonx.extract_raw_object(enriched,"vcs",true,context.temp_allocator)
	if !has_vcs do return false
	if _, carried := jsonx.extract_raw_object(vcs,"submitted_commits",true,context.temp_allocator); !carried do return false
	head := jsonx.extract_string(vcs,"head","",true,context.temp_allocator)
	path := jsonx.extract_string(vcs,"workdir","",true,context.temp_allocator)
	task_obj, has_task := jsonx.extract_raw_object(response,"task",true,context.temp_allocator)
	if !has_task do return false
	task := jsonx.extract_string(task_obj,"task_id","",true,context.temp_allocator)
	return taskv2_pin_submission(g,path,task,head)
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

taskv2_creation_marker_matches :: proc(path, suffix, id: string) -> bool {
	if id=="" do return false
	raw, err := os.read_entire_file(fmt.tprintf("%s.%s",path,suffix),context.temp_allocator)
	return err==nil && string(raw)==id
}

taskv2_creation_matches :: proc(work: Taskv2_Created_Work, directory, task, branch, destination: string) -> bool {
	r := work.registration
	return work.task_id==task && r.directory_id==directory && r.branch==branch &&
		(destination=="" || destination==r.destination_ref)
}

// A registration acknowledgement proves that checkout creation already
// happened. A successful merge also records retirement before removing the
// branch, covering the case where the acknowledgement file could not be saved.
taskv2_retire_creation :: proc(repo, branch: string) -> bool {
	path := taskv2_creation_path(repo,branch)
	if path=="" do return false
	work, found := taskv2_read_creation(path)
	if !found do return !os.exists(path)
	id := work.registration.creation_id
	if id=="" do return false
	if taskv2_write_creation(fmt.tprintf("%s.retired",path),transmute([]byte)id) do return true
	return taskv2_creation_marker_matches(path,"registered",id)
}

taskv2_prepare_creation :: proc(repo, workdir, directory, task, branch, destination: string,
	write: taskv2_write_creation_proc = taskv2_write_creation) -> (Taskv2_Created_Work, string, bool) {
	path := taskv2_creation_path(repo,branch)
	if path=="" do return {},"",false
	previous := ""
	if work, recorded := taskv2_read_creation(path); recorded {
		if !taskv2_creation_matches(work,directory,task,branch,"") do return {},"",false
		id := work.registration.creation_id
		completed := taskv2_creation_marker_matches(path,"retired",id) || taskv2_creation_marker_matches(path,"registered",id)
		if !completed || bridge_taskv2_branch_exists(repo,branch) || bridge_taskv2_is_checkout_root(workdir) {
			if !taskv2_creation_matches(work,directory,task,branch,destination) do return {},"",false
			return work,path,true
		}
		previous=id
	} else {
		// A legacy checkout may not have provenance. Do not invent it.
		if os.exists(path) do return {},"",false
		if bridge_taskv2_is_checkout_root(workdir) || bridge_taskv2_branch_exists(repo,branch) do return {},path,true
	}
	identity, known := taskv2_work_repo_identity(repo)
	if !known do return {},"",false
	base := taskv2_select_work_base(WD_Git{run=wd_git_process},repo,destination)
	if base.sha=="" do return {},"",false
	random: [16]byte
	crypto.rand_bytes(random[:])
	id, _ := hex.encode(random[:],context.temp_allocator)
	work := Taskv2_Created_Work{task,{
		directory_id=directory,branch=branch,base_sha=base.sha,base_source=base.source,
		destination_ref=base.destination,repo=identity,creation_id=string(id),previous_creation_id=previous,
	}}
	body, err := json.marshal(work,allocator=context.temp_allocator)
	// Concurrent wakes must not replace the winner of this lifetime.
	sync.mutex_guard(&taskv2_creation_mutex)
	if prior, recorded := taskv2_read_creation(path); recorded {
		if !taskv2_creation_matches(prior,directory,task,branch,"") do return {},"",false
		if prior.registration.creation_id!=previous {
			if !taskv2_creation_matches(prior,directory,task,branch,destination) do return {},"",false
			return prior,path,true
		}
	} else if previous!="" || os.exists(path) {
		return {},"",false
	}
	if err!=nil || !write(path,body) do return {},"",false
	return work,path,true
}

taskv2_checkpoint_base :: proc(repo, branch: string) -> string {
	work, ok := taskv2_read_creation(taskv2_creation_path(repo,branch))
	if ok && work.registration.branch==branch do return work.registration.base_sha
	return ""
}
