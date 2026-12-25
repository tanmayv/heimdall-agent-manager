package vault

import "core:encoding/json"
import "core:strings"

// recall.search over MCP (docs/recall.md): an approved bridge answers from its own
// index of opened content. The job carries a query instead of sealed records, and
// no browser holds that index, so only a bridge may take it.
CONTROL_RECALL_TOOL :: "recall.search"
CONTROL_RECALL_OPERATION :: "recall"
CONTROL_RECALL_QUERY_MAX :: 1000
CONTROL_RECALL_LIMIT_MAX :: 20
CONTROL_RECALL_LIMIT_DEFAULT :: 8

// The kinds a caller may name.
CONTROL_RECALL_KINDS := [?]string{"chain","task","comment","memory","message","topic"}

Control_Recall_Request :: struct {
	query:string,
	kinds:[]string,
	project_id:string `json:"project_id,omitempty"`,
	chain_id:string `json:"chain_id,omitempty"`,
	limit:int,
}
Control_Recall_Item :: struct {
	kind,id,title,excerpt:string,
	project_id:string `json:"project_id,omitempty"`,
	chain_id:string `json:"chain_id,omitempty"`,
	task_id:string `json:"task_id,omitempty"`,
	// Set for a message: messages.read opens it there.
	conversation_id:string `json:"conversation_id,omitempty"`,
	updated_at:string `json:"updated_at,omitempty"`,
}
Control_Recall_Result :: struct {
	items:[]Control_Recall_Item,
	warnings:[]string,
}

// control_recall_kind_ok: the consent that lets a client read the records of kind
// also lets it search them; recall.search itself needs mcp:tasks:read.
control_recall_kind_ok :: proc(scope,kind:string)->bool {
	if !control_scopes_valid(scope) || !control_scope_has(scope,"mcp:tasks:read") do return false
	switch kind {
	case "chain","task","comment":return true
	case "memory":return control_scope_has(scope,"mcp:memories:read")
	case "message":return control_scope_has(scope,"mcp:messages:read")
	// mcp:topics:read covers sealed topics only.
	case "topic":return control_scope_has(scope,"mcp:topics:open")
	}
	return false
}
// control_recall_item_kind is the searchable kind an index entry belongs to. A task's
// hand-offs, decisions, dead ends and hiccups are found under "task".
control_recall_item_kind :: proc(kind:string)->string {
	switch kind {
	case "task-chain","chain":return "chain"
	case "task","handoff","decision","dead_end","hiccup":return "task"
	case "topic-section","topic":return "topic"
	case "comment","memory","message":return kind
	}
	return ""
}
control_recall_kind_requested :: proc(request:Control_Recall_Request,kind:string)->bool {
	for wanted in request.kinds do if wanted==kind do return true
	return false
}
control_recall_request_ok :: proc(scope:string,request:Control_Recall_Request)->bool {
	query:=strings.trim_space(request.query)
	if len(query)<2 || len(request.query)>CONTROL_RECALL_QUERY_MAX || request.limit<1 || request.limit>CONTROL_RECALL_LIMIT_MAX do return false
	if len(request.kinds)<1 || len(request.kinds)>len(CONTROL_RECALL_KINDS) do return false
	for kind in request.kinds do if !control_recall_kind_ok(scope,kind) do return false
	// An ID names one project or chain; it must not smuggle a list into the index filter.
	for id in ([]string{request.project_id,request.chain_id}) do if id!="" && !valid_id_value(id) do return false
	return true
}
// control_recall_request reads the request of a job control_job_verify accepted, and
// holds it to the signed consent again.
control_recall_request :: proc(job:Control_Job)->(Control_Recall_Request,bool) {
	if job.operation!=CONTROL_RECALL_OPERATION || job.tool!=CONTROL_RECALL_TOOL do return {},false
	consent:Control_Consent
	if json.unmarshal_string(job.consent,&consent,.JSON,context.temp_allocator)!=nil do return {},false
	request:Control_Recall_Request
	if json.unmarshal_string(job.payload,&request,.JSON,context.temp_allocator)!=nil do return {},false
	return request,control_recall_request_ok(consent.scope,request)
}
