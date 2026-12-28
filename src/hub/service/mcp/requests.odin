package mcp

import "base:runtime"
import "core:strings"
import "core:sync"

Request_Slot :: struct {active,cancelled:bool,key,id:string,generation:u64}
Request_Handle :: struct {slot:int,generation:u64}
REQUEST_REGISTRY_SLOTS :: 64
Request_Registry :: struct {mutex:sync.Mutex,slots:[REQUEST_REGISTRY_SLOTS]Request_Slot}
// In-flight MCP tool calls per connection token. Matches the per-owner device job
// cap so a client's parallel fan-out is not refused "busy" first (REQ-NMU-3).
REQUEST_KEY_MAX :: WORKER_OWNER_JOB_MAX
#assert(REQUEST_KEY_MAX<REQUEST_REGISTRY_SLOTS)
request_begin :: proc(r:^Request_Registry,key,id:string)->(Request_Handle,bool) {
	sync.mutex_lock(&r.mutex);defer sync.mutex_unlock(&r.mutex)
	count:=0
	for slot in r.slots do if slot.active && slot.key==key {
		if slot.id==id do return {},false
		count+=1
	}
	if count>=REQUEST_KEY_MAX do return {},false
	for &slot,i in r.slots do if !slot.active {
		slot.generation+=1;slot.active=true;slot.cancelled=false
		slot.key=strings.clone(key,runtime.heap_allocator());slot.id=strings.clone(id,runtime.heap_allocator())
		return {i,slot.generation},true
	}
	return {},false
}
request_cancel :: proc(r:^Request_Registry,key,id:string) {
	sync.mutex_lock(&r.mutex);defer sync.mutex_unlock(&r.mutex)
	for &slot in r.slots do if slot.active && slot.key==key && slot.id==id do slot.cancelled=true
}
request_cancelled :: proc(r:^Request_Registry,h:Request_Handle)->bool {
	sync.mutex_lock(&r.mutex);defer sync.mutex_unlock(&r.mutex)
	if h.slot<0 || h.slot>=len(r.slots) do return true
	s:=&r.slots[h.slot]
	return !s.active || s.generation!=h.generation || s.cancelled
}
request_end :: proc(r:^Request_Registry,h:Request_Handle) {
	sync.mutex_lock(&r.mutex);defer sync.mutex_unlock(&r.mutex)
	if h.slot<0 || h.slot>=len(r.slots) do return
	s:=&r.slots[h.slot]
	if !s.active || s.generation!=h.generation do return
	delete(s.key,runtime.heap_allocator());delete(s.id,runtime.heap_allocator());s.key="";s.id="";s.active=false
}
