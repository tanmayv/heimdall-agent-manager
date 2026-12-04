package main

import "core:encoding/json"
import "base:runtime"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import "core:time"
import "odin_test:contracts"
import "odin_test:lib/ws"

// The worktree comes from Git, never from a caller-supplied path. Compare the
// exact full ref and reject ambiguous checkouts even if Git lists both.
wd_action_worktree :: proc(g: WD_Git, root, branch: string) -> (path, head: string, ok: bool) {
	if !wd_fetch_branch(branch) do return
	ref := fmt.tprintf("refs/heads/%s",branch)
	out, code := wd_git_call(g,root,{"worktree","list","--porcelain","-z"})
	if code!=0 || len(out)>=BRIDGE_PROCESS_OUTPUT_LIMIT do return
	tree: WD_Tree
	for len(out)>0 {
		line := wd_split(&out,"\x00")
		switch {
		case strings.has_prefix(line,"worktree "): tree.path=line[len("worktree "):]
		case strings.has_prefix(line,"branch "): tree.branch=line[len("branch "):]
		case strings.has_prefix(line,"HEAD "): tree.sha=line[len("HEAD "):]
		case line=="":
			if tree.branch==ref {
				if path!="" || tree.path=="" || !wd_sha(tree.sha) do return "","",false
				path,head=tree.path,tree.sha
			}
			tree={}
		}
	}
	if path=="" do return "","",false
	actual, status := wd_git_call(g,path,{"symbolic-ref","--quiet","HEAD"})
	if status!=0 || strings.trim_space(actual)!=ref do return "","",false
	tip, tip_status := wd_git_call(g,path,{"rev-parse","--verify","HEAD"})
	if tip_status!=0 || strings.trim_space(tip)!=head do return "","",false
	return path,head,true
}

wd_action_upstream :: proc(g: WD_Git, path,branch: string) -> (remote, ref, target: string, ok: bool) {
	full := fmt.tprintf("refs/heads/%s",branch)
	out, status := wd_git_call(g,path,{"for-each-ref","--format=%(refname)%00%(upstream:remotename)%00%(upstream:remoteref)","--",full})
	if status!=0 || strings.count(out,"\n")!=1 || wd_split(&out,"\x00")!=full do return
	remote=wd_split(&out,"\x00")
	ref=strings.trim_space(out)
	name := strings.trim_prefix(ref,"refs/heads/")
	if remote=="." || !wd_fetch_branch(remote) || name==ref || !wd_fetch_branch(name) do return "","","",false
	return remote,ref,fmt.tprintf("%s/%s",remote,name),true
}

wd_action_execute :: proc(g: WD_Git, cmd: contracts.Work_Delivery_Git_Command) -> (r: contracts.Work_Delivery_Git_Result) {
	r.type="work_delivery_git_result"
	r.command_id=cmd.command_id
	defer if !cmd.preview do bridge_wd_note_action(cmd.root,cmd.action=="push" && r.ok)
	path,head,found := wd_action_worktree(g,cmd.root,cmd.branch)
	if !found { r.code="worktree_unavailable"; return }
	switch cmd.action {
	case "commit":
		if cmd.preview || strings.trim_space(cmd.message)=="" || len(cmd.message)>4096 || strings.contains(cmd.message,"\x00") {
			r.code="invalid_commit_message"; return
		}
		if _,code := wd_git_call(g,path,{"rev-parse","--verify","--quiet","MERGE_HEAD"}); code==0 {
			r.code="merge_in_progress"; return
		}
		if _,code := wd_git_call(g,path,{"add","--all","--","."}); code!=0 {
			r.code="stage_failed"; return
		}
		if _,code := wd_git_call(g,path,{"commit","--no-gpg-sign","-m",cmd.message}); code!=0 {
			r.code="commit_failed"; return
		}
	case "merge":
		parent, valid := wd_destination_branch(cmd.destination)
		if !valid || parent==cmd.branch { r.code="invalid_parent"; return }
		r.target=fmt.tprintf("refs/heads/%s",parent)
		if cmd.preview {
			_, exists := wd_action_tip(g,path,r.target)
			r.ok=exists
			if !exists do r.code="parent_unavailable"
			return
		}
		if cmd.target!=r.target { r.code="target_changed"; return }
		parent_head: string
		r.code=wd_action_merge(g,cmd.root,path,head,parent,r.target,&parent_head)
		if r.code=="merge_conflict" do bridge_wd_note_merge_conflict(path,head,parent_head)
		r.ok=r.code==""
		return
	case "push":
		remote,ref,target,ok := wd_action_upstream(g,path,cmd.branch)
		if !ok { r.code="no_upstream"; return }
		r.target=target
		if cmd.preview { r.ok=true; return }
		if cmd.target!=target { r.code="target_changed"; return }
		// Pin the exact observed head. Do not inherit push.default, configured
		// refspecs, follow-tags, or any force behavior.
		out,code := wd_git_call(g,path,{"push","--porcelain","--no-follow-tags","--recurse-submodules=no","--",remote,fmt.tprintf("%s:%s",head,ref)},90*time.Second)
		if code!=0 {
			r.code="push_failed"
			if wd_git_push_non_ff(out) {
				bridge_work_delivery_note_push(path,head,true,scoped=true)
				r.code="push_rejected"
			}
			return
		}
		bridge_work_delivery_note_push(path,head,false,scoped=true)
	case:
		r.code="invalid_action"; return
	}
	r.ok=true
	return
}

