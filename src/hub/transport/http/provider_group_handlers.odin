package http

import "core:encoding/json"
import "core:strconv"
import "core:strings"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import auth_service "odin_test:hub/service/auth"
import provider_service "odin_test:hub/service/provider"
import providergroup "odin_test:hub/service/providergroup"

// Provider Groups over HTTP (REQ-PG-1..4, REQ-DET-5):
//   GET    /api/v1/provider-groups                         list the caller's groups
//   POST   /api/v1/provider-groups                         create
//   GET    /api/v1/provider-groups/{id}                    read
//   PUT    /api/v1/provider-groups/{id}                    replace (expected_revision)
//   DELETE /api/v1/provider-groups/{id}[?expected_revision=n]
//   POST   /api/v1/provider-groups/{id}/resolve-preview?bridge_id=...
//   POST   /api/v1/provider-groups/cooldowns/clear         manual retry
// Every route is owner-scoped: another owner's group is Not_Found. Users and
// bridge-relayed instance tokens (ham-ctl, MCP) are accepted, like Fleet.
Provider_Group_Handlers :: struct {
	auth:   ^auth_service.Auth_Service,
	groups: ^providergroup.Service,
}

// The create/update body. entries without a "position" take their array index.
Provider_Group_Body :: struct {
	name:              string,
	description:       string,
	strategy:          string,
	entries:           []contracts.Provider_Group_Entry,
	expected_revision: i64,
}

Provider_Group_Selected_Wire :: struct {
	position:            int    `json:"position"`,
	provider:            string `json:"provider"`,
	provider_profile:    string `json:"provider_profile"`,
	model:               string `json:"model"`,
	entry_model:         string `json:"entry_model"`,
	transport:           string `json:"transport"`,
	transport_source:    string `json:"transport_source"`,
	acp_fallback:        bool   `json:"acp_fallback"`,
	acp_fallback_reason: string `json:"acp_fallback_reason,omitempty"`,
}

Provider_Group_Skip_Wire :: struct {
	position: int    `json:"position"`,
	reason:   string `json:"reason"`,
	cause:    string `json:"cause"`,
}

Provider_Group_Preview_Wire :: struct {
	provider_group_id: string                        `json:"provider_group_id"`,
	bridge_id:         string                        `json:"bridge_id"`,
	strategy:          string                        `json:"strategy"`,
	selected:          Provider_Group_Selected_Wire  `json:"selected"`,
	skipped:           []Provider_Group_Skip_Wire    `json:"skipped"`,
}

PROVIDER_GROUP_TRANSPORT_SOURCE_NAMES := [provider_service.Runtime_Transport_Source]string {
	.Catalog_Default   = "catalog_default",
	.Profile_Setting   = "profile_setting",
	.Entry_Transport   = "entry_transport",
	.Instance_Override = "instance_override",
}

// provider_group_summary is the API shape of a stored group (strings borrowed).
provider_group_summary :: proc(g: domain.Provider_Group) -> contracts.Provider_Group_Summary {
	entries := g.entries
	if entries == nil do entries = []contracts.Provider_Group_Entry{}
	return contracts.Provider_Group_Summary {
		provider_group_id = g.provider_group_id, name = g.name, description = g.description,
		strategy = contracts.provider_group_strategy_name(g.strategy), revision = g.revision,
		entries = entries, created_at = g.created_at, updated_at = g.updated_at,
	}
}

// provider_group_body_parse reads a create (update=false) or update body. It
// refuses unknown fields, a non-array entries, and an unknown strategy name;
// value validation (name, entries, catalog) is the service's.
provider_group_body_parse :: proc(body: string, update: bool) -> (providergroup.Group_Input, i64, domain.Domain_Error) {
	invalid :: proc(message: string) -> domain.Domain_Error {return domain.domain_error(.Validation_Failed, message)}
	value, parse_err := json.parse_string(body, .JSON, parse_integers = true, allocator = context.temp_allocator)
	object, is_object := value.(json.Object)
	if parse_err != nil || !is_object do return {}, 0, invalid("request must be a JSON object")
	for key in object {
		switch key {
		case "name", "description", "strategy", "entries":
		case "expected_revision":
			if !update do return {}, 0, invalid("expected_revision is only valid on update")
		case:
			return {}, 0, invalid(strings.concatenate({"unknown provider group field: ", key}, context.temp_allocator))
		}
	}
	entries_value, has_entries := object["entries"]
	entries_array, is_array := entries_value.(json.Array)
	if !has_entries || !is_array do return {}, 0, invalid("entries must be an array")
	for v in entries_array {
		entry, entry_object := v.(json.Object)
		if !entry_object do return {}, 0, invalid("each entry must be an object")
		for key, field in entry {
			switch key {
			case "position":
				if _, integer := field.(json.Integer); !integer do return {}, 0, invalid("entry position must be an integer")
			case "provider", "provider_profile", "model", "transport":
				if _, text := field.(json.String); !text do return {}, 0, invalid(strings.concatenate({"entry ", key, " must be a string"}, context.temp_allocator))
			case:
				return {}, 0, invalid(strings.concatenate({"unknown provider group entry field: ", key}, context.temp_allocator))
			}
		}
	}
	parsed: Provider_Group_Body
	if json.unmarshal_string(body, &parsed, .JSON, context.temp_allocator) != nil do return {}, 0, invalid("invalid provider group request")
	for v, i in entries_array {
		if _, has_position := v.(json.Object)["position"]; !has_position do parsed.entries[i].position = i
	}
	input := providergroup.Group_Input{name = parsed.name, description = parsed.description, entries = parsed.entries}
	if parsed.strategy != "" {
		strategy, known := contracts.provider_group_strategy_parse(strings.trim_space(parsed.strategy))
		if !known do return {}, 0, providergroup.invalid_strategy_error()
		input.strategy = strategy
	}
	if update {
		revision, integer := object["expected_revision"].(json.Integer)
		if !integer || revision < 1 do return {}, 0, invalid("expected_revision is required")
		return input, i64(revision), {}
	}
	return input, 0, {}
}

