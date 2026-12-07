package fleet_application

import "core:encoding/json"
import "core:strings"
import domain "odin_test:hub/domain"

parse_preview :: proc(value: json.Value) -> (domain.Fleet_Settings_Draft, bool) {
	o, object := value.(json.Object)
	if !object || len(o) != 3 do return {}, false
	// Reuse the strict full-draft parser; this literal is never persisted or used
	// to allocate an application. Unknown fields still fail closed.
	copy := make(json.Object, context.temp_allocator)
	for key, v in o do copy[key] = v
	copy["request_id"] = json.String("preview")
	input, valid := parse_apply(copy)
	return {input.expected_revision, input.default_runtime, input.overrides}, valid
}

// HTTP, MCP and the CLI's REST transport share one strict draft contract.
parse_apply :: proc(value: json.Value) -> (domain.Fleet_Apply_Input, bool) {
	o, object := value.(json.Object)
	if !object || len(o) != 4 do return {}, false
	input, field := parse_apply_field(o)
	return input, field == ""
}

// parse_apply_field names the first missing or unusable draft field ("" when the
// draft is valid). It does not look for extra fields: parse_apply's count does.
parse_apply_field :: proc(o: json.Object) -> (domain.Fleet_Apply_Input, string) {
	for key in ([]string{"request_id", "expected_revision", "default_runtime", "overrides"}) do if _, present := o[key]; !present do return {}, key
	request, typed := o["request_id"].(json.String)
	if !typed || strings.trim_space(string(request)) == "" || len(request) > 128 do return {}, "request_id"
	revision, integer := o["expected_revision"].(json.Integer)
	if !integer || revision < 0 do return {}, "expected_revision"
	if !runtime_object(o["default_runtime"]) do return {}, "default_runtime"
	overrides, array := o["overrides"].(json.Array)
	if !array do return {}, "overrides"
	for v in overrides {
		entry, obj := v.(json.Object)
		if !obj || len(entry) != 2 || !runtime_object(entry["runtime"]) do return {}, "overrides"
		id, valid := entry["agent_id"].(json.String)
		if !valid || strings.trim_space(string(id)) == "" do return {}, "overrides"
	}
	data, _ := json.marshal(o, allocator=context.temp_allocator)
	input: domain.Fleet_Apply_Input
	if json.unmarshal(data, &input, .JSON, context.temp_allocator) != nil do return {}, "default_runtime"
	return input, ""
}

// runtime_object: {provider, model[, provider_profile]} or, naming a Provider
// Group (REQ-PG-5), {provider_group_id[, provider_group_strategy]} where
// provider/profile/model are optional (the group's representative entry fills
// them on save).
runtime_object :: proc(value: json.Value) -> bool {
	o, obj := value.(json.Object)
	if !obj || len(o) < 1 || len(o) > 5 do return false
	for key, v in o {
		switch key {
		case "provider", "provider_profile", "model", "provider_group_id", "provider_group_strategy":
		case: return false
		}
		if _, typed := v.(json.String); !typed do return false
	}
	if group, named := o["provider_group_id"].(json.String); named && strings.trim_space(string(group)) != "" do return true
	if _, has_strategy := o["provider_group_strategy"]; has_strategy do return false
	for key in ([]string{"provider", "model"}) {
		v, typed := o[key].(json.String)
		if !typed || strings.trim_space(string(v)) == "" do return false
	}
	return true
}
