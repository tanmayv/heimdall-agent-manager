// Skill installs and the effective-set resolver
// (docs/plans/skills-catalog-and-usage.md §2.3, §2.4, §3.2, ticket T2b).
//
// An install makes one catalog skill available at one scope: all agents
// (global), a project, a role template or a single agent. Per skill the most
// specific install wins (agent > template > project > global); the skill is
// delivered when the winner is enabled, at its pinned revision or the current
// one when the pin is 0. A disabled narrower install is therefore an exclusion.
// Archived skills never resolve. Built-in skills are always delivered and
// cannot be installed; memory skills keep their own targeting and cannot be
// installed either (skill_read_only).
package skill

import "base:runtime"
import "core:slice"
import "core:strings"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import platform "odin_test:hub/platform"
import iface "odin_test:hub/repository/iface"
import ownership "odin_test:hub/service/ownership"

// ── Install targets ─────────────────────────────────────────────────────────

// install_scope_rank orders scopes by specificity; higher wins.
install_scope_rank :: proc(scope_kind: string) -> int {
	scope, ok := contracts.skill_install_scope_parse(scope_kind)
	if !ok do return -1
	return int(scope) // Global < Project < Template < Agent by declaration order
}

@(private = "file")
agent_owned :: proc(s: ^Skill_Service, owner: domain.User_ID, agent_id: string) -> (domain.Agent, bool) {
	if s.agents == nil || agent_id == "" do return {}, false
	a, ok, _ := iface.agent_get(s.agents, agent_id)
	return a, ok && a.owner_user_id == owner
}

@(private = "file")
project_owned :: proc(s: ^Skill_Service, owner: domain.User_ID, project_id: string) -> bool {
	if s.projects == nil || project_id == "" do return false
	p, ok, _ := iface.project_get(s.projects, domain.Project_ID(project_id))
	return ok && p.owner_user_id == owner
}

// template_available mirrors content.template_available (the memory targeting
// check): built-in and system templates are available to every owner, others
// only to their owner.
@(private = "file")
template_available :: proc(s: ^Skill_Service, owner: domain.User_ID, template_id: string) -> bool {
	if template_id == "" do return false
	switch template_id {
	case domain.TEMPLATE_BOT_WEB_ID, domain.TEMPLATE_BOT_ID, domain.TEMPLATE_EMPTY_ID, domain.TEMPLATE_COORDINATOR_ID,
	     domain.TEMPLATE_WORKER_ID, domain.TEMPLATE_REVIEWER_ID, domain.TEMPLATE_SOLOIST_ID, domain.TEMPLATE_CURATOR_ID:
		return true
	}
	if _, builtin := domain.builtin_template(template_id); builtin do return true
	if s.content == nil do return false
	t, ok, _ := iface.content_get_template(s.content, template_id)
	return ok && (t.is_system || t.owner_user_id == owner)
}

// validate_install_target checks the scope kind, that scope_id is "" exactly
// for global, and that a project, template or agent target is the owner's.
// A target the owner cannot see answers Not_Found, as memory targets do.
validate_install_target :: proc(s: ^Skill_Service, owner: domain.User_ID, scope_kind, scope_id: string) -> domain.Domain_Error {
	scope, ok := contracts.skill_install_scope_parse(scope_kind)
	if !ok do return domain.domain_error(.Validation_Failed, "scope_kind must be global, project, template or agent")
	if scope == .Global {
		if scope_id != "" do return domain.domain_error(.Validation_Failed, "a global install takes no scope_id")
		return {}
	}
	if strings.trim_space(scope_id) == "" do return domain.domain_error(.Validation_Failed, "scope_id is required for this scope")
	switch scope {
	case .Global:
	case .Project:
		if !project_owned(s, owner, scope_id) do return domain.domain_error(.Not_Found, "project not found")
	case .Template:
		if !template_available(s, owner, scope_id) do return domain.domain_error(.Not_Found, "template not found")
	case .Agent:
		if _, owned := agent_owned(s, owner, scope_id); !owned do return domain.domain_error(.Not_Found, "agent not found")
	}
	return {}
}

// installable_catalog_skill resolves slug to the owner's catalog skill;
// built-in and memory skills answer skill_read_only.
@(private = "file")
installable_catalog_skill :: proc(s: ^Skill_Service, owner: domain.User_ID, slug: string) -> (domain.Skill, bool, domain.Domain_Error) {
	if _, builtin := contracts.agent_scaffold_skill(slug); builtin {
		return {}, false, domain.skill_error(.Forbidden, domain.SKILL_ERROR_READ_ONLY, "built-in skills are always installed and cannot be changed")
	}
	if strings.has_prefix(slug, domain.SKILL_MEMORY_SLUG_PREFIX) {
		return {}, false, domain.skill_error(.Forbidden, domain.SKILL_ERROR_READ_ONLY, "memory skills are targeted on the Memory page")
	}
	if slug == "" do return {}, false, domain.domain_error(.Validation_Failed, "slug is required")
	return iface.skill_get_by_slug(s.skills, owner, slug)
}

