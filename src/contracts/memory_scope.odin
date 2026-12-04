package contracts

MEMORY_SCOPE_PROJECT :: "project"
MEMORY_SCOPE_GLOBAL :: "global"

// Flat write parameters for proposals, scope edits and migration cards.
// A missing scope means one explicit project_id, or the caller's trusted
// current project. A missing template_id means any role for that audience.
Memory_Scope_Input :: struct {
	scope:       string `json:"scope,omitempty"`,
	project_id:  string `json:"project_id,omitempty"`,
	template_id: string `json:"template_id,omitempty"`,
}

memory_scope_valid :: proc(scope: string) -> bool {
	return scope == MEMORY_SCOPE_PROJECT || scope == MEMORY_SCOPE_GLOBAL
}
