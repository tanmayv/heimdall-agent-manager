package http

import "core:encoding/json"
import "core:strconv"
import "core:strings"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import content "odin_test:hub/service/content"
import budget "odin_test:lib/budget"

recall_completion_handler :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Content_Handlers)(ctx)
	auth, ok, auth_resp := require_auth_or_bridge_token(h.auth, req)
	if !ok do return auth_resp
	if !content.recall_completion_bridge_auth(auth) do return respond_error(domain.domain_error(.Forbidden, "bridge authentication is required"), req.request_id)
	if req.method == "GET" {
		response: Response
		if query_value(req.query,"completion_id") != "" {
			// Bridges older than the removal of memory proposals fetch memory
			// candidates before writing a digest. Answer with an empty page so
			// they still write it; no memory text leaves the Hub on this path.
			response = respond_success(`{"memories":[],"next_after":""}`,req.request_id,auth_ctx_server_time(req))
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

// GET /api/v1/bridge/knowledge-checks?after=<queue_seq>: completed chains
// whose knowledge check is unchecked, with the task ids changed since the last
// recorded check. Ids only; the Bridge ranks them against its sealed index.
knowledge_check_pending_handler :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Content_Handlers)(ctx)
	auth, ok, auth_resp := require_auth_or_bridge_token(h.auth, req)
	if !ok do return auth_resp
	after: i64
	if raw := query_value(req.query, "after"); raw != "" {
		value, valid := strconv.parse_i64(raw, 10)
		if !valid || value < 0 do return respond_error(domain.domain_error(.Validation_Failed, "invalid knowledge check cursor"), req.request_id)
		after = value
	}
	rows, err := content.knowledge_check_pending(h.content, auth, after)
	if err.code != .None do return respond_error(err, req.request_id)
	response := respond_success_typed(struct{checks: []contracts.Knowledge_Check_Source}{rows}, req.request_id, auth_ctx_server_time(req))
	headers := make([]contracts.HTTP_Header, len(response.headers) + 1, context.temp_allocator)
	copy(headers, response.headers)
	headers[len(headers)-1] = {"Cache-Control", "no-store"}
	response.headers = headers
	return response
}

// POST /api/v1/bridge/events: a batch of registered Bridge events, answered per
// item. Each item is its own transaction (REQ-TOPQ-4).
bridge_events_handler :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Content_Handlers)(ctx)
	auth, ok, auth_resp := require_auth_or_bridge_token(h.auth, req)
	if !ok do return auth_resp
	if !content.recall_completion_bridge_auth(auth) do return respond_error(domain.domain_error(.Forbidden, "bridge authentication is required"), req.request_id)
	input: contracts.Bridge_Events_Input
	if len(req.body) > contracts.Bridge_Event_Max_Body || json.unmarshal_string(req.body, &input, allocator = context.temp_allocator) != nil {
		return respond_error(domain.domain_error(.Validation_Failed, "invalid bridge events payload"), req.request_id)
	}
	if len(input.events) == 0 || len(input.events) > contracts.Bridge_Event_Batch_Max {
		return respond_error(domain.domain_error(.Validation_Failed, "send 1 to 32 bridge events"), req.request_id)
	}
	catalog := budget_scope_catalog()
	results := make([]contracts.Bridge_Event_Result, len(input.events), context.temp_allocator)
	for event, i in input.events {
		rate_ok := true
		if catalog != nil do rate_ok = budget.take(catalog.bridge_events, budget.owner(strings.concatenate({"bridge:", auth.bridge_id}, context.temp_allocator))).ok
		results[i] = content.bridge_event_ingest(h.content, auth, event, rate_ok)
		results[i].index = i
	}
	return respond_success_typed(struct{results: []contracts.Bridge_Event_Result}{results}, req.request_id, auth_ctx_server_time(req))
}