// Skill_Install_Input is a PUT body. has_enabled = false means enabled.
Skill_Install_Input :: struct {
	slug:            string,
	scope_kind:      string,
	scope_id:        string,
	enabled:         bool,
	has_enabled:     bool,
	pinned_revision: i64,
}

@(private = "file")
install_enabled :: proc(input: Skill_Install_Input) -> bool {
	return input.enabled if input.has_enabled else true
}

@(private = "file")
validate_pin :: proc(pinned_revision, current_revision: i64) -> domain.Domain_Error {
	if pinned_revision < 0 || pinned_revision > current_revision {
		return domain.domain_error(.Validation_Failed, "pinned_revision must be 0 (follow the current revision) or an existing revision")
	}
	return {}
}

install_wire :: proc(i: domain.Skill_Install) -> contracts.Skill_Install {
	return contracts.Skill_Install{
		install_id = i.install_id, skill_id = i.skill_id, slug = i.slug,
		scope_kind = i.scope_kind, scope_id = i.scope_id, enabled = i.enabled,
		pinned_revision = i.pinned_revision, created_at = i.created_at, updated_at = i.updated_at,
	}
}

// ── Commands ────────────────────────────────────────────────────────────────

// put_skill_install upserts the install of slug at one scope. created reports
// whether a new row was inserted (201) rather than an existing one updated.
put_skill_install :: proc(s: ^Skill_Service, auth: contracts.Auth_Context, input: Skill_Install_Input) -> (install: contracts.Skill_Install, created: bool, err: domain.Domain_Error) {
	if s == nil || s.skills == nil do return {}, false, domain.domain_error(.Internal_Error, "skill repository is not configured")
	owner, ok, owner_err := owner_for_install(auth)
	if !ok do return {}, false, owner_err
	row, found, get_err := installable_catalog_skill(s, owner, input.slug)
	if !found do return {}, false, get_err
	if target_err := validate_install_target(s, owner, input.scope_kind, input.scope_id); target_err.code != .None do return {}, false, target_err
	if pin_err := validate_pin(input.pinned_revision, row.current_revision); pin_err.code != .None do return {}, false, pin_err
	return write_install(s, owner, row, input)
}

@(private = "file")
write_install :: proc(s: ^Skill_Service, owner: domain.User_ID, row: domain.Skill, input: Skill_Install_Input) -> (contracts.Skill_Install, bool, domain.Domain_Error) {
	now := platform.clock_now(s.clock)
	saved, created, err := iface.skill_install_upsert(s.skills, domain.Skill_Install{
		install_id = platform.generate_id(s.ids, "ski_"), owner_user_id = owner, skill_id = row.skill_id,
		scope_kind = input.scope_kind, scope_id = input.scope_id, enabled = install_enabled(input),
		pinned_revision = input.pinned_revision, created_at = now, updated_at = now,
	})
	if err.code != .None do return {}, false, err
	wire := install_wire(saved)
	notify_skill_sync_install(s, owner, wire)
	return wire, created, {}
}

delete_skill_install :: proc(s: ^Skill_Service, auth: contracts.Auth_Context, install_id: string) -> (contracts.Skill_Install, bool, domain.Domain_Error) {
	if s == nil || s.skills == nil do return {}, false, domain.domain_error(.Internal_Error, "skill repository is not configured")
	owner, ok, owner_err := owner_for_install(auth)
	if !ok do return {}, false, owner_err
	if install_id == "" do return {}, false, domain.domain_error(.Not_Found, "skill install not found")
	deleted, found, err := iface.skill_install_delete(s.skills, owner, install_id)
	if !found do return {}, false, err
	wire := install_wire(deleted)
	notify_skill_sync_install(s, owner, wire)
	return wire, true, {}
}

