package mcp

import vault "odin_test:lib/vault"
import "core:strings"

scopes_valid :: vault.control_scopes_valid
scope_subset :: vault.control_scope_subset
consent_version :: vault.control_consent_version

// OAuth scope order is immaterial; normalize before putting it in signed data.
// An omitted scope requests every supported capability so the consent page can
// offer all of them; the user's selection there decides what is granted.
canonical_scopes :: proc(raw:string)->(string,bool) {
	if raw=="" do return supported_scope_string(),true
	if len(raw)>1024 do return "",false
	parts:=strings.split(raw," ",context.temp_allocator)
	seen:=make(map[string]bool,context.temp_allocator)
	for part in parts {
		known:=part==DELEGATION_SCOPE
		for capability in vault.CONTROL_SCOPE_CAPABILITIES do if part==capability do known=true
		if !known || seen[part] do return "",false
		seen[part]=true
	}
	if !seen[DELEGATION_SCOPE] do return "",false
	b:=strings.builder_make(context.temp_allocator)
	strings.write_string(&b,DELEGATION_SCOPE)
	for capability in vault.CONTROL_SCOPE_CAPABILITIES do if seen[capability] {strings.write_byte(&b,' ');strings.write_string(&b,capability)}
	return strings.to_string(b),true
}

supported_scopes :: proc()->[]string {
	out:=make([]string,len(vault.CONTROL_SCOPE_CAPABILITIES)+1,context.temp_allocator)
	out[0]=DELEGATION_SCOPE
	for value,i in vault.CONTROL_SCOPE_CAPABILITIES do out[i+1]=value
	return out
}
// Space-separated supported_scopes(), DELEGATION_SCOPE first: the canonical
// form of a request for every capability.
supported_scope_string :: proc()->string {
	return strings.join(supported_scopes()," ",context.temp_allocator)
}
// A tool that covers several operations is listed when the connection may do any
// of them; each call is still checked as the operation it names.
scope_lists_tool :: proc(scope,tool:string)->bool {
	for group in TOOL_GROUPS do if group.name==tool {
		for operation in group.operations do if scope_allows_tool(scope,operation.tool) do return true
		return false
	}
	if tool=="chains.create" && scope_allows_tool(scope,WORK_CHAIN_CREATE) do return true
	return scope_allows_tool(scope,tool)
}

// One listed tool for several operations, picked by one argument. Each
// operation keeps its own name for permissions, receipts and sealing, and
// clients that still hold the earlier tool list can call it by that name.
Tool_Operation :: struct {value,tool,id_field,id_prefix:string}
Tool_Group :: struct {name,selector:string,operations:[]Tool_Operation}
// With id_field the group's own argument is `id`; it carries that operation's id.
TOOL_GROUPS := [?]Tool_Group{
	{"instances.external","action",{{"attach","instances.attach_external","",""},{"update","instances.update_external","",""},{"detach","instances.detach_external","",""},{"get","instances.get_external","",""}}},
	{"instances.control","action",{{"start","instances.start","",""},{"stop","instances.stop","",""}}},
	{"artifacts.comment","action",{{"create","artifacts.comments.create","",""},{"resolve","artifacts.comments.resolve","",""}}},
	{"topics.update","action",{{"append","topics.append","",""},{"edit","topics.edit","",""},{"pin","topics.pin","",""}}},
	{"records.archive","type",{{"agent","agents.archive","agent_id","agt_"},{"project","projects.archive","project_id","proj_"},{"memory","memories.archive","memory_id","mem_"}}},
	{"records.delete","type",{{"issue","issues.delete","issue_id","iss_"},{"artifact","artifacts.delete","artifact_id","art_"}}},
}

// Authorization is independent of the tool catalog: defining a capability
// never advertises or activates an unimplemented operation.
scope_allows_tool :: proc(scope,tool:string)->bool {
	if !scopes_valid(scope) do return false
	capability:string
	switch tool {
	case "chains.list","chains.get","events.wait":capability=DELEGATION_SCOPE
	case "chains.message":capability="mcp:chains:message"
	case "instances.attach_external","instances.update_external","instances.detach_external","instances.get_external","inbox.read","inbox.send":capability="mcp:claims"
	// A record is a task written as an external agent, so it needs both: a
	// grant signed for one of them gains nothing new.
	case "work.start","work.finish",WORK_CHAIN_CREATE:return vault.control_scope_has(scope,"mcp:claims") && vault.control_scope_has(scope,"mcp:tasks:write")
	case "tasks.list","tasks.get","work.pending","recall.search":capability="mcp:tasks:read"
	case "tasks.create","tasks.update","tasks.comment","tasks.control","chains.configure","chains.update":capability="mcp:tasks:write"
	case "agents.list","agents.get":capability="mcp:agents:read"
	case "agents.create","agents.update","agents.archive":capability="mcp:agents:write"
	case "instances.list","instances.get","instances.operations","bridges.list","providers.list":capability="mcp:instances:read"
	case "fleet.read","fleet.status":capability="mcp:instances:read"
	case "fleet.apply","fleet.retry":capability="mcp:instances:control"
	case "chains.create","instances.create","instances.start","instances.stop","instances.reconfigure":capability="mcp:instances:control"
	case "topics.list","topics.get":capability="mcp:topics:read"
	case "topics.read":capability="mcp:topics:open"
	case "messages.read":capability="mcp:messages:read"
	// Answering a question writes a user message: it needs both (see answer.odin).
	case MESSAGES_ANSWER_TOOL:return vault.control_scope_has(scope,"mcp:messages:read") && vault.control_scope_has(scope,"mcp:chains:message")
	case "topics.create","topics.append","topics.edit","topics.pin":capability="mcp:topics:write"
	case "memories.list","memories.get":capability="mcp:memories:read"
	case "memories.create","memories.update","memories.archive":capability="mcp:memories:write"
	case "projects.list","projects.get":capability="mcp:projects:read"
	case "projects.create","projects.update","projects.archive":capability="mcp:projects:write"
	case "issues.list","issues.get":capability="mcp:issues:read"
	case "issues.create","issues.update","issues.delete","issues.comment":capability="mcp:issues:write"
	case "artifacts.list","artifacts.get","artifacts.versions","artifacts.comments.list":capability="mcp:artifacts:read"
	case "artifacts.create","artifacts.update","artifacts.delete","artifacts.comments.create","artifacts.comments.resolve":capability="mcp:artifacts:write"
	// Neither apps capability implies the other.
	case "apps.list","apps.get","apps.runs":capability="mcp:apps:read"
	case "apps.create","apps.update","apps.configure","apps.control":capability="mcp:apps:write"
	// Neither skills capability implies the other.
	case "skills.list","skills.get","skills.usage":capability="mcp:skills:read"
	case "skills.install":capability="mcp:skills:write"
	case:return false
	}
	return vault.control_scope_has(scope,capability)
}