provider_group_ready :: proc(h: ^Provider_Group_Handlers, req: Request) -> (contracts.Auth_Context, bool, Response) {
	auth, ok, resp := require_auth_any(h.auth, req)
	if !ok do return {}, false, resp
	if h.groups == nil do return {}, false, respond_error(providergroup.unavailable_error(), req.request_id)
	return auth, true, {}
}

// GET/POST /api/v1/provider-groups
provider_groups_collection_handler :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Provider_Group_Handlers)(ctx)
	auth, ok, resp := provider_group_ready(h, req)
	if !ok do return resp
	switch req.method {
	case "GET":
		groups, err := providergroup.list(h.groups, auth.user_id)
		if err.code != .None do return respond_error(err, req.request_id)
		defer domain.provider_groups_destroy(groups)
		out := make([]contracts.Provider_Group_Summary, len(groups), context.temp_allocator)
		for g, i in groups do out[i] = provider_group_summary(g)
		return respond_success_typed(struct {
			provider_groups: []contracts.Provider_Group_Summary `json:"provider_groups"`,
		}{out}, req.request_id, auth_ctx_server_time(req))
	case "POST":
		input, _, perr := provider_group_body_parse(req.body, false)
		if perr.code != .None do return respond_error(perr, req.request_id)
		group, err := providergroup.create(h.groups, auth.user_id, input)
		if err.code != .None do return respond_error(err, req.request_id)
		defer domain.provider_group_destroy(group)
		return respond_success_typed(provider_group_summary(group), req.request_id, auth_ctx_server_time(req), 201)
	}
	return respond_error(domain.domain_error(.Validation_Failed, "unsupported provider group method"), req.request_id)
}

// GET/PUT/DELETE /api/v1/provider-groups/{id}
provider_group_item_handler :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Provider_Group_Handlers)(ctx)
	auth, ok, resp := provider_group_ready(h, req)
	if !ok do return resp
	id := path_part(req.path, 4)
	group: domain.Provider_Group
	err: domain.Domain_Error
	switch req.method {
	case "GET":
		group, err = providergroup.get(h.groups, auth.user_id, id)
	case "PUT":
		input, revision, perr := provider_group_body_parse(req.body, true)
		if perr.code != .None do return respond_error(perr, req.request_id)
		group, err = providergroup.update(h.groups, auth.user_id, id, revision, input)
	case "DELETE":
		revision: i64 = 0
		if raw := query_value(req.query, "expected_revision"); raw != "" {
			parsed, valid := strconv.parse_i64(raw)
			if !valid || parsed < 1 do return respond_error(domain.domain_error(.Validation_Failed, "expected_revision must be a positive integer"), req.request_id)
			revision = parsed
		}
		if derr := providergroup.delete_group(h.groups, auth.user_id, id, revision); derr.code != .None do return respond_error(derr, req.request_id)
		return respond_success_typed(struct {
			provider_group_id: string `json:"provider_group_id"`,
			deleted:           bool   `json:"deleted"`,
		}{id, true}, req.request_id, auth_ctx_server_time(req))
	case:
		return respond_error(domain.domain_error(.Validation_Failed, "unsupported provider group method"), req.request_id)
	}
	if err.code != .None do return respond_error(err, req.request_id)
	defer domain.provider_group_destroy(group)
	return respond_success_typed(provider_group_summary(group), req.request_id, auth_ctx_server_time(req))
}