// create_skill_with_install is POST /api/v1/skills with an install object.
// The install is validated before the skill is created, so a bad scope or
// target creates nothing. Its slug must be empty or the new skill's slug, and
// a pin can only be 0 or 1 on a new skill.
create_skill_with_install :: proc(s: ^Skill_Service, auth: contracts.Auth_Context, input: Skill_Write_Input, install: Skill_Install_Input) -> (contracts.Skill_Detail, bool, domain.Domain_Error) {
	if s == nil || s.skills == nil do return {}, false, domain.domain_error(.Internal_Error, "skill repository is not configured")
	owner, ok, owner_err := owner_for_install(auth)
	if !ok do return {}, false, owner_err
	if install.slug != "" && install.slug != input.slug do return {}, false, domain.domain_error(.Validation_Failed, "install.slug must match the new skill's slug")
	if target_err := validate_install_target(s, owner, install.scope_kind, install.scope_id); target_err.code != .None do return {}, false, target_err
	if pin_err := validate_pin(install.pinned_revision, 1); pin_err.code != .None do return {}, false, pin_err
	detail, created, create_err := create_skill(s, auth, input)
	if !created do return {}, false, create_err
	row, found, get_err := iface.skill_get_by_slug(s.skills, owner, detail.slug)
	if !found do return {}, false, get_err
	saved, _, install_err := write_install(s, owner, row, install)
	if install_err.code != .None do return {}, false, install_err
	installs := make([]contracts.Skill_Install, 1)
	installs[0] = saved
	detail.installs = installs
	return detail, true, {}
}

@(private = "file")
owner_for_install :: proc(auth: contracts.Auth_Context) -> (domain.User_ID, bool, domain.Domain_Error) {
	owner, ok, err := ownership.owner_from_auth(auth)
	if !ok do return "", false, err
	// Agents cannot install skills (REQ-SKILL-9).
	if auth.kind == .Instance_Token do return "", false, domain.domain_error(.Forbidden, "agents cannot install skills")
	return owner, true, {}
}

// ── Queries ─────────────────────────────────────────────────────────────────

// list_skill_installs lists the owner's installs, optionally for one skill
// (slug) and one scope. A built-in or memory slug has no installs.
list_skill_installs :: proc(s: ^Skill_Service, auth: contracts.Auth_Context, slug, scope_kind, scope_id: string) -> ([]contracts.Skill_Install, domain.Domain_Error) {
	if s == nil || s.skills == nil do return nil, domain.domain_error(.Internal_Error, "skill repository is not configured")
	owner, ok, err := ownership.owner_from_auth(auth)
	if !ok do return nil, err
	if scope_kind != "" {
		if _, valid := contracts.skill_install_scope_parse(scope_kind); !valid do return nil, domain.domain_error(.Validation_Failed, "scope_kind must be global, project, template or agent")
	} else if scope_id != "" {
		return nil, domain.domain_error(.Validation_Failed, "scope_id needs scope_kind")
	}
	filter := domain.Skill_Install_Filter{owner_user_id = owner, scope_kind = scope_kind, scope_id = scope_id}
	if slug != "" {
		if _, builtin := contracts.agent_scaffold_skill(slug); builtin || strings.has_prefix(slug, domain.SKILL_MEMORY_SLUG_PREFIX) {
			return {}, {}
		}
		row, found, get_err := iface.skill_get_by_slug(s.skills, owner, slug)
		if !found do return nil, get_err
		filter.skill_id = row.skill_id
	}
	rows, list_err := iface.skill_install_list(s.skills, filter)
	if list_err.code != .None do return nil, list_err
	out := make([]contracts.Skill_Install, len(rows))
	for r, i in rows do out[i] = install_wire(r)
	return out, {}
}

// skill_installs_for reads one catalog skill's installs for its detail view.
skill_installs_for :: proc(s: ^Skill_Service, owner: domain.User_ID, skill_id: string) -> ([]contracts.Skill_Install, domain.Domain_Error) {
	rows, err := iface.skill_install_list(s.skills, domain.Skill_Install_Filter{owner_user_id = owner, skill_id = skill_id})
	if err.code != .None do return nil, err
	out := make([]contracts.Skill_Install, len(rows))
	for r, i in rows do out[i] = install_wire(r)
	return out, {}
}

// resolve_installs applies §2.4 to the candidate installs of one scope set:
// per skill the most specific install decides. The result holds one entry per
// skill, sorted by slug, delivered = the deciding install is enabled. It is
// pure so it can be tested over every scope combination.
resolve_installs :: proc(candidates: []domain.Skill_Install_Candidate, allocator := context.allocator) -> []contracts.Skill_Effective_Entry {
	winners := make(map[string]domain.Skill_Install_Candidate, len(candidates), context.temp_allocator)
	for c in candidates {
		prev, seen := winners[c.install.skill_id]
		if !seen || install_scope_rank(c.install.scope_kind) > install_scope_rank(prev.install.scope_kind) {
			winners[c.install.skill_id] = c
		}
	}
	out := make([dynamic]contracts.Skill_Effective_Entry, 0, len(winners), allocator)
	for _, c in winners {
		append(&out, contracts.Skill_Effective_Entry{
			slug = c.install.slug, skill_id = c.install.skill_id, source = c.source,
			revision = c.revision, blob_hash = c.blob_hash, delivered = c.install.enabled,
			install = install_wire(c.install),
		})
	}
	slice.sort_by(out[:], proc(a, b: contracts.Skill_Effective_Entry) -> bool { return a.slug < b.slug })
	return out[:]
}

