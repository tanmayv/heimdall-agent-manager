package domain

// Project_State mirrors Agent_State: projects are soft-archived (reversible),
// never hard-deleted. Archived projects are still returned by lists (parity with
// agents) and simply carry the Archived state.
Project_State :: enum {
	Active,
	Archived,
}

Project :: struct {
	project_id:    Project_ID,
	owner_user_id: User_ID,
	name:          string,
	slug:          string,
	description:   string,
	repo_url:      string,
	vcs_kind:      string,
	default_path:  string,
	state:         Project_State,
	created_at:    string,
	updated_at:    string,
	// execution_mode: "host" (default) or "sandbox". User-set only.
	execution_mode: string,
	// The project's own coordinator, read only (written by
	// project_set_coordinator): the home chain whose conversation is the project's
	// main chat, and that chain's coordinator instance. Both are "" when the
	// project has no coordinator, or its home chain has ended.
	coordinator_chain_id:          string,
	coordinator_agent_instance_id: string,
}

// CONVERSATION_PROJECT_SLUG names the built-in project every user gets for
// open-ended conversations ("without a project" in the UI). It needs no folder
// or repository: its agents run in their own run directory.
CONVERSATION_PROJECT_SLUG :: "conversation"

project_is_conversation :: proc(project: Project) -> bool {
	return project.slug == CONVERSATION_PROJECT_SLUG
}

project_state_string :: proc(state: Project_State) -> string {
	if state == .Archived do return "archived"
	return "active"
}

Project_Bridge_Path :: struct {
	project_id:        Project_ID,
	bridge_id:         string,
	owner_user_id:     User_ID,
	path:              string,
	is_validated:      bool,
	last_validated_at: string,
	validation_error:  string,
	validation_details_json: string,
	created_at:        string,
	updated_at:        string,
}
