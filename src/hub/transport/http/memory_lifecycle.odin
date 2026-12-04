package http

import "core:encoding/json"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import content "odin_test:hub/service/content"
import cards "odin_test:hub/service/card"

memory_usage_handler :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Content_Handlers)(ctx)
	auth, ok, resp := require_auth_or_bridge_token(h.auth, req)
	if !ok do return resp
	if auth.kind != .Bridge_Token do return respond_error(domain.domain_error(.Forbidden, "bridge authentication is required"), req.request_id)
	report: contracts.Memory_Usage_Report
	if len(req.body) > 65536 || json.unmarshal_string(req.body, &report, allocator = context.temp_allocator) != nil {
		return respond_error(domain.domain_error(.Validation_Failed, "invalid memory usage report"), req.request_id)
	}
	if err := content.record_memory_usage(h.content, auth, report); err.code != .None do return respond_error(err, req.request_id)
	return respond_success("{}", req.request_id, auth_ctx_server_time(req))
}

memory_archive_metadata_handler :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Content_Handlers)(ctx)
	auth, ok, resp := require_auth_or_bridge_token(h.auth, req)
	if !ok do return resp
	if auth.kind != .Bridge_Token || auth.user_id == "" || auth.user_id == "system" do return respond_error(domain.domain_error(.Forbidden, "bridge authentication is required"), req.request_id)
	after := query_value(req.query, "after_id")
	if after != "" && !contracts.memory_usage_id_valid(after) do return respond_error(domain.domain_error(.Validation_Failed, "invalid archive cursor"), req.request_id)
	repo := h.content.content
	page, err := repo.list_memory_archive(repo.ctx, domain.User_ID(auth.user_id), after)
	if err.code != .None do return respond_error(err, req.request_id)
	return respond_success_typed(page, req.request_id, auth_ctx_server_time(req))
}

memory_archive_suggestions_handler :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Agent_Action_Handlers)(ctx)
	auth, ok, resp := require_auth_or_bridge_token(h.auth, req)
	if !ok do return resp
	if auth.kind != .Bridge_Token || auth.user_id == "" || auth.user_id == "system" do return respond_error(domain.domain_error(.Forbidden, "bridge authentication is required"), req.request_id)
	report: contracts.Memory_Archive_Suggestions
	if len(req.body) > 131072 || json.unmarshal_string(req.body, &report, allocator = context.temp_allocator) != nil ||
	   len(report.memories) < 1 || len(report.memories) > contracts.MEMORY_USAGE_BATCH_MAX {
		return respond_error(domain.domain_error(.Validation_Failed, "invalid archive suggestion batch"), req.request_id)
	}
	for row in report.memories {
		if !contracts.memory_usage_id_valid(row.memory_id) do return respond_error(domain.domain_error(.Validation_Failed, "invalid memory id"), req.request_id)
		if err := cards.suggest_memory_archive(h.cards, auth, row); err.code != .None do return respond_error(err, req.request_id)
	}
	return respond_success("{}", req.request_id, auth_ctx_server_time(req))
}
