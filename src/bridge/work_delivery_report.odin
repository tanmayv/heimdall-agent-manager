package main

import "core:encoding/json"
import vm "core:mem/virtual"
import "core:fmt"
import "core:strings"
import domain "odin_test:hub/domain"
import httpc "odin_test:lib/httpc"

WD_Key :: struct { task_id, branch: string }
WD_Post :: #type proc(user: rawptr, report: domain.Work_Report) -> bool
WD_Inventory_Page :: #type proc(user: rawptr, since: i64, cursor: string) -> (domain.Work_Inventory, bool)

// Buffers the exact unacknowledged body and its inventory watermark. After a failure this body is retried
// before a later observation is sent, even across a WebSocket reconnect.
WD_Reporter :: struct {
	sent: map[WD_Key]domain.Work_Observation,
	pending: domain.Work_Report,
	storage: vm.Arena,
	storage_ready: bool,
	last_attempt, last_ack: i64,
	want_full: bool,
}

WD_REPORT_INTERVAL_MS :: 2_000
WD_REPORT_HEARTBEAT_MS :: 30_000

wd_clone_observation :: proc(r: domain.Work_Observation, allocator := context.allocator) -> domain.Work_Observation {
	v := r
	v.task_id=strings.clone(r.task_id,allocator)
	v.branch=strings.clone(r.branch,allocator)
	v.base_sha=strings.clone(r.base_sha,allocator)
	v.head_sha=strings.clone(r.head_sha,allocator)
	v.dest_sha=strings.clone(r.dest_sha,allocator)
	v.submitted_bucket=strings.clone(r.submitted_bucket,allocator)
	v.submitted_dest_sha=strings.clone(r.submitted_dest_sha,allocator)
	// Bucket and cause may come from JSON too.
	v.bucket=strings.clone(r.bucket,allocator)
	v.cause=strings.clone(r.cause,allocator)
	return v
}

wd_delete_observation :: proc(r: domain.Work_Observation) {
	delete(r.task_id); delete(r.branch); delete(r.base_sha); delete(r.head_sha)
	delete(r.dest_sha); delete(r.bucket); delete(r.cause)
	delete(r.submitted_bucket); delete(r.submitted_dest_sha)
}

wd_report_forget :: proc(r: ^WD_Reporter, key: WD_Key) {
	for row in r.pending.rows {
		if key.task_id==row.task_id && key.branch==row.branch {
			// An authoritative inventory tombstone can make an unacknowledged
			// batch un-replayable. Preserve the last acked observations.
			r.pending={}
			r.want_full=true
			free_all(vm.arena_allocator(&r.storage))
			break
		}
	}
	if old, found := r.sent[key]; found {
		delete_key(&r.sent,key)
		wd_delete_observation(old)
	}
}

wd_report_destroy :: proc(r: ^WD_Reporter) {
	for _, old in r.sent do wd_delete_observation(old)
	delete(r.sent)
	if r.storage_ready do vm.arena_destroy(&r.storage)
	r^={}
}

// now is monotonic milliseconds. Origin-only changes need no row writes.
wd_report_tick :: proc(r: ^WD_Reporter, report: domain.Work_Report, rows: []domain.Work_Observation, now: i64, post: WD_Post, user: rawptr) -> bool {
	if r.last_attempt!=0 && now-r.last_attempt<WD_REPORT_INTERVAL_MS do return false
	if r.pending.kind=="" {
		pending := make([dynamic]domain.Work_Observation,context.temp_allocator)
		for row in rows {
			old, found := r.sent[WD_Key{row.task_id,row.branch}]
			if r.want_full || !found || old!=row do append(&pending,row)
		}
		if len(pending)==0 && !r.want_full && r.last_ack!=0 && now-r.last_ack<WD_REPORT_HEARTBEAT_MS do return false
		if !r.storage_ready {
			if vm.arena_init_growing(&r.storage)!=nil do return false
			r.storage_ready=true
		}
		storage := vm.arena_allocator(&r.storage)
		r.pending=report
		r.pending.kind="heartbeat"
		if len(pending)>0 do r.pending.kind="delta"
		if r.want_full do r.pending.kind="full_snapshot"
		r.want_full=false
		r.pending.directory_id=strings.clone(report.directory_id,storage)
		r.pending.destination_ref=strings.clone(report.destination_ref,storage)
		r.pending.repo.remote_url_norm=strings.clone(report.repo.remote_url_norm,storage)
		r.pending.repo.root_sha=strings.clone(report.repo.root_sha,storage)
		r.pending.repo.provider=strings.clone(report.repo.provider,storage)
		if tip, set := report.origin_tip.?; set {
			r.pending.origin_tip=domain.Work_Origin_Tip{strings.clone(tip.sha,storage),strings.clone(tip.fetched_at,storage)}
		}
		r.pending.rows=make([]domain.Work_Observation,len(pending),storage)
		for row, i in pending do r.pending.rows[i]=wd_clone_observation(row,storage)
	}
	r.last_attempt=now
	if !post(user,r.pending) do return false
	if r.sent==nil do r.sent=make(map[WD_Key]domain.Work_Observation)
	for row in r.pending.rows {
		key := WD_Key{row.task_id,row.branch}
		if old, found := r.sent[key]; found {
			delete_key(&r.sent,key)
			wd_delete_observation(old)
		}
		copy := wd_clone_observation(row)
		r.sent[WD_Key{copy.task_id,copy.branch}]=copy
	}
	r.last_ack=now
	r.pending={}
	free_all(vm.arena_allocator(&r.storage))
	return true
}

wd_inventory_http :: proc(_: rawptr, since: i64, cursor: string) -> (domain.Work_Inventory, bool) {
	token, _ := bridge_credential_peek(context.temp_allocator)
	if token=="" do return {},false
	headers := [?]httpc.Header{httpc.bearer(token)}
	query := make([dynamic]httpc.Query_Param,context.temp_allocator)
	append(&query,httpc.Query_Param{"limit","200"})
	if since>=0 do append(&query,httpc.Query_Param{"since_revision",fmt.tprintf("%d",since)})
	if cursor!="" do append(&query,httpc.Query_Param{"cursor",cursor})
	response, err := bridge_hub_http_send({
		method=.GET,url=bridge_hub_url(),path={"api","v1","bridges","work-delivery","inventory"},
		headers=headers[:],query=query[:],timeout_ms=10_000,
	})
	defer httpc.response_destroy(&response)
	if err!=.None || response.status!=200 do return {},false
	body: struct { data: Maybe(domain.Work_Inventory) }
	if json.unmarshal_string(httpc.text(response),&body,allocator=context.temp_allocator)!=nil do return {},false
	return body.data.?
}

wd_report_http :: proc(_: rawptr, report: domain.Work_Report) -> bool {
	token, _ := bridge_credential_peek(context.temp_allocator)
	if token=="" do return false
	headers := [?]httpc.Header{
		httpc.bearer(token),
		{domain.WORK_REPORT_INVENTORY_HEADER,fmt.tprintf("%d",report.inventory_revision)},
	}
	response, err := bridge_hub_http_send({
		method=.POST,url=bridge_hub_url(),path={"api","v1","bridges","work-delivery","report"},
		headers=headers[:],body=httpc.json_body(report),timeout_ms=10_000,
	})
	defer httpc.response_destroy(&response)
	if err!=.None || response.status!=200 do return false
	body: struct { data: struct { accepted: bool } }
	return json.unmarshal_string(httpc.text(response),&body,allocator=context.temp_allocator)==nil && body.data.accepted
}
