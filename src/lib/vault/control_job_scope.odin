package vault

// Verify the signed capability at the decrypting endpoint as well as ingress.
control_job_scope_ok :: proc(scope,tool,operation:string)->bool {
	if !control_scopes_valid(scope) do return false
	if tool=="" do return operation=="read" || operation=="seal"
	switch tool {
	case "artifacts.list","artifacts.get","artifacts.versions","artifacts.comments.list":return operation=="read" && control_scope_has(scope,"mcp:artifacts:read")
	// artifacts.comments.resolve seals nothing, so it never becomes a job.
	case "artifacts.create","artifacts.update","artifacts.comments.create":return operation=="seal_resource" && control_scope_has(scope,"mcp:artifacts:write")
	case "memories.list","memories.get":return operation=="read" && control_scope_has(scope,"mcp:memories:read")
	case "projects.list","projects.get":return operation=="read" && control_scope_has(scope,"mcp:projects:read")
	case "issues.list","issues.get":return operation=="read" && control_scope_has(scope,"mcp:issues:read")
	// Only a sealed app name/description is relayed; runs carry no sealed text.
	case "apps.list","apps.get":return operation=="read" && control_scope_has(scope,"mcp:apps:read")
	// Only the name and description of apps.create/apps.update are sealed.
	case "apps.create","apps.update":return operation=="seal_resource" && control_scope_has(scope,"mcp:apps:write")
	// Only a skill's sealed title, description and body are relayed; usage and
	// installs carry no sealed text, so skills.usage and skills.install never
	// become jobs.
	case "skills.list","skills.get":return operation=="read" && control_scope_has(scope,"mcp:skills:read")
	case "instances.attach_external","instances.update_external":return operation=="seal_resource" && control_scope_has(scope,"mcp:claims")
	case "work.start","work.finish":return operation=="seal_resource" && control_scope_has(scope,"mcp:claims") && control_scope_has(scope,"mcp:tasks:write")
	case "inbox.read":return operation=="read" && control_scope_has(scope,"mcp:claims")
	// work.pending lists work waiting for an external agent: a task read.
	case "work.pending":return operation=="read" && control_scope_has(scope,"mcp:tasks:read")
	// recall.search is answered from a bridge's index; control_recall_request holds the
	// kinds it names to the same consent.
	case CONTROL_RECALL_TOOL:return operation==CONTROL_RECALL_OPERATION && control_scope_has(scope,"mcp:tasks:read")
	case "messages.read":return operation=="read" && control_scope_has(scope,"mcp:messages:read")
	case "topics.read":return operation=="read" && control_scope_has(scope,"mcp:topics:open")
	case "inbox.send":return operation=="seal_message" && control_scope_has(scope,"mcp:claims")
	case "memories.create","memories.update":return operation=="seal_resource" && control_scope_has(scope,"mcp:memories:write")
	case "projects.create","projects.update":return operation=="seal_resource" && control_scope_has(scope,"mcp:projects:write")
	case "issues.create","issues.update","issues.comment":return operation=="seal_resource" && control_scope_has(scope,"mcp:issues:write")
	case "agents.list","agents.get":return operation=="read" && control_scope_has(scope,"mcp:agents:read")
	case "instances.list","instances.get","bridges.list","providers.list":return operation=="read" && control_scope_has(scope,"mcp:instances:read")
	case "agents.create","agents.update","agents.archive":return operation=="seal_agent" && control_scope_has(scope,"mcp:agents:write")
	case "chains.list","chains.get","events.wait":return operation=="read"
	case "chains.create":return operation=="seal"
	case "tasks.list","tasks.get":return operation=="read" && control_scope_has(scope,"mcp:tasks:read")
	case "chains.message":return operation=="seal_message" && control_scope_has(scope,"mcp:chains:message")
	case "tasks.comment":return operation=="seal_comment" && control_scope_has(scope,"mcp:tasks:write")
	case "tasks.create","tasks.update","tasks.control","chains.update":return operation=="seal_task" && control_scope_has(scope,"mcp:tasks:write")
	}
	return false
}
