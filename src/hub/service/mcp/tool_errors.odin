package mcp

import "core:strings"

// Fixed text for the two refusals a caller can fix by reading again. It names only
// arguments and read tools: never an id, title or revision value, and the same text
// for a missing record and for one of another owner.
not_found :: proc(arguments,tools:string)->string {
	return strings.concatenate({"not_found: check ",arguments," with ",tools},context.temp_allocator)
}

// What a bare code means for one tool. Any other code, and one that already names
// its argument, passes unchanged.
tool_error :: proc(tool,code:string)->string {
	switch code {
	case "not_found":return not_found(tool_not_found(tool))
	case "revision_conflict":
		read,field:=tool_revision(tool)
		return strings.concatenate({"revision_conflict: read ",read," again and review what changed, then send its ",field," as expected_revision"},context.temp_allocator)
	}
	return code
}

// The read that carries a tool's expected_revision, and the field it is in.
@(private="file")
tool_revision :: proc(tool:string)->(read,field:string) {
	switch tool {
	case "chains.configure","chains.update":return "chains.get","configuration_revision"
	case "fleet.apply":return "fleet.read","revision"
	case "instances.create":return "agents.get","revision"
	case "instances.update_external","instances.detach_external":return "instances.external","revision"
	}
	if dot:=strings.index_byte(tool,'.');dot>0 do return strings.concatenate({tool[:dot],".get"},context.temp_allocator),"revision"
	return tool,"revision"
}

// The arguments left to blame when the failing lookup named none.
@(private="file")
tool_not_found :: proc(tool:string)->(arguments,tools:string) {
	switch tool {
	case "chains.create":return "coordinator_agent_id, bridge_id and project_id","agents.list, bridges.list and projects.list"
	case "tasks.create","tasks.update":return "chain_id, depends_on, assignee_agent_id, reviewers and bridge_id","chains.list, tasks.list, agents.list and bridges.list"
	case "tasks.get","tasks.control","tasks.comment":return "chain_id and task_id","tasks.list"
	case "chains.configure":return "chain_id, agent_id and bridge_id","chains.list, agents.list and bridges.list"
	case "tasks.list":return "chain_id","chains.list"
	case "agents.create","agents.update":return "supports and template_id","bridges.list and agents.get"
	// records.archive and records.delete name every record by id.
	case "agents.archive":return "id","agents.list"
	case "projects.archive":return "id","projects.list"
	case "memories.archive":return "id","memories.list"
	case "issues.delete":return "id","issues.list"
	case "artifacts.delete":return "id","artifacts.list"
	case "agents.get":return "agent_id","agents.list"
	case "instances.create":return "agent_id, chain_id, bridge_id and project_id","agents.list, chains.list, bridges.list and projects.list"
	case "instances.reconfigure":return "agent_instance_id, bridge_id and project_id","instances.list, bridges.list and projects.list"
	case "instances.operations":return "operation_tool, request_id and agent_instance_id","instances.list"
	case "instances.list":return "agent_id and bridge_id","agents.list and bridges.list"
	case "instances.get","instances.start","instances.stop":return "agent_instance_id","instances.list"
	case "work.start":return "task_id, chain_id, project_id and agent_id","tasks.list, chains.list, projects.list and agents.list"
	case WORK_CHAIN_CREATE:return "project_id","projects.list"
	case "work.finish":return "task_id","tasks.list"
	case "work.pending":return "chain_id, project_id, agent_id and agent_instance_id","chains.list, projects.list, agents.list and instances.list"
	case "recall.search":return "chain_id and project_id","chains.list and projects.list"
	case "messages.read":return "conversation_id and message_id","recall.search"
	case MESSAGES_ANSWER_TOOL:return "conversation_id and message_id","messages.read"
	case "topics.list","topics.create":return "project_id","projects.list"
	case "topics.get","topics.append","topics.edit","topics.pin":return "topic_id","topics.list"
	case "topics.read":return "topic_id","recall.search and topics.list"
	case "instances.attach_external":return "agent_id, chain_id and project_id","agents.list, chains.list and projects.list"
	case "instances.update_external","instances.detach_external","instances.get_external","inbox.read","inbox.send":return "agent_instance_id","instances.list"
	case "providers.list":return "bridge_id, agent_id and provider_profile","bridges.list, agents.list and providers.list"
	case "chains.list","agents.list","bridges.list","projects.list":return "cursor",tool
	case "memories.create","memories.update":return "project_id, template_id or agent_id","projects.list, agents.get or agents.list"
	case "memories.get":return "memory_id","memories.list"
	case "memories.list":return "agent_id, project_id, bridge_id and template_id","agents.list, projects.list, bridges.list and agents.get"
	case "projects.create","projects.update":return "bridge_paths","bridges.list"
	case "projects.get":return "project_id","projects.list"
	case "issues.create","issues.list":return "target_id and chain_id","projects.list, agents.list, bridges.list and chains.list"
	case "issues.get","issues.update","issues.comment":return "issue_id","issues.list"
	case "artifacts.create","artifacts.list":return "task_id, chain_id, project_id, agent_id and agent_instance_id","tasks.list, chains.list, projects.list, agents.list and instances.list"
	case "artifacts.get","artifacts.update","artifacts.versions","artifacts.comments.list":return "artifact_id","artifacts.list"
	case "artifacts.comments.create","artifacts.comments.resolve":return "artifact_id and thread_id","artifacts.list and artifacts.comments.list"
	case "fleet.read","fleet.apply":return "bridge_id","bridges.list"
	case "apps.list":return "project_id","projects.list"
	case "apps.get":return "app_id","apps.list"
	case "apps.runs":return "app_id, env and run_id","apps.list and apps.runs"
	case "apps.create":return "project_id","projects.list"
	case "apps.update":return "app_id","apps.list"
	case "apps.configure":return "app_id and bridge_id","apps.list and bridges.list"
	case "apps.control":return "app_id, env, version and run_id","apps.get and apps.runs"
	case "fleet.status","fleet.retry":return "bridge_id and application_id","bridges.list and fleet.apply"
	case "skills.list":return "cursor","skills.list"
	case "skills.get":return "slug","skills.list"
	case "skills.usage":return "slug and agent_id","skills.list and agents.list"
	case "skills.install":return "slug and scope_id","skills.list, projects.list, agents.list and agents.get"
	}
	// chains.get, chains.update, chains.message and events.wait.
	return "chain_id","chains.list"
}
