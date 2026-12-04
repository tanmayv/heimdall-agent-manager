package http

import "core:encoding/json"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import content "odin_test:hub/service/content"
import card "odin_test:hub/service/card"
import mcp "odin_test:hub/service/mcp"
import taskseal "odin_test:lib/taskseal"
import vault "odin_test:lib/vault"

mcp_topic_tool :: proc(name: string) -> bool {
	switch name {
	case "topics.list", "topics.get", "topics.create", "topics.append", "topics.edit", "topics.pin": return true
	}
	return false
}

mcp_topic_json :: proc(id: json.Value, value: $T, err: domain.Domain_Error) -> Response {
	#partial switch err.code {
	case .None:
	case .Not_Found: return mcp_tool_result(id, "not_found: knowledge topic or scope was not found", true)
	case .Conflict: return mcp_tool_result(id, "revision_conflict: reload the topic or namespace", true)
	case .Forbidden: return mcp_tool_result(id, "forbidden", true)
	case .Validation_Failed: return mcp_tool_result(id, err.message, true)
	case: return mcp_tool_result(id, "request_failed", true)
	}
	raw, enc_err := json.marshal(value, allocator=context.temp_allocator)
	if enc_err!=nil do return mcp_tool_result(id,"request_failed",true)
	return mcp_tool_result(id,string(raw),false)
}

mcp_topic_arguments :: proc(tool: string, value: json.Value) -> (mcp.Control_Arguments, bool) {
	obj, ok := mcp_arguments_object(value)
	if !ok do return mcp_not_object()
	allowed, required: []string
	switch tool {
	case "topics.list": allowed = {"project_id", "after_id"}
	case "topics.get":
		allowed = {"topic_id"}
		required = allowed
	case "topics.create":
		allowed = {"project_id", "template_id", "key_tag", "sealed_key", "header", "sections"}
		required = {"key_tag", "sealed_key", "header"}
	case "topics.append":
		allowed = {"topic_id", "expected_revision", "sections", "freshness"}
		required = allowed
	case "topics.edit":
		allowed = {"topic_id", "expected_revision", "header", "sections", "review_text"}
		required = {"topic_id", "expected_revision", "header", "review_text"}
	case "topics.pin":
		allowed = {"topic_id", "expected_revision", "header", "review_text"}
		required = allowed
	}
	for field in required {
		if field not_in obj do return mcp_need_field(obj,field)
	}
	args: mcp.Control_Arguments
	for field, v in obj {
		found := false
		for k in allowed do if field == k do found = true
		if !found do return mcp_extra_field(field)
		switch field {
		case "expected_revision":
			n, typed := v.(json.Integer)
			if !typed || n <= 0 || n > 9007199254740991 do return mcp_bad_field(field)
			args.topic.write.expected_revision = i64(n)
		case "sections":
			rows, typed := v.(json.Array)
			if !typed || len(rows) > contracts.TOPIC_SECTIONS_LIMIT || (tool == "topics.append" && len(rows) == 0) do return mcp_bad_field(field)
			sections := make([]string, len(rows), context.temp_allocator)
			for row,i in rows {
				text, typed := row.(json.String)
				if !typed do return mcp_bad_field(field)
				sections[i] = string(text)
			}
			if content.topic_validate_sections(sections).code != .None do return mcp_bad_field(field)
			args.topic.write.sections = sections
			args.topic.write.action = "replace"
		case:
			str, typed := v.(json.String)
			if !typed do return mcp_bad_field(field)
			s := string(str)
			switch field {
			case "topic_id", "after_id":
				if !contracts.topic_id_valid(s) do return mcp_bad_field(field)
				if field == "after_id" { args.cursor = s } else { args.topic.write.topic_id = s }
			case "project_id", "template_id":
				if len(s)>100 || (s!="" && !vault.valid_id_value(s)) do return mcp_bad_field(field)
				if field == "project_id" { args.topic.write.project_id = s } else { args.topic.write.template_id = s }
			case "key_tag":
				if !contracts.topic_key_tag_valid(s) do return mcp_bad_field(field)
				args.topic.write.key_tag = s
			case "sealed_key", "freshness":
				if len(s)>1024 || !taskseal.is_sealed(s) do return mcp_bad_field(field)
				if field == "sealed_key" { args.topic.write.sealed_key = s } else { args.topic.write.freshness = s }
			case "header":
				if len(s)>contracts.TOPIC_HEADER_LIMIT || !taskseal.is_sealed(s) do return mcp_bad_field(field)
				args.topic.write.header = s
			case "review_text":
				if len(s)>contracts.TOPIC_SECTION_LIMIT || !taskseal.is_sealed(s) do return mcp_bad_field(field)
				args.topic.review_text = s
			}
		}
	}
	return args, true
}

mcp_topic_call :: proc(h: ^MCP_Control_Handlers, id: json.Value, raw: string, view: mcp.Access_View, tool: string, args: mcp.Control_Arguments, handle: mcp.Request_Handle) -> Response {
	fresh, valid := mcp.access_view(h.delegation.service, h.delegation.grant_directory, raw)
	if !valid || !mcp.access_same(view, fresh) do return mcp_unauthorized(h)
	if mcp.request_cancelled(&h.requests,handle) do return mcp_tool_result(id,"cancelled",true)
	principal := mcp.delegated_auth(view.owner, view.grant)
	w := args.topic.write
	if tool == "topics.list" {
		page, err := content.list_topics(h.control.content, principal, w.project_id, args.cursor)
		return mcp_topic_json(id, page, err)
	}
	if tool == "topics.get" {
		row, err := content.get_topic(h.control.content, principal, w.topic_id)
		return mcp_topic_json(id,row,err)
	}

	// Ciphertext is already sealed on the calling device. Do not call the
	// hosted/relay transform: the Hub must not receive topic plaintext.
	result: contracts.Topic_Write_Result
	err: domain.Domain_Error
	switch tool {
	case "topics.create":
		w.action = "create"
		result, err = content.create_topic(h.control.content,principal,w)
	case "topics.append":
		w.action = "append"
		result, err = content.topic_apply(h.control.content,principal,w)
	case "topics.edit", "topics.pin":
		if h.topic_cards==nil do return mcp_tool_result(id,"request_failed",true)
		w.action = ("replace" if w.action == "replace" else "metadata") if tool == "topics.edit" else "pin"
		result, err = card.propose_topic_change(h.topic_cards,principal,w,args.topic.review_text)
	}
	return mcp_topic_json(id,result,err)
}
