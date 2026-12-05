package http

import "core:encoding/json"
import "core:strconv"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import content "odin_test:hub/service/content"
import card "odin_test:hub/service/card"

// Separate from the user and instance routes. Even a Bridge token may only
// append/create, publish sealed diagnostics, or queue a user-reviewed change.
topic_automation_handler :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Agent_Action_Handlers)(ctx)
	auth, ok, resp := require_auth_or_bridge_token(h.auth, req)
	if !ok do return resp
	if !content.recall_completion_bridge_auth(auth) {
		return respond_error(domain.domain_error(.Forbidden, "bridge authentication is required"), req.request_id)
	}
	project, resolve_err := content.topic_automation_project(h.content, auth)
	if resolve_err.code != .None do return respond_error(resolve_err, req.request_id)
	if req.method == "GET" {
		if query_value(req.query,"chat_sources") == "true" {
			stamp, id := query_value(req.query,"before_at"), query_value(req.query,"before_id")
			if len(stamp) > 64 || len(id) > 128 || (stamp == "") != (id == "") {
				return respond_error(domain.domain_error(.Validation_Failed, "invalid chat source cursor"), req.request_id)
			}
			page, err := content.topic_automation_chat(h.content,auth,project,stamp,id)
			if err.code != .None do return respond_error(err,req.request_id)
			return respond_success_typed(page,req.request_id,auth_ctx_server_time(req))
		}
		if cursor := query_value(req.query,"after_digest"); cursor != "" {
			after, valid := strconv.parse_i64(cursor,10)
			if !valid || after < 0 do return respond_error(domain.domain_error(.Validation_Failed, "invalid digest cursor"), req.request_id)
			digests, err := content.topic_automation_digests(h.content, auth, project, after)
			if err.code != .None do return respond_error(err, req.request_id)
			return respond_success_typed(digests, req.request_id, auth_ctx_server_time(req))
		}
		if query_value(req.query,"seed_memories") == "true" {
			after := query_value(req.query,"after_memory")
			if after != "" && !contracts.memory_usage_id_valid(after) {
				return respond_error(domain.domain_error(.Validation_Failed,"invalid memory seed cursor"),req.request_id)
			}
			seeds, err := content.topic_automation_memories(h.content, auth, project,after)
			if err.code != .None do return respond_error(err, req.request_id)
			return respond_success_typed(seeds, req.request_id, auth_ctx_server_time(req))
		}
		if id := query_value(req.query, "topic_id"); id != "" {
			row, err := content.topic_automation_find(h.content, auth, project, id)
			if err.code != .None do return respond_error(err, req.request_id)
			return respond_success_typed(row, req.request_id, auth_ctx_server_time(req))
		}
		after := query_value(req.query, "after_id")
		if after != "" && !contracts.topic_id_valid(after) {
			return respond_error(domain.domain_error(.Validation_Failed, "invalid topic cursor"), req.request_id)
		}
		page, err := content.topic_automation_list(h.content, auth, project, after)
		if err.code != .None do return respond_error(err, req.request_id)
		return respond_success_typed(page, req.request_id, auth_ctx_server_time(req))
	}
	input: contracts.Topic_Automation_Request
	if len(req.body) > contracts.TOPIC_CONTENT_LIMIT + contracts.TOPIC_SECTION_LIMIT + 2*contracts.TOPIC_HEADER_LIMIT ||
	   json.unmarshal_string(req.body, &input, allocator=context.temp_allocator) != nil ||
	   input.project_id != project {
		return respond_error(domain.domain_error(.Validation_Failed, "invalid scoped sealed enrichment request"), req.request_id)
	}
	w := input.write
	if w.action != "create" {
		row, lookup := content.topic_automation_find(h.content, auth, project, w.topic_id)
		if lookup.code != .None do return respond_error(lookup, req.request_id)
		if w.action == "health" {
			if w.header != "" || len(w.sections) != 0 || w.freshness != "" || w.sealed_key != "" || w.key_tag != "" ||
			   w.project_id != "" || w.template_id != "" || len(w.topic_ids) != 0 || w.sealed_reason != "" ||
			   input.review_text != "" || input.proposal_tag != "" {
				return respond_error(domain.domain_error(.Validation_Failed, "invalid sealed knowledge topic status"), req.request_id)
			}
			err := content.topic_automation_health(h.content, auth, row, w.expected_revision, input.sealed_health)
			if err.code != .None do return respond_error(err, req.request_id)
			return respond_success_typed(contracts.Topic_Write_Result{topic_id=row.topic_id,revision=row.revision}, req.request_id, auth_ctx_server_time(req))
		}
	}
	if input.sealed_health != "" || (w.action != "replace" && (input.proposal_tag != "" || input.review_text != "")) {
		return respond_error(domain.domain_error(.Validation_Failed, "invalid sealed enrichment fields"), req.request_id)
	}
	result: contracts.Topic_Write_Result
	err: domain.Domain_Error
	switch w.action {
	case "create":
		if (w.project_id != "" && w.project_id != project) || w.template_id != "" {
			return respond_error(domain.domain_error(.Forbidden, "topic outside enrichment scope"), req.request_id)
		}
		result, err = content.create_topic(h.content, auth, w)
	case "append":
		result, err = content.topic_apply(h.content, auth, w)
	case "replace":
		result, err = card.propose_topic_change(h.cards, auth, w, input.review_text, input.proposal_tag)
	case:
		return respond_error(domain.domain_error(.Validation_Failed, "unsupported knowledge enrichment write"), req.request_id)
	}
	if err.code != .None do return respond_error(err, req.request_id)
	return respond_success_typed(result, req.request_id, auth_ctx_server_time(req))
}
