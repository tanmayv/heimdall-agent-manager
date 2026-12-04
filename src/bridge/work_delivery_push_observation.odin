package main

import "base:runtime"
import "core:strings"
import "core:sync"

WD_Push_Rejection :: struct { head: string, sequence: u64 }
bridge_wd_push_mutex: sync.Mutex
bridge_wd_push_sequence: u64
bridge_wd_push_rejection_order: u64
bridge_wd_rejections: map[string]WD_Push_Rejection
WD_MAX_REJECTIONS :: 1024

wd_git_push_non_ff :: proc(message: string) -> bool {
	stderr := message
	for line in strings.split_lines_iterator(&stderr) {
		if strings.contains(line,"[rejected]") &&
			(strings.has_suffix(strings.trim_space(line),"(non-fast-forward)") ||
			 strings.has_suffix(strings.trim_space(line),"(fetch first)")) { return true }
	}
	return false
}

// Observe only an existing owner action. The worker never initiates a push.
// The head check fences a rejection from later commits to the same branch.
bridge_work_delivery_note_push :: proc(path, head: string, rejected: bool, scoped := false) {
	if path=="" || (rejected && !wd_sha(head)) do return
	context.allocator=runtime.heap_allocator()
	sync.mutex_guard(&bridge_wd_push_mutex)
	old, found := bridge_wd_rejections[path]
	if rejected && found && old.head==head do return
	if !rejected && !found do return
	if found {
		delete(old.head)
		if !rejected {
			for owned in bridge_wd_rejections {
				if owned==path {
					delete_key(&bridge_wd_rejections,owned)
					delete(owned)
					break
				}
			}
		}
	}
	// Ticket actions schedule a root-scoped refresh themselves. Only legacy
	// callers without a resolved ticket root use the bridge-wide signal.
	if !scoped do _ = sync.atomic_add(&bridge_wd_push_sequence,1)
	bridge_wd_push_rejection_order+=1
	seq := bridge_wd_push_rejection_order
	if !rejected do return
	if bridge_wd_rejections==nil do bridge_wd_rejections=make(map[string]WD_Push_Rejection)
	if found {
		bridge_wd_rejections[path]={strings.clone(head),seq}
		return
	}
	if len(bridge_wd_rejections)>=WD_MAX_REJECTIONS {
		key := ""
		minimum := max(u64)
		for candidate, entry in bridge_wd_rejections {
			if entry.sequence<minimum { minimum=entry.sequence; key=candidate }
		}
		if key!="" {
			delete(bridge_wd_rejections[key].head)
			delete_key(&bridge_wd_rejections,key)
			delete(key)
		}
	}
	bridge_wd_rejections[strings.clone(path)]={strings.clone(head),seq}
}

bridge_work_delivery_push_rejected :: proc(path, head: string) -> bool {
	if path=="" || head=="" do return false
	sync.mutex_guard(&bridge_wd_push_mutex)
	entry, found := bridge_wd_rejections[path]
	return found && entry.head==head
}
