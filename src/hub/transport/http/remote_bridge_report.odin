package http

// POST /api/v1/remote-bridge/report (C3.2, plan docs/plans/c3-remote-bridge-runtime-increments.md
// §3.4). Body {owner, start_id, boot_token, reason}. Unauthenticated by design (public,
// charged to the client IP): the boot token of the owner's current start is the
// credential; rb.report_undecryptable decides. Every refusal, whatever check failed
// (malformed body, unknown owner, local or inactive bridge, wrong start, wrong token,
// status-read limit, unknown reason), gets REPORT_REFUSED: the same status and the
// same bytes. Nothing from the body is logged.

import "core:encoding/json"
import domain "odin_test:hub/domain"
import rb "odin_test:hub/service/remote_bridge"

REMOTE_BRIDGE_REPORT_MAX_BODY :: 4096

Remote_Bridge_Report_Handlers :: struct {
	remote_bridges: ^rb.Service,
	worker:         ^rb.Worker_Client,
}

@(private = "file")
Report_Wire :: struct {
	owner:      string,
	start_id:   string,
	boot_token: string,
	reason:     string,
}

// remote_bridge_report_refused is the one refusal: fixed status, fixed body (no
// request id, no server time, no detail).
remote_bridge_report_refused :: proc() -> Response {
	return respond_error(domain.domain_error(.Forbidden, "report refused"), "")
}

remote_bridge_report_handler :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Remote_Bridge_Report_Handlers)(ctx)
	if h == nil || h.remote_bridges == nil do return remote_bridge_report_refused()
	if len(req.body) == 0 || len(req.body) > REMOTE_BRIDGE_REPORT_MAX_BODY do return remote_bridge_report_refused()
	wire: Report_Wire
	if json.unmarshal(transmute([]u8)req.body, &wire, allocator = context.temp_allocator) != nil do return remote_bridge_report_refused()
	accepted, err := rb.report_undecryptable(h.remote_bridges, h.worker, rb.Report{
		owner = domain.User_ID(wire.owner), start_id = wire.start_id, boot_token = wire.boot_token, reason = wire.reason,
	})
	if !accepted do return remote_bridge_report_refused()
	// Accepted, but the move did not commit (e.g. a concurrent transition): the
	// reporter holds the right token, so it may learn to retry.
	if err.code != .None do return respond_error(domain.domain_error(.Conflict, "report not applied; retry"), req.request_id)
	return respond_success(`{"accepted":true}`, req.request_id, auth_ctx_server_time(req))
}