// effective_catalog_skills resolves the catalog part of an agent's effective
// set: every catalog skill with an applicable install, delivered or excluded.
// T3's manifest builders keep the delivered entries. The caller vouches that
// the scope ids belong to scopes.owner_user_id.
effective_catalog_skills :: proc(s: ^Skill_Service, scopes: domain.Skill_Install_Scope_Set, allocator := context.allocator) -> ([]contracts.Skill_Effective_Entry, domain.Domain_Error) {
	if s == nil || s.skills == nil do return nil, domain.domain_error(.Internal_Error, "skill repository is not configured")
	candidates, err := iface.skill_install_candidates(s.skills, scopes)
	if err.code != .None do return nil, err
	return resolve_installs(candidates, allocator), {}
}

// Catalog_Manifest_Skill is one catalog skills[] entry of a bootstrap manifest.
Catalog_Manifest_Skill :: struct {
	slug:      string,
	blob_hash: string,
}

// manifest_catalog_skills is the catalog part of an agent's bootstrap manifest
// (§4.1): the delivered entries of the effective set in slug order, at most
// limit of them, so the per-agent cap (§2.5) keeps the same skills on every
// render. The resolver runs on a scratch temp arena; only the returned slice
// and its strings are allocated with allocator, which must not be the temp
// allocator. Free the result with manifest_catalog_skills_destroy.
manifest_catalog_skills :: proc(s: ^Skill_Service, scopes: domain.Skill_Install_Scope_Set, limit: int, allocator := context.allocator) -> ([]Catalog_Manifest_Skill, domain.Domain_Error) {
	if limit <= 0 do return nil, {}
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	scratch := context
	scratch.allocator = context.temp_allocator
	entries: []contracts.Skill_Effective_Entry
	err: domain.Domain_Error
	{
		context = scratch
		entries, err = effective_catalog_skills(s, scopes, context.temp_allocator)
	}
	if err.code != .None do return nil, err
	out := make([dynamic]Catalog_Manifest_Skill, 0, min(len(entries), limit), allocator)
	for e in entries {
		if len(out) >= limit do break
		if !e.delivered || e.blob_hash == "" do continue
		append(&out, Catalog_Manifest_Skill{slug = strings.clone(e.slug, allocator), blob_hash = strings.clone(e.blob_hash, allocator)})
	}
	return out[:], {}
}

manifest_catalog_skills_destroy :: proc(items: []Catalog_Manifest_Skill, allocator := context.allocator) {
	for item in items {
		delete(item.slug, allocator)
		delete(item.blob_hash, allocator)
	}
	delete(items, allocator)
}

// get_skill_effective is GET /api/v1/skill-effective: built-ins (always
// delivered) followed by the agent's resolved catalog skills. project_id is
// optional; when given it must be the owner's.
get_skill_effective :: proc(s: ^Skill_Service, auth: contracts.Auth_Context, agent_id, project_id: string) -> (contracts.Skill_Effective, domain.Domain_Error) {
	if s == nil || s.skills == nil do return {}, domain.domain_error(.Internal_Error, "skill repository is not configured")
	owner, ok, err := ownership.owner_from_auth(auth)
	if !ok do return {}, err
	if agent_id == "" do return {}, domain.domain_error(.Validation_Failed, "agent_id is required")
	agent, owned := agent_owned(s, owner, agent_id)
	if !owned do return {}, domain.domain_error(.Not_Found, "agent not found")
	if project_id != "" && !project_owned(s, owner, project_id) do return {}, domain.domain_error(.Not_Found, "project not found")
	catalog, cat_err := effective_catalog_skills(s, domain.Skill_Install_Scope_Set{
		owner_user_id = owner, agent_id = agent.agent_id, template_id = agent.template_id, project_id = project_id,
	}, context.temp_allocator)
	if cat_err.code != .None do return {}, cat_err
	entries := make([]contracts.Skill_Effective_Entry, len(contracts.AGENT_SCAFFOLD_SKILLS) + len(catalog))
	for b, i in contracts.AGENT_SCAFFOLD_SKILLS {
		entries[i] = contracts.Skill_Effective_Entry{slug = b.slug, source = contracts.SKILL_SOURCE_WIRE[.Builtin], delivered = true}
	}
	copy(entries[len(contracts.AGENT_SCAFFOLD_SKILLS):], catalog)
	return contracts.Skill_Effective{agent_id = agent.agent_id, template_id = agent.template_id, project_id = project_id, skills = entries}, {}
}
