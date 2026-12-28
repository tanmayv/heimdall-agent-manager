package mcp

import "core:fmt"
import vault "odin_test:lib/vault"

// Bridge_Route is one device job's routing record across its bridge attempts
// (REQ-NMU-4). The bridge seam fills it: the bridges a job of this request was
// already sent to (a fresh job never goes back to one of them, so a failed local
// bridge leads to the remote one) and what the last attempt did, for the route log.
// Fixed size, no allocation: it lives on the request's stack for at most 29 s.
Bridge_Route :: struct {
	tried:   [BRIDGE_ROUTE_TRIED_MAX]Bridge_Route_Id,
	n_tried: int,
	kind:    Bridge_Route_Kind,
	reason:  Bridge_Route_Reason,
	// The remote bridge's start status name (Start_Status_Kind), "error" when the
	// check failed, "" when it was not asked.
	start:   string,
	// The latest attempt's bridge sent a verified signed refusal (REQ-NMU-5).
	refused: bool,
	refusal: vault.Control_Refusal_Reason,
}
Bridge_Route_Id :: struct {buf: [128]u8, n: int}

// An owner has a handful of bridges; one attempt per bridge per request.
BRIDGE_ROUTE_TRIED_MAX :: 8

Bridge_Route_Kind :: enum u8 {
	None,   // no bridge was sent the job
	Local,  // the owner's own bridge
	Remote, // the owner's cloud bridge
	Early,  // the job ended before routing (mode, directory, clock, size)
}
BRIDGE_ROUTE_KIND_TEXT := [Bridge_Route_Kind]string {
	.None = "none", .Local = "local", .Remote = "remote", .Early = "early",
}

Bridge_Route_Reason :: enum u8 {
	None,         // routing not reached
	Answered,     // the bridge answered
	Failed,       // the bridge was sent the job and did not answer in time
	Handed_Over,  // the bridge was slow and an unlocked browser may answer instead
	No_Bridge,    // no eligible bridge (the remote's start status says why)
	Outdated,     // the connected cloud bridge lacks the job's feature
	List_Failed,  // the bridge list could not be read
	Not_Device,   // the grant is not in device mode
	Directory,    // the directory snapshot did not verify
	Clock,        // no trusted clock
	Token,        // no random job id
	Too_Large,    // the payload is over the job bound
	Busy,         // no free job slot
	Refused,      // the bridge sent a signed refusal (refusal says why)
}
BRIDGE_ROUTE_REASON_TEXT := [Bridge_Route_Reason]string {
	.None = "none", .Answered = "answered", .Failed = "failed", .Handed_Over = "handed_over",
	.No_Bridge = "no_bridge", .Outdated = "outdated", .List_Failed = "list_failed",
	.Not_Device = "not_device", .Directory = "directory", .Clock = "clock",
	.Token = "token", .Too_Large = "too_large", .Busy = "busy", .Refused = "refused",
}

// bridge_route_tried answers whether a job of this request already went to bridge_id.
bridge_route_tried :: proc(r: ^Bridge_Route, bridge_id: string) -> bool {
	if r == nil do return false
	for i in 0 ..< r.n_tried do if string(r.tried[i].buf[:r.tried[i].n]) == bridge_id do return true
	return false
}

// bridge_route_add records bridge_id as tried. false when the record is full or the
// id does not fit: the caller then must not send to it (one attempt per bridge stays
// provable).
bridge_route_add :: proc(r: ^Bridge_Route, bridge_id: string) -> bool {
	if r == nil do return true
	if bridge_route_tried(r, bridge_id) do return true
	if r.n_tried >= BRIDGE_ROUTE_TRIED_MAX || bridge_id == "" || len(bridge_id) > len(r.tried[0].buf) do return false
	id := &r.tried[r.n_tried]
	id.n = copy(id.buf[:], bridge_id)
	r.n_tried += 1
	return true
}

// bridge_route_last answers the bridge the latest attempt went to ("" for none).
bridge_route_last :: proc(r: ^Bridge_Route) -> string {
	if r == nil || r.n_tried == 0 do return ""
	return string(r.tried[r.n_tried - 1].buf[:r.tried[r.n_tried - 1].n])
}

// bridge_route_line is the one route log line per device job: fixed words, the
// last bridge id (only when id-shaped) and counts; never a payload, result or job.
bridge_route_line :: proc(r: ^Bridge_Route) -> string {
	bridge := bridge_route_last(r)
	if bridge == "" do bridge = "-"
	else if !vault.valid_id_value(bridge) do bridge = "invalid"
	start := r.start if r.start != "" else "-"
	return fmt.tprintf("mcp device_job route=%s reason=%s start=%s bridge=%s tried=%d", BRIDGE_ROUTE_KIND_TEXT[r.kind], BRIDGE_ROUTE_REASON_TEXT[r.reason], start, bridge, r.n_tried)
}
