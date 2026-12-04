package http

import "core:strconv"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import taskchain_service "odin_test:hub/service/taskchain"

recall_feed_handler :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Taskchain_Handlers)(ctx)
	auth, ok, auth_resp := require_auth_or_bridge_token(h.auth, req)
	if !ok do return auth_resp
	if auth.kind != .Bridge_Token {
		return respond_error(domain.domain_error(.Forbidden, "bridge authentication is required"), req.request_id)
	}
	after_revision: i64
	if raw := query_value(req.query, "after_revision"); raw != "" {
		parsed, valid := strconv.parse_i64(raw, 10)
		if !valid || parsed < 0 {
			return respond_error(domain.domain_error(.Validation_Failed, "after_revision must be a non-negative integer"), req.request_id)
		}
		after_revision = parsed
	}
	limit := query_int(req.query, "limit", contracts.Recall_Feed_Default_Limit)
	if limit <= 0 do limit = contracts.Recall_Feed_Default_Limit

	page, err := taskchain_service.recall_feed_page(h.taskchains, auth, after_revision, limit, query_value(req.query, "extended") == "1")
	if err.code != .None do return respond_error(err, req.request_id)
	resp := respond_success_typed(page, req.request_id, auth_ctx_server_time(req))
	headers := make([]contracts.HTTP_Header, len(resp.headers) + 1, context.temp_allocator)
	copy(headers, resp.headers)
	headers[len(resp.headers)] = {"Cache-Control", "no-store"}
	resp.headers = headers
	return resp
}
