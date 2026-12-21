// Converting a memory skill into a catalog skill
// (docs/plans/skills-catalog-and-usage.md §2.1, §2.6, ticket T9).
//
// POST /api/v1/skills/<mem-slug>/convert copies the memory's sealed title,
// description and body into a new catalog skill (source "memory", source_ref
// the memory id) under a client-chosen slug, creates the installs named in the
// request and archives the memory, all in one unit of work: either every row
// lands or none does. The ciphertext is copied as is; the Hub never decrypts.
//
// Memory targeting ANDs four lists; installs are single-scope rows that OR.
// keep_targeting is accepted only where the two mean the same thing (§2.6):
// all lists empty (one global install), or bridge_ids empty and exactly one of
// agent_ids, project_ids, template_ids non-empty (one install per id). Anything
// else answers 409 targeting_not_convertible, so no client can silently widen
// a skill's reach; the client must name the scopes itself.
//
// Usage history recorded under the memory (skill_kind memory, ref memory_id)
// is left untouched: the archived memory skill keeps its mem-* slug and its
// Usage tab, while the new catalog skill starts its own history.
package skill

import "core:slice"
import "core:strings"
import contracts "odin_test:contracts"
import bootcache "odin_test:hub/bootcache"
import domain "odin_test:hub/domain"
import platform "odin_test:hub/platform"
import iface "odin_test:hub/repository/iface"
import ownership "odin_test:hub/service/ownership"

// Skill_Memory_Archive_Hook archives one memory inside the caller's unit of
// work. The Hub wires it to the content service (its nested unit of work keeps
// the memory's events and card cleanup in the same transaction); the skill
// package cannot import content (content -> agent -> skill).
Skill_Memory_Archive_Hook :: struct {
	ctx:     rawptr,
	archive: proc(ctx: rawptr, auth: contracts.Auth_Context, memory_id: string) -> domain.Domain_Error,
}

Skill_Convert_Input :: struct {
	slug:           string,
	keep_targeting: bool,
	installs:       []Skill_Install_Input,
}

// Skill_Convert_Plan is the §2.6 verdict for one memory's targeting.
Skill_Convert_Plan :: struct {
	automatic: bool,
	reason:    string, // why it is not automatic; "" when it is
	installs:  []Skill_Install_Input, // the equivalent installs when automatic
}

// SKILL_CONVERT_INSTALLS_MAX bounds an explicit install list. A memory lists at
// most a few dozen targets; this keeps one request's work bounded.
SKILL_CONVERT_INSTALLS_MAX :: 64

// skill_convert_plan applies the §2.6 table to a memory's targeting. Pure, so
// each row is tested directly. Installs are temp-allocated.
skill_convert_plan :: proc(m: domain.Memory) -> Skill_Convert_Plan {
	if len(m.bridge_ids) > 0 {
		return {reason = "this memory is limited to specific bridges; catalog installs are not limited to a bridge"}
	}
	dims := 0
	if len(m.agent_ids) > 0 do dims += 1
	if len(m.project_ids) > 0 do dims += 1
	if len(m.template_ids) > 0 do dims += 1
	if dims > 1 {
		return {reason = "this memory targets a combination (for example a project and a template); the catalog cannot express \"A and B\""}
	}
	out := make([dynamic]Skill_Install_Input, 0, len(m.agent_ids) + len(m.project_ids) + len(m.template_ids) + 1, context.temp_allocator)
	add :: proc(out: ^[dynamic]Skill_Install_Input, kind: contracts.Skill_Install_Scope, id: string) {
		append(out, Skill_Install_Input{scope_kind = contracts.SKILL_INSTALL_SCOPE_WIRE[kind], scope_id = id})
	}
	switch {
	case len(m.agent_ids) > 0:    for id in m.agent_ids do add(&out, .Agent, id)
	case len(m.project_ids) > 0:  for id in m.project_ids do add(&out, .Project, string(id))
	case len(m.template_ids) > 0: for id in m.template_ids do add(&out, .Template, id)
	case:                         add(&out, .Global, "")
	}
	return {automatic = true, installs = out[:]}
}

