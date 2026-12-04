package http

import "core:encoding/json"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import content "odin_test:hub/service/content"

recall_completion_handler :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Content_Handlers)(ctx)
	auth, ok, auth_resp := require_auth_or_bridge_token(h.auth, req)
	if !ok do return auth_resp
	if !content.recall_completion_bridge_auth(auth) do return respond_error(domain.domain_error(.Forbidden, "bridge authentication is required"), req.request_id)
	if req.method == "GET" {
		rows, err := content.recall_completion_pending(h.content, auth)
		if err.code != .None do return respond_error(err, req.request_id)
		response := respond_success_typed(struct{completions: []contracts.Recall_Completion_Source}{rows}, req.request_id, auth_ctx_server_time(req))
		headers := make([]contracts.HTTP_Header, len(response.headers) + 1, context.temp_allocator)
		copy(headers, response.headers)
		headers[len(headers)-1] = {"Cache-Control","no-store"}
		response.headers = headers
		return response
	}
	input: contracts.Recall_Completion_Write
	if len(req.body) > 60000 || json.unmarshal_string(req.body, &input, allocator=context.temp_allocator) != nil {
		return respond_error(domain.domain_error(.Validation_Failed, "invalid completion payload"), req.request_id)
	}
	if err := content.recall_completion_save(h.content, auth, input); err.code != .None do return respond_error(err, req.request_id)
	return respond_success(`{"stored":true}`, req.request_id, auth_ctx_server_time(req))
}
