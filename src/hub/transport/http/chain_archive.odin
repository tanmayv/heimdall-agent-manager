package http

import "core:encoding/json"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import content "odin_test:hub/service/content"
import taskchain "odin_test:hub/service/taskchain"

chain_archive_readiness_handler :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Taskchain_Handlers)(ctx)
	auth, ok, refusal := require_auth_any(h.auth, req)
	if !ok do return refusal
	if chain_id := query_value(req.query, "chain_id"); chain_id != "" {
		view, err := taskchain.chain_archive_check(h.taskchains, auth, chain_id)
		if err.code != .None do return respond_error(err,req.request_id)
		return respond_success_typed(view,req.request_id,auth_ctx_server_time(req))
	}
	page, err := taskchain.chain_archive_report(h.taskchains,auth,query_value(req.query,"after"))
	if err.code != .None do return respond_error(err,req.request_id)
	return respond_success_typed(page,req.request_id,auth_ctx_server_time(req))
}

recall_completion_index_receipt_handler :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Taskchain_Handlers)(ctx)
	auth, ok, refusal := require_auth_or_bridge_token(h.auth, req)
	if !ok do return refusal
	if !content.recall_completion_bridge_auth(auth) do return respond_error(domain.domain_error(.Forbidden,"bridge authentication is required"),req.request_id)
	input: contracts.Recall_Completion_Index_Receipt
	if len(req.body) > 12000 || json.unmarshal_string(req.body,&input,allocator=context.temp_allocator) != nil ||
	   len(input.completion_ids) == 0 || len(input.completion_ids) > contracts.Recall_Completion_Index_Batch {
		return respond_error(domain.domain_error(.Validation_Failed,"invalid completion index receipt"),req.request_id)
	}
	for id in input.completion_ids {
		if id <= 0 do return respond_error(domain.domain_error(.Validation_Failed,"invalid completion index receipt"),req.request_id)
	}
	repo := h.taskchains.repo
	if repo == nil || repo.recall_completion_index_receipt == nil do return respond_error(domain.domain_error(.Internal_Error,"archive repository is not configured"),req.request_id)
	if err := repo.recall_completion_index_receipt(repo.ctx,domain.User_ID(auth.user_id),input.completion_ids); err.code != .None do return respond_error(err,req.request_id)
	return respond_success(`{"stored":true}`,req.request_id,auth_ctx_server_time(req))
}
