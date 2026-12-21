package domain

import "core:strings"

// Skill catalog domain (docs/plans/skills-catalog-and-usage.md §2). A catalog
// skill is one `skills` row plus immutable `skill_revisions` rows. The slug is
// plaintext; title, description, body and files are sealed vault envelopes
// (plaintext only for an owner without a vault). The skills row carries a copy
// of the current revision's title and description so the list needs no join.

Skill :: struct {
	skill_id:               string,
	owner_user_id:          User_ID,
	slug:                   string,
	source:                 string, // "user" | "imported" | "memory"
	source_ref:             string,
	title:                  string,
	description:            string,
	current_revision:       i64,
	status:                 string, // "active" | "archived"
	created_by_instance_id: string,
	created_at:             string,
	updated_at:             string,
	// Read-only aggregates filled by list/get from skill_installs.
	installs_total:         int,
	installs_enabled:       int,
}

Skill_Revision :: struct {
	skill_id:    string,
	revision:    i64,
	title:       string,
	description: string,
	body:        string,
	files:       string,
	blob_hash:   string,
	created_at:  string,
}

// Skill_Revision_Write is a new revision appended to an existing skill. The
// repository assigns expected_revision+1 only when the skill's
// current_revision still equals expected_revision (compare-and-set).
Skill_Revision_Write :: struct {
	owner_user_id:     User_ID,
	skill_id:          string,
	expected_revision: i64,
	revision:          Skill_Revision, // revision number is set by the caller to expected_revision+1
	updated_at:        string,
}

Skill_Filter :: struct {
	owner_user_id: User_ID,
	status:        string, // "" = any
	source:        string, // "" = any
}

// Skill_Install is one skill_installs row (§2.3): a catalog skill made
// available at one scope. slug is joined from skills for display.
Skill_Install :: struct {
	install_id:      string,
	owner_user_id:   User_ID,
	skill_id:        string,
	slug:            string,
	scope_kind:      string, // "global" | "project" | "template" | "agent"
	scope_id:        string, // "" for global
	enabled:         bool,
	pinned_revision: i64, // 0 follows the skill's current_revision
	created_at:      string,
	updated_at:      string,
}

Skill_Install_Filter :: struct {
	owner_user_id: User_ID,
	skill_id:      string, // "" = any
	scope_kind:    string, // "" = any
	scope_id:      string, // matched only when scope_kind is set
}

// Skill_Install_Scope_Set names the four scopes an agent launch sits in (§2.4).
// An empty id matches no install of that scope kind.
Skill_Install_Scope_Set :: struct {
	owner_user_id: User_ID,
	agent_id:      string,
	template_id:   string,
	project_id:    string,
}

// Skill_Install_Candidate is an install that applies to a scope set, on an
// active skill, with the revision it would deliver and that revision's hash.
Skill_Install_Candidate :: struct {
	install:          Skill_Install,
	source:           string, // the skill's source ("user" | "imported" | "memory")
	current_revision: i64,
	revision:         i64, // pinned_revision, or current_revision when the pin is 0
	blob_hash:        string,
}

// Stable `details.code` values of skill errors (§3.2).
SKILL_ERROR_SLUG_INVALID :: "slug_invalid"
SKILL_ERROR_SLUG_TAKEN :: "slug_taken"
SKILL_ERROR_READ_ONLY :: "skill_read_only"
SKILL_ERROR_NOT_SEALED :: "skill_not_sealed"
SKILL_ERROR_LIMIT :: "skill_limit_reached"
SKILL_ERROR_REVISION_CONFLICT :: "revision_conflict"
SKILL_ERROR_TOO_LARGE :: "skill_too_large"
// A memory skill whose targeting the catalog cannot express (an AND across
// dimensions, or a bridge limit) was converted with keep_targeting (§2.6).
SKILL_ERROR_TARGETING_NOT_CONVERTIBLE :: "targeting_not_convertible"

// skill_error builds a domain error whose details carry the stable skill code.
skill_error :: proc(code: Error_Code, detail_code, message: string) -> Domain_Error {
	return domain_error(code, message, strings.concatenate({`{"code":"`, detail_code, `"}`}, context.temp_allocator))
}

// SKILL_MEMORY_SLUG_PREFIX is reserved for memory-backed skills ("mem-<id>").
SKILL_MEMORY_SLUG_PREFIX :: "mem-"

// skill_memory_slug is the directory name of a memory-backed skill. It must
// equal agent_service.bootstrap_skill_name (bootstrap_safe_slug of the memory
// id) so the catalog shows the name agents actually see. It is duplicated here
// because the agent service will import the skill service (plan T3).
skill_memory_slug :: proc(memory_id: string, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	last_dash := false
	lowered := strings.to_lower(strings.trim_space(memory_id), context.temp_allocator)
	for ch in lowered {
		switch ch {
		case 'a' ..= 'z', '0' ..= '9':
			strings.write_rune(&b, ch); last_dash = false
		case '-', '_', ' ', '.', '/', ':':
			if !last_dash { strings.write_byte(&b, '-'); last_dash = true }
		case:
		}
	}
	return strings.trim(strings.to_string(b), "-")
}