wd_action_tip :: proc(g: WD_Git, path, ref: string) -> (string, bool) {
	out, code := wd_git_call(g,path,{"rev-parse","--verify","--end-of-options",ref})
	tip := strings.trim_space(out)
	return tip, code==0 && wd_sha(tip)
}

wd_action_clean :: proc(g: WD_Git, path: string) -> bool {
	out, code := wd_git_call(g,path,{"status","--porcelain=v2","-z","--untracked-files=normal"})
	if code!=0 || out!="" do return false
	for ref in ([]string{"MERGE_HEAD","CHERRY_PICK_HEAD","REVERT_HEAD","REBASE_HEAD"}) {
		if _, status := wd_git_call(g,path,{"rev-parse","--verify","--quiet",ref}); status!=1 do return false
	}
	return true
}

// Never switches the ticket checkout, deletes a branch, or publishes the
// parent. A checked-out parent is updated by Git so its index stays in sync.
wd_action_merge :: proc(g: WD_Git, root, path, head, parent, ref: string, expected_parent: ^string) -> string {
	if !wd_action_clean(g,path) do return "ticket_not_clean"
	old, exists := wd_action_tip(g,path,ref)
	if !exists do return "parent_unavailable"
	expected_parent^=old
	worktree, parent_head, checked_out := wd_action_worktree(g,root,parent)
	if checked_out {
		if parent_head!=old do return "parent_changed"
		return wd_action_merge_checked_out(g,worktree,ref,old,head)
	}
	// Reserve the unchecked parent through Git's normal worktree rules. Never
	// update its branch ref behind a checkout that may have appeared since the
	// inventory read.
	slot, checkout, made := wd_action_temp_checkout(g,path,parent,false)
	if !made do return "parent_unavailable"
	defer _=os.remove(slot) // never recursively delete a worktree
	result: string
	actual, status := wd_git_call(g,checkout,{"symbolic-ref","--quiet","HEAD"})
	tip, valid := wd_action_tip(g,checkout,"HEAD")
	if status!=0 || strings.trim_space(actual)!=ref || !valid || tip!=old {
		result="parent_changed"
	} else {
		result=wd_action_merge_checkout(g,checkout,head)
	}
	if _, code := wd_git_call(g,path,{"worktree","remove","--",checkout}); code!=0 && result=="" do return "parent_cleanup_failed"
	return result
}

// Git's ort strategy can overwrite ignored paths during a three-way merge
// despite --no-overwrite-ignore. Merge in a fresh detached checkout, then
// install the result with Git's guarded fast-forward path. This also protects
// files that appear after the initial cleanliness check.
wd_action_merge_checked_out :: proc(g: WD_Git, worktree, ref, old, head: string) -> string {
	if !wd_action_clean(g,worktree) do return "parent_not_clean"
	_, ff := wd_git_call(g,worktree,{"merge-base","--is-ancestor",old,head})
	if ff!=0 && ff!=1 do return "merge_failed"
	result := head
	if ff==1 {
		_, contained := wd_git_call(g,worktree,{"merge-base","--is-ancestor",head,old})
		if contained==0 do return ""
		if contained!=1 do return "merge_failed"
		slot, checkout, made := wd_action_temp_checkout(g,worktree,old,true)
		if !made do return "parent_unavailable"
		defer _=os.remove(slot)
		merged := wd_action_merge_checkout(g,checkout,head)
		observed, valid := wd_action_tip(g,checkout,"HEAD")
		if _, code := wd_git_call(g,worktree,{"worktree","remove","--",checkout}); code!=0 do return "parent_cleanup_failed"
		if merged!="" do return merged
		if !valid do return "merge_failed"
		result=observed
	}
	actual, code := wd_git_call(g,worktree,{"symbolic-ref","--quiet","HEAD"})
	tip, valid := wd_action_tip(g,worktree,"HEAD")
	if code!=0 || strings.trim_space(actual)!=ref || !valid || tip!=old do return "parent_changed"
	return wd_action_merge_checkout(g,worktree,result,fast_forward_only=true)
}

wd_action_temp_checkout :: proc(g: WD_Git, repo, start: string, detached: bool) -> (slot, checkout: string, ok: bool) {
	temp, temp_err := os.temp_directory(context.temp_allocator)
	if temp_err!=nil do return
	slot_err: os.Error
	slot, slot_err = os.make_directory_temp(temp,"ham-wd-merge-*",context.temp_allocator)
	if slot_err!=nil do return
	defer if !ok do _=os.remove(slot)
	checkout_path, path_err := filepath.join({slot,"parent"},context.temp_allocator)
	if path_err!=nil do return
	checkout=checkout_path
	args := []string{"worktree","add","--checkout","--",checkout,start}
	if detached do args={"worktree","add","--detach","--checkout","--",checkout,start}
	_, code := wd_git_call(g,repo,args,30*time.Second)
	ok=code==0
	return
}

