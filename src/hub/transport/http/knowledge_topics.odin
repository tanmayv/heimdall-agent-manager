package http

import "core:encoding/json"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import content "odin_test:hub/service/content"
import card "odin_test:hub/service/card"

knowledge_topics_read_handler :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Agent_Action_Handlers)(ctx)
	auth, ok, resp := require_auth_any(h.auth, req)
	if !ok do return resp
	include := query_value(req.query, "include_archived")
	if include != "" && include != "true" && include != "false" {
		return respond_error(domain.domain_error(.Validation_Failed, "invalid include_archived flag"), req.request_id)
	}
	if id := query_value(req.query, "topic_id"); id != "" {
		row, err := content.get_topic(h.content, auth, id, include == "true")
		if err.code != .None do return respond_error(err, req.request_id)
		return respond_success_typed(row, req.request_id, auth_ctx_server_time(req))
	}
	after := query_value(req.query, "after_id")
	if after != "" && !contracts.topic_id_valid(after) {
		return respond_error(domain.domain_error(.Validation_Failed, "invalid topic cursor"), req.request_id)
	}
	page, err := content.list_topics(h.content, auth, query_value(req.query, "project_id"), after, include == "true")
	if err.code != .None do return respond_error(err, req.request_id)
	return respond_success_typed(page, req.request_id, auth_ctx_server_time(req))
}

knowledge_topics_write_handler :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Agent_Action_Handlers)(ctx)
	auth, ok, resp := require_auth_any(h.auth, req)
	if !ok do return resp
	w: contracts.Topic_Wire_Write
	if len(req.body) > contracts.TOPIC_CONTENT_LIMIT + contracts.TOPIC_SECTION_LIMIT + 2*contracts.TOPIC_HEADER_LIMIT ||
	   json.unmarshal_string(req.body, &w, allocator=context.temp_allocator) != nil {
		return respond_error(domain.domain_error(.Validation_Failed, "invalid sealed knowledge topic request"), req.request_id)
	}
	result: contracts.Topic_Write_Result
	err: domain.Domain_Error
	switch w.write.action {
	case "create":
		result, err = content.create_topic(h.content, auth, w.write)
	case "append":
		result, err = content.topic_apply(h.content, auth, w.write)
	case "archive", "unarchive":
		if w.review_text != "" {
			err = domain.domain_error(.Validation_Failed, "set sealed_reason for a topic archive request")
		} else if auth.kind == .Instance_Token {
			result, err = card.propose_topic_change(h.cards, auth, w.write, "")
		} else {
			result, err = content.topic_archive(h.content, auth, w.write)
		}
	case "replace", "metadata", "pin":
		if auth.kind == .Instance_Token {
			result, err = card.propose_topic_change(h.cards, auth, w.write, w.review_text)
		} else {
			result, err = content.topic_apply(h.content, auth, w.write)
		}
	case:
		err = domain.domain_error(.Validation_Failed, "unknown knowledge topic action")
	}
	if err.code != .None do return respond_error(err, req.request_id)
	return respond_success_typed(result, req.request_id, auth_ctx_server_time(req))
}

knowledge_topics_batch_handler :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Agent_Action_Handlers)(ctx)
	auth, ok, resp := require_auth_any(h.auth, req)
	if !ok do return resp
	if auth.kind != .Instance_Token && !card.topic_card_owner_auth(auth) {
		return respond_error(domain.domain_error(.Forbidden, "knowledge topic batches require an owner session or agent instance"), req.request_id)
	}
	batch: contracts.Topic_Batch_Write
	root, valid := contracts.topic_batch_parse_document(req.body)
	if _, object := root.(json.Object); !valid || !object || json.unmarshal_string(req.body, &batch, allocator=context.temp_allocator) != nil {
		return respond_error(domain.domain_error(.Validation_Failed, "invalid sealed knowledge topic batch"), req.request_id)
	}
	result: contracts.Topic_Batch_Result
	err: domain.Domain_Error
	if auth.kind == .Instance_Token {
		result, err = card.propose_topic_batch(h.cards, auth, batch)
	} else {
		result, err = content.topic_batch_apply(h.content, auth, batch)
	}
	if err.code != .None do return respond_error(err, req.request_id)
	return respond_success_typed(result, req.request_id, auth_ctx_server_time(req))
}