// provider_group_request_field reads a field from the query, else the JSON body.
@(private = "file")
provider_group_request_field :: proc(req: Request, key: string) -> string {
	if v := query_value(req.query, key); v != "" do return strings.trim_space(v)
	if strings.trim_space(req.body) == "" do return ""
	return strings.trim_space(json_string(req.body, key, context.temp_allocator))
}

// POST /api/v1/provider-groups/{id}/resolve-preview?bridge_id=...[&agent_id=][&strategy=]
// Runs the launch selection (strategy, cooldowns, ACP readiness, PTY fallback)
// for one bridge without launching or recording usage. With no valid entry it
// answers the launch's own Provider_Unavailable (cause
// provider_group_no_valid_entry, details.skipped).
provider_group_preview_handler :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Provider_Group_Handlers)(ctx)
	auth, ok, resp := provider_group_ready(h, req)
	if !ok do return resp
	id := path_part(req.path, 4)
	bridge_id := provider_group_request_field(req, "bridge_id")
	if bridge_id == "" do return respond_error(domain.domain_error(.Validation_Failed, "bridge_id is required"), req.request_id)
	ref := contracts.Provider_Group_Ref{provider_group_id = id}
	if strategy_name := provider_group_request_field(req, "strategy"); strategy_name != "" {
		strategy, known := contracts.provider_group_strategy_parse(strategy_name)
		if !known do return respond_error(providergroup.invalid_strategy_error(), req.request_id)
		ref.strategy = strategy
	}
	// Named groups only: an inline choice has nothing to preview here.
	group, gerr := providergroup.get(h.groups, auth.user_id, id)
	if gerr.code != .None do return respond_error(gerr, req.request_id)
	domain.provider_group_destroy(group)
	sel, err := providergroup.select_for_bridge(h.groups, providergroup.Select_Request{owner = auth.user_id, agent_id = provider_group_request_field(req, "agent_id"), bridge_id = bridge_id, ref = ref}, context.temp_allocator)
	if err.code != .None do return respond_error(err, req.request_id)
	skipped := make([]Provider_Group_Skip_Wire, len(sel.skipped), context.temp_allocator)
	for s, i in sel.skipped do skipped[i] = {s.position, providergroup.SKIP_REASON_NAMES[s.reason], s.cause}
	out := Provider_Group_Preview_Wire {
		provider_group_id = id, bridge_id = bridge_id, strategy = contracts.provider_group_strategy_name(sel.strategy),
		selected = {
			position = sel.entry.position, provider = sel.entry.provider,
			provider_profile = domain.profile_effective_id(sel.entry.provider, sel.entry.provider_profile),
			model = sel.model, entry_model = sel.entry.model, transport = sel.transport,
			transport_source = PROVIDER_GROUP_TRANSPORT_SOURCE_NAMES[sel.transport_source],
			acp_fallback = sel.acp_fallback,
			acp_fallback_reason = contracts.ACP_AVAILABILITY_REASON_WIRE[sel.acp_fallback_reason] if sel.acp_fallback else "",
		},
		skipped = skipped,
	}
	return respond_success_typed(out, req.request_id, auth_ctx_server_time(req))
}

// POST /api/v1/provider-groups/cooldowns/clear
// {bridge_id, provider?, provider_profile?, model?}: the user's manual retry.
provider_group_cooldowns_clear_handler :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Provider_Group_Handlers)(ctx)
	auth, ok, resp := provider_group_ready(h, req)
	if !ok do return resp
	body: struct {
		bridge_id, provider, provider_profile, model: string,
	}
	value, parse_err := json.parse_string(req.body, .JSON, allocator = context.temp_allocator)
	object, is_object := value.(json.Object)
	if parse_err != nil || !is_object do return respond_error(domain.domain_error(.Validation_Failed, "request must be a JSON object"), req.request_id)
	for key, field in object {
		switch key {
		case "bridge_id", "provider", "provider_profile", "model":
			if _, text := field.(json.String); !text do return respond_error(domain.domain_error(.Validation_Failed, "cooldown clear fields must be strings"), req.request_id)
		case:
			return respond_error(domain.domain_error(.Validation_Failed, "unknown cooldown clear field"), req.request_id)
		}
	}
	if json.unmarshal_string(req.body, &body, .JSON, context.temp_allocator) != nil do return respond_error(domain.domain_error(.Validation_Failed, "invalid cooldown clear request"), req.request_id)
	cleared, err := providergroup.clear_cooldowns(h.groups, auth.user_id, body.bridge_id, body.provider, body.provider_profile, body.model)
	if err.code != .None do return respond_error(err, req.request_id)
	return respond_success_typed(struct {
		bridge_id: string `json:"bridge_id"`,
		cleared:   int    `json:"cleared"`,
	}{strings.trim_space(body.bridge_id), cleared}, req.request_id, auth_ctx_server_time(req))
}