wd_action_merge_checkout :: proc(g: WD_Git, worktree, head: string, fast_forward_only := false) -> string {
	if !wd_action_clean(g,worktree) do return "parent_not_clean"
	ff := "--ff-only" if fast_forward_only else "--ff"
	if _, code := wd_git_call(g,worktree,{"-c","rerere.enabled=false","merge",ff,"--no-squash","--commit","--no-edit","--no-autostash","--no-gpg-sign","--no-overwrite-ignore","--",head},30*time.Second); code==0 do return ""
	if _, code := wd_git_call(g,worktree,{"rev-parse","--verify","--quiet","MERGE_HEAD"}); code==0 {
		conflicts, diff_code := wd_git_call(g,worktree,{"diff","--name-only","--diff-filter=U","-z","--"})
		if _, abort_code := wd_git_call(g,worktree,{"merge","--abort"}); abort_code!=0 do return "merge_abort_failed"
		if diff_code==0 && conflicts!="" do return "merge_conflict"
	}
	return "merge_failed"
}

WD_Local_Merge_Conflict :: struct { head, parent: string }
bridge_wd_merge_conflicts: map[string]WD_Local_Merge_Conflict

// Preserve evidence of a refused local merge even when the remote couldn't be
// verified or the scanner is using its older Git fallback. Both heads must
// still match; an edited parent or a new ticket commit retires the evidence.
bridge_wd_note_merge_conflict :: proc(path, head, parent: string) {
	if path=="" || !wd_sha(head) || !wd_sha(parent) do return
	context.allocator=runtime.heap_allocator()
	sync.mutex_guard(&bridge_wd_action_refresh_mutex)
	if bridge_wd_merge_conflicts==nil do bridge_wd_merge_conflicts=make(map[string]WD_Local_Merge_Conflict)
	if old, exists := bridge_wd_merge_conflicts[path]; exists {
		delete(old.head)
		delete(old.parent)
		bridge_wd_merge_conflicts[path]={strings.clone(head),strings.clone(parent)}
		return
	}
	if len(bridge_wd_merge_conflicts)>=WD_MAX_REJECTIONS {
		for key, old in bridge_wd_merge_conflicts {
			delete_key(&bridge_wd_merge_conflicts,key)
			delete(old.head)
			delete(old.parent)
			delete(key)
			break
		}
	}
	bridge_wd_merge_conflicts[strings.clone(path)]={strings.clone(head),strings.clone(parent)}
}

bridge_wd_has_merge_conflict :: proc(path, head, parent: string) -> bool {
	if path=="" || head=="" || parent=="" do return false
	sync.mutex_guard(&bridge_wd_action_refresh_mutex)
	old, exists := bridge_wd_merge_conflicts[path]
	return exists && old.head==head && old.parent==parent
}

bridge_wd_action_refresh_mutex: sync.Mutex
bridge_wd_action_refresh: map[string]bool // repo root -> verify origin after a successful push

bridge_wd_note_action :: proc(root: string, fetch: bool) {
	if root=="" do return
	context.allocator=runtime.heap_allocator()
	sync.mutex_guard(&bridge_wd_action_refresh_mutex)
	if old, found := bridge_wd_action_refresh[root]; found {
		bridge_wd_action_refresh[root]=old || fetch
	} else {
		if len(bridge_wd_action_refresh)>=WD_MAX_REJECTIONS do return
		if bridge_wd_action_refresh==nil do bridge_wd_action_refresh=make(map[string]bool)
		bridge_wd_action_refresh[strings.clone(root)]=fetch
	}
}

bridge_wd_take_actions :: proc() -> map[string]bool {
	context.allocator=runtime.heap_allocator()
	sync.mutex_guard(&bridge_wd_action_refresh_mutex)
	if len(bridge_wd_action_refresh)==0 do return nil
	refresh := make(map[string]bool,len(bridge_wd_action_refresh),context.temp_allocator)
	for root, fetch in bridge_wd_action_refresh {
		refresh[strings.clone(root,context.temp_allocator)]=fetch
		delete(root)
	}
	clear(&bridge_wd_action_refresh)
	return refresh
}

bridge_handle_work_delivery_git :: proc(conn: ^ws.Connection, kind,text: string) -> bool {
	if kind!="work_delivery_git" do return false
	cmd: contracts.Work_Delivery_Git_Command
	if json.unmarshal(transmute([]byte)text,&cmd,allocator=context.temp_allocator)!=nil || cmd.command_id=="" do return true
	if cached,ok := bridge_runtime_cached_command(cmd.command_id); ok {
		_ = bridge_hub_send(conn,cached)
		return true
	}
	result := wd_action_execute(WD_Git{run=wd_git_process},cmd)
	if body,err := json.marshal(result,allocator=context.temp_allocator); err==nil {
		bridge_runtime_cache_command(cmd.command_id,string(body))
		_ = bridge_hub_send(conn,string(body))
	}
	return true
}
