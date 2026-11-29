package http

import "core:encoding/json"
import "core:strings"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import card "odin_test:hub/service/card"

attention_assign_handler :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Card_Handlers)(ctx)
	auth, ok, resp := require_auth_any(h.auth, req)
	if !ok do return resp
	if !contracts.is_user_auth(auth) do return respond_error(domain.domain_error(.Forbidden, "only the user may assign an attention card"), req.request_id)
	input: contracts.Attention_Assign_Input
	if !attention_assign_body(req.body, &input) do return respond_error(domain.domain_error(.Validation_Failed, "invalid assignment request"), req.request_id)
	result, e := card.assign_attention_card(h.cards, auth, attention_assignment_path_card(req.path), input)
	if e.code != .None do return respond_error(e, req.request_id)
	return attention_assignment_response(h, req, result)
}

attention_take_back_handler :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Card_Handlers)(ctx)
	auth, ok, resp := require_auth_any(h.auth, req)
	if !ok do return resp
	if !contracts.is_user_auth(auth) do return respond_error(domain.domain_error(.Forbidden, "only the user may take back an attention card"), req.request_id)
	input: contracts.Attention_Take_Back_Input
	if !attention_take_back_body(req.body, &input) do return respond_error(domain.domain_error(.Validation_Failed, "invalid Take back request"), req.request_id)
	result, e := card.take_back_attention_card(h.cards, auth, attention_assignment_path_card(req.path), input)
	if e.code != .None do return respond_error(e, req.request_id)
	return attention_assignment_response(h, req, result)
}

attention_assignment_path_card :: proc(path: string) -> domain.Card_ID {
	id := path_part(path, 4)
	// Stored card IDs are URL-safe. Live blocker IDs contain one colon.
	if strings.has_prefix(id, "blk%3A") || strings.has_prefix(id, "blk%3a") {
		id = strings.concatenate({"blk:", id[6:]}, context.temp_allocator)
	}
	return domain.Card_ID(id)
}

@(private = "file")
attention_assignment_object :: proc(raw: string) -> (json.Object, bool) {
	if len(raw) > 8192 || strings.contains(raw, "\x00") do return nil, false
	p := json.make_parser(raw, .JSON, true, context.temp_allocator)
	v, e := json.parse_value(&p)
	if e != nil || p.curr_token.kind != .EOF do return nil, false
	obj, ok := v.(json.Object)
	return obj, ok
}

attention_assign_body :: proc(raw: string, out: ^contracts.Attention_Assign_Input) -> bool {
	obj, ok := attention_assignment_object(raw)
	if !ok do return false
	for key, value in obj {
		if key == "new_instance" {
			instance, object := value.(json.Object)
			if !object do return false
			out.new_instance = new(contracts.Attention_New_Instance, context.temp_allocator)
			for field, param in instance {
				text, str := param.(json.String)
				if !str do return false
				switch field {
				case "bridge_id": out.new_instance.bridge_id = string(text)
				case "provider": out.new_instance.provider = string(text)
				case "model": out.new_instance.model = string(text)
				case "provider_profile": out.new_instance.provider_profile = string(text)
				case: return false
				}
			}
			continue
		}
		text, str := value.(json.String)
		if !str do return false
		switch key {
		case "request_id": out.request_id = string(text)
		case "agent_id": out.agent_id = string(text)
		case "chain_id": out.chain_id = string(text)
		case: return false
		}
	}
	return out.request_id != "" && out.agent_id != ""
}

attention_take_back_body :: proc(raw: string, out: ^contracts.Attention_Take_Back_Input) -> bool {
	obj, ok := attention_assignment_object(raw)
	if !ok || len(obj) != 1 do return false
	id, present := obj["request_id"].(json.String)
	if !present || id == "" do return false
	out.request_id = string(id)
	return true
}

@(private = "file")
attention_assignment_response :: proc(h: ^Card_Handlers, req: Request, row: domain.Attention_Assignment) -> Response {
	body, e := json.marshal(card.attention_assignment_view(h.cards, row), allocator=context.temp_allocator)
	if e != nil do return respond_error(domain.domain_error(.Internal_Error, "could not encode assignment"), req.request_id)
	return respond_success(string(body), req.request_id, auth_ctx_server_time(req))
}
