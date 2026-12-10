package main

import "core:path/filepath"
import "core:strings"
import jsonx "odin_test:lib/jsonx"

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

// bridge_taskv2_pin_after_submit pins the head an accepted submit carried. It
// runs only after the Hub accepted the submit, and only for the task's own
// work: a submission carrying submitted_commits (the placed checkout), or one
// made on the task's branch `heimdall/<task_id>` (a repo task's worktree). A
// shared checkout on another branch is never pinned.
bridge_taskv2_pin_after_submit :: proc(g: WD_Git, enriched, response: string) -> bool {
	vcs, has_vcs := jsonx.extract_raw_object(enriched,"vcs",true,context.temp_allocator)
	if !has_vcs do return false
	head := jsonx.extract_string(vcs,"head","",true,context.temp_allocator)
	path := jsonx.extract_string(vcs,"workdir","",true,context.temp_allocator)
	// The Hub's reply is the {"data":{"task":…},"meta":…} envelope; a bare
	// {"task":…} is accepted too.
	holder := response
	if data, in_data := jsonx.extract_raw_object(response,"data",true,context.temp_allocator); in_data do holder = data
	task_obj, has_task := jsonx.extract_raw_object(holder,"task",true,context.temp_allocator)
	if !has_task do return false
	task := jsonx.extract_string(task_obj,"task_id","",true,context.temp_allocator)
	_, carried := jsonx.extract_raw_object(vcs,"submitted_commits",true,context.temp_allocator)
	branch := strings.trim_prefix(jsonx.extract_string(vcs,"branch","",true,context.temp_allocator),"refs/heads/")
	if !carried && (task=="" || branch!=strings.concatenate({"heimdall/",task},context.temp_allocator)) do return false
	return taskv2_pin_submission(g,path,task,head)
}


// wd_git_common_directory resolves the repository's shared .git directory
// (the same for every worktree of one clone).
wd_git_common_directory :: proc(g: WD_Git, path: string) -> (string,bool) {
	out, status := wd_git_call(g,path,{"rev-parse","--git-common-dir"})
	if status!=0 do return "",false
	common := strings.trim_space(out)
	if common=="" do return "",false
	if !filepath.is_abs(common) {
		joined, err := filepath.join({path,common},context.temp_allocator)
		if err!=nil do return "",false
		common=joined
	}
	return bridge_os_real_path(common)
}

