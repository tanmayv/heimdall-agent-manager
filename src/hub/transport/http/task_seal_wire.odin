package http

import "core:strings"
import "core:encoding/json"
import domain "odin_test:hub/domain"
import taskseal "odin_test:lib/taskseal"

task_prose_seal_error :: proc() -> domain.Domain_Error {
	return domain.domain_error(.Validation_Failed, "seal task requirements and handoff text before sending", `{"code":"task_prose_unsealed"}`)
}

// Read exactly the values the Hub will save. Keep unrelated VCS/output data
// verbatim and canonicalise only the validated prose object.
task_handoff_from_wire :: proc(params: string) -> (summary, handoff: string, ok: bool) {
	obj, valid := taskseal.object(params)
	if !valid do return "", "", false
	if value, present := obj["summary"]; present {
		text, typed := value.(json.String)
		if !typed do return "", "", false
		summary = string(text)
		if summary != "" && !taskseal.is_sealed(summary) do return "", "", false
	}
	if value, present := obj["handoff"]; present {
		facet, typed := value.(json.Object)
		if !typed do return "", "", false
		if _, sealed := taskseal.transform(&facet, .Handoff, nil); !sealed do return "", "", false
		data, err := json.marshal(facet, allocator=context.temp_allocator)
		if err != nil do return "", "", false
		handoff = string(data)
	}
	return summary, handoff, true
}

task_handoff_sealed :: proc(params: string) -> bool {
	_, _, ok := task_handoff_from_wire(params)
	return ok
}

task_proposal_from_wire :: proc(params: string) -> (string, bool) {
	if params == "" do return "", true
	obj, parsed := taskseal.object(params)
	if !parsed do return "", false
	tasks, present := obj["tasks"]
	if !present do return "", true
	if !taskseal.proposal(tasks, nil) do return "", false
	data, err := json.marshal(tasks, allocator=context.temp_allocator)
	return string(data), err == nil
}

task_prose_create_fallback_sealed :: proc(body, brief: string) -> bool {
	if json_string(brief, "goal") != "" do return true
	// The service uses title/description as a fallback when merging actors.
	fallback := strings.trim_space(json_string(body, "description"))
	if fallback == "" do fallback = strings.trim_space(json_string(body, "title"))
	return fallback == "" || taskseal.is_sealed(fallback)
}
