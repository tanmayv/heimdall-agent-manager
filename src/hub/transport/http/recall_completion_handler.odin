package http

import "core:encoding/json"
import "core:strconv"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import content "odin_test:hub/service/content"

recall_completion_handler :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Content_Handlers)(ctx)
	auth, ok, auth_resp := require_auth_or_bridge_token(h.auth, req)
	if !ok do return auth_resp
	if !content.recall_completion_bridge_auth(auth) do return respond_error(domain.domain_error(.Forbidden, "bridge authentication is required"), req.request_id)
	if req.method == "GET" {
		response: Response
		if id_raw := query_value(req.query,"completion_id"); id_raw!="" {
			id, id_ok := strconv.parse_i64(id_raw,10)
			revision, rev_ok := strconv.parse_i64(query_value(req.query,"memory_revision"),10)
			after := query_value(req.query,"after_memory_id")
			if !id_ok || id<=0 || !rev_ok || revision<0 || (after!="" && !contracts.memory_usage_id_valid(after)) {
				return respond_error(domain.domain_error(.Validation_Failed,"invalid memory candidate cursor"),req.request_id)
			}
			page, err := content.recall_completion_memory_page(h.content,auth,id,revision,after)
			if err.code != .None do return respond_error(err,req.request_id)
			response = respond_success_typed(page,req.request_id,auth_ctx_server_time(req))
		} else {
			after: i64
			if raw := query_value(req.query,"after_completion_id"); raw!="" {
				value, valid := strconv.parse_i64(raw,10)
				if !valid || value<0 do return respond_error(domain.domain_error(.Validation_Failed,"invalid completion cursor"),req.request_id)
				after = value
			}
			rows, err := content.recall_completion_pending(h.content,auth,after)
			if err.code != .None do return respond_error(err,req.request_id)
			response = respond_success_typed(struct{completions: []contracts.Recall_Completion_Source}{rows},req.request_id,auth_ctx_server_time(req))
		}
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