@(private = "file")
install_key :: proc(i: Skill_Install_Input) -> string {
	return strings.concatenate({i.scope_kind, "|", i.scope_id}, context.temp_allocator)
}

// same_install_set reports whether two install lists name the same scopes
// (order and duplicates ignored).
@(private = "file")
same_install_set :: proc(a, b: []Skill_Install_Input) -> bool {
	keys :: proc(list: []Skill_Install_Input) -> []string {
		out := make([dynamic]string, 0, len(list), context.temp_allocator)
		for i in list {
			k := install_key(i)
			if !slice.contains(out[:], k) do append(&out, k)
		}
		slice.sort(out[:])
		return out[:]
	}
	return slice.equal(keys(a), keys(b))
}

// convert_memory_skill is POST /api/v1/skills/<mem-slug>/convert.
convert_memory_skill :: proc(s: ^Skill_Service, auth: contracts.Auth_Context, mem_slug: string, input: Skill_Convert_Input) -> (contracts.Skill_Detail, bool, domain.Domain_Error) {
	if s == nil || s.skills == nil do return {}, false, domain.domain_error(.Internal_Error, "skill repository is not configured")
	if s.uow_factory == nil || s.memory_archive.archive == nil do return {}, false, domain.domain_error(.Internal_Error, "skill conversion is not configured")
	owner, ok, owner_err := owner_for_convert(auth)
	if !ok do return {}, false, owner_err

	// Only memory skills convert: built-ins are read-only and catalog skills
	// are already in the catalog.
	if _, builtin := contracts.agent_scaffold_skill(mem_slug); builtin {
		return {}, false, domain.skill_error(.Forbidden, domain.SKILL_ERROR_READ_ONLY, "built-in skills ship with Heimdall and cannot be converted")
	}
	if !strings.has_prefix(mem_slug, domain.SKILL_MEMORY_SLUG_PREFIX) {
		return {}, false, domain.skill_error(.Forbidden, domain.SKILL_ERROR_READ_ONLY, "only memory skills can be converted to catalog skills")
	}
	memory, found, find_err := find_memory_skill(s, owner, mem_slug)
	if find_err.code != .None do return {}, false, find_err
	if !found do return {}, false, domain.domain_error(.Not_Found, "skill not found")
	if memory.status != "active" {
		return {}, false, domain.domain_error(.Conflict, "only an active memory skill can be converted")
	}

	if slug_err := validate_slug(input.slug); slug_err.code != .None do return {}, false, slug_err
	installs := input.installs
	plan := skill_convert_plan(memory)
	if input.keep_targeting {
		if !plan.automatic {
			return {}, false, domain.skill_error(.Conflict, domain.SKILL_ERROR_TARGETING_NOT_CONVERTIBLE, plan.reason)
		}
		// The request always carries the explicit list (§2.6); with
		// keep_targeting it must be exactly the memory's targeting.
		if len(installs) > 0 && !same_install_set(installs, plan.installs) {
			return {}, false, domain.domain_error(.Validation_Failed, "installs must match the memory's targeting when keep_targeting is set")
		}
		installs = plan.installs
	}
	if len(installs) == 0 do return {}, false, domain.domain_error(.Validation_Failed, "choose at least one scope to install the skill at")
	if len(installs) > SKILL_CONVERT_INSTALLS_MAX do return {}, false, domain.domain_error(.Validation_Failed, "too many installs in one conversion")
	for i in installs {
		if i.slug != "" && i.slug != input.slug do return {}, false, domain.domain_error(.Validation_Failed, "install slug must match the new skill's slug")
		if target_err := validate_install_target(s, owner, i.scope_kind, i.scope_id); target_err.code != .None do return {}, false, target_err
		// A new skill has only revision 1.
		if i.pinned_revision < 0 || i.pinned_revision > 1 do return {}, false, domain.domain_error(.Validation_Failed, "pinned_revision must be 0 or 1 on a new skill")
	}
	if text_err := validate_revision_text(s, owner, memory.title, memory.description, memory.body, ""); text_err.code != .None {
		return {}, false, text_err
	}

	now := platform.clock_now(s.clock)
	skill_id := platform.generate_id(s.ids, "skl_")
	rev := domain.Skill_Revision{
		skill_id = skill_id, revision = 1,
		title = memory.title, description = memory.description, body = memory.body,
		created_at = now,
	}
	rev.blob_hash = catalog_blob_hash(skill_id, input.slug, rev)
	row := domain.Skill{
		skill_id = skill_id, owner_user_id = owner, slug = input.slug,
		source = contracts.SKILL_SOURCE_WIRE[.Memory], source_ref = memory.memory_id,
		title = memory.title, description = memory.description, current_revision = 1,
		status = contracts.SKILL_STATUS_WIRE[.Active], created_at = now, updated_at = now,
	}

	uow, begun, begin_err := iface.unit_of_work_begin(s.uow_factory)
	if !begun do return {}, false, begin_err
	defer if uow.ctx != nil do iface.unit_of_work_rollback(&uow)

	// Re-read the memory inside the transaction: a concurrent archive or edit
	// between the checks above and here must not be converted.
	current, still, get_err := iface.content_get_memory(s.content, memory.memory_id)
	if !still do return {}, false, get_err
	if current.owner_user_id != owner || current.type != .Skill || current.status != "active" ||
	   current.title != memory.title || current.description != memory.description || current.body != memory.body {
		return {}, false, domain.domain_error(.Conflict, "the memory changed; reload and retry")
	}
	saved, created, create_err := iface.skill_create(s.skills, row, rev, contracts.SKILL_CATALOG_PER_OWNER_MAX)
	if !created do return {}, false, create_err
	wires := make([dynamic]contracts.Skill_Install, 0, len(installs))
	for i in installs {
		inst, _, inst_err := iface.skill_install_upsert(s.skills, domain.Skill_Install{
			install_id = platform.generate_id(s.ids, "ski_"), owner_user_id = owner, skill_id = skill_id,
			scope_kind = i.scope_kind, scope_id = i.scope_id, enabled = i.enabled if i.has_enabled else true,
			pinned_revision = i.pinned_revision, created_at = now, updated_at = now,
		})
		if inst_err.code != .None do return {}, false, inst_err
		append(&wires, install_wire(inst))
	}
	if archive_err := s.memory_archive.archive(s.memory_archive.ctx, auth, memory.memory_id); archive_err.code != .None {
		return {}, false, archive_err
	}
	committed, commit_err := iface.unit_of_work_commit(&uow)
	uow.ctx = nil
	if !committed do return {}, false, commit_err

	// The repository bumped the epoch inside the transaction; bump again now
	// that the rows are visible, so no manifest is cached from a pre-commit read.
	bootcache.bump_content_epoch()
	notify_skill_sync_skill(s, owner, skill_id)
	detail := catalog_detail(saved, rev)
	detail.installs = wires[:]
	return detail, true, {}
}

@(private = "file")
owner_for_convert :: proc(auth: contracts.Auth_Context) -> (domain.User_ID, bool, domain.Domain_Error) {
	owner, ok, err := ownership.owner_from_auth(auth)
	if !ok do return "", false, err
	// Agents cannot create or install catalog skills (REQ-SKILL-9).
	if auth.kind == .Instance_Token do return "", false, domain.domain_error(.Forbidden, "agents cannot convert skills")
	return owner, true, {}
}

// find_memory_skill resolves a mem-* slug to the owner's skill memory.
@(private = "file")
find_memory_skill :: proc(s: ^Skill_Service, owner: domain.User_ID, mem_slug: string) -> (domain.Memory, bool, domain.Domain_Error) {
	memories, err := memory_skills(s, owner)
	if err.code != .None do return {}, false, err
	for m in memories {
		if domain.skill_memory_slug(m.memory_id, context.temp_allocator) == mem_slug do return m, true, {}
	}
	return {}, false, {}
}
