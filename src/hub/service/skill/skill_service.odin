// Skill catalog service (docs/plans/skills-catalog-and-usage.md §2, §3.2).
//
// Owners create, edit, archive and restore catalog skills; built-in skills
// (compiled into the binaries) and memory-backed skills (approved `skill`
// memories) appear in the same list read-only. A slug is unique per owner
// across every source. Title, description, body and files must be whole vault
// envelopes unless the owner has no vault enrolled (the bridge's vaultless
// mode). Every text change appends an immutable revision whose blob_hash is
// the hash of the Catalog_Skill_Blob the Hub will serve for it (§4.1).
package skill

import "core:encoding/json"
import "core:fmt"
import "core:slice"
import "core:strings"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import platform "odin_test:hub/platform"
import iface "odin_test:hub/repository/iface"
import ownership "odin_test:hub/service/ownership"
import project_service "odin_test:hub/service/project"
import vault "odin_test:lib/vault"

Skill_Service :: struct {
	skills:          ^iface.Skill_Repository,
	// Memory-backed skills for the merged list and detail (read-only).
	content:         ^iface.Content_Repository,
	// Decides the vaultless exemption from the sealing rule. nil = every owner
	// is treated as enrolled (sealing enforced): the safe default.
	vault_directory: ^iface.Vault_Directory_Repository,
	clock:           ^platform.Clock,
	ids:             ^platform.ID_Generator,
	// Install target ownership checks (skill_installs.odin). nil = no agent or
	// project target can be verified, so such installs answer Not_Found.
	agents:          ^iface.Agent_Repository,
	projects:        ^iface.Project_Repository,
	// Usage reads (skill_usage_query.odin): list stats, detail deliveries and
	// the usage routes. nil = no usage data (stats stay zero).
	usage:           ^iface.Skill_Usage_Repository,
	// Live sync (skill_sync.odin): running instances are read from agents, the
	// frame goes through the same sink as wake_agent, and bridges gates it on
	// the catalog_skill_v1 feature. A sink without a sender disables live sync.
	bridges:             ^iface.Bridge_Repository,
	bridge_command_sink: project_service.Bridge_Command_Sink,
	// Memory conversion (skill_convert.odin): one unit of work spans the new
	// skill, its installs and the memory archive. nil/empty = conversion off.
	uow_factory:    ^iface.Unit_Of_Work_Factory,
	memory_archive: Skill_Memory_Archive_Hook,
}

new_skill_service :: proc(
	skills: ^iface.Skill_Repository,
	content: ^iface.Content_Repository,
	vault_directory: ^iface.Vault_Directory_Repository,
	clock: ^platform.Clock = nil,
	ids: ^platform.ID_Generator = nil,
) -> Skill_Service {
	return Skill_Service{skills = skills, content = content, vault_directory = vault_directory, clock = clock, ids = ids}
}

// Skill_Write_Input is a create or edit request. has_* records key presence:
// on edit an absent field keeps the current revision's value.
Skill_Write_Input :: struct {
	slug:                  string,
	source:                string,
	title:                 string,
	description:           string,
	body:                  string,
	files:                 string,
	has_title:             bool,
	has_description:       bool,
	has_body:              bool,
	has_files:             bool,
	expected_revision:     i64,
	has_expected_revision: bool,
}

Skill_List_Input :: struct {
	source:    string, // "" or a Skill_Source wire name
	status:    string, // "" or a Skill_Status wire name
	installed: bool,
	query:     string, // slug substring (text is sealed)
	cursor:    string, // keyset: slugs strictly after this one
	limit:     int,
}

Skill_List_Page :: struct {
	rows:        []contracts.Skill_Summary,
	next_cursor: string,
	has_more:    bool,
}

SKILL_LIST_DEFAULT_LIMIT :: 100
SKILL_LIST_MAX_LIMIT :: 500

// ── Validation ──────────────────────────────────────────────────────────────

// skill_slug_reserved reports names a catalog skill may not take: every
// built-in slug and the memory-skill prefix.
skill_slug_reserved :: proc(slug: string) -> bool {
	if strings.has_prefix(slug, domain.SKILL_MEMORY_SLUG_PREFIX) do return true
	_, builtin := contracts.agent_scaffold_skill(slug)
	return builtin
}

validate_slug :: proc(slug: string) -> domain.Domain_Error {
	if !contracts.skill_slug_valid(slug) {
		return domain.skill_error(.Validation_Failed, domain.SKILL_ERROR_SLUG_INVALID, "skill name must be 1-64 characters of a-z, 0-9 and '-'")
	}
	if skill_slug_reserved(slug) {
		return domain.skill_error(.Conflict, domain.SKILL_ERROR_SLUG_TAKEN, "this skill name is reserved")
	}
	return {}
}

// owner_requires_sealing reports whether text must arrive sealed. Only an owner
// with no vault directory is exempt; a repository error fails closed.
owner_requires_sealing :: proc(s: ^Skill_Service, owner: domain.User_ID) -> bool {
	if s.vault_directory == nil do return true
	_, found, err := iface.vault_get_directory(s.vault_directory, string(owner))
	if err.code != .None && err.code != .Not_Found do return true
	return found
}

// sealed_field_ok: an empty value is allowed; anything else must be exactly
// one well-formed vault envelope (the agent memory-proposal check).
sealed_field_ok :: proc(value: string) -> bool {
	if value == "" do return true
	_, _, _, parsed := vault.envelope_parse(value, context.temp_allocator)
	return parsed == .Ok
}

validate_revision_text :: proc(s: ^Skill_Service, owner: domain.User_ID, title, description, body, files: string) -> domain.Domain_Error {
	if strings.trim_space(body) == "" do return domain.domain_error(.Validation_Failed, "skill body is required")
	if len(title) + len(description) + len(body) + len(files) > contracts.SKILL_SEALED_REVISION_MAX_BYTES {
		return domain.skill_error(.Validation_Failed, domain.SKILL_ERROR_TOO_LARGE, fmt.tprintf("a skill revision may hold at most %d bytes", contracts.SKILL_SEALED_REVISION_MAX_BYTES))
	}
	if owner_requires_sealing(s, owner) {
		for value in ([]string{title, description, body, files}) {
			if !sealed_field_ok(value) {
				return domain.skill_error(.Validation_Failed, domain.SKILL_ERROR_NOT_SEALED, "skill title, description, body and files must be vault-sealed")
			}
		}
	}
	return {}
}

// ── Blob rendering ──────────────────────────────────────────────────────────

// render_catalog_blob is the exact payload the Hub serves for a revision
// (§4.1). It is a pure function of the skill id, slug and revision row, so the
// hash stored at write time always matches a later render.
render_catalog_blob :: proc(skill_id, slug: string, rev: domain.Skill_Revision, allocator := context.allocator) -> string {
	blob := contracts.Catalog_Skill_Blob{
		format      = contracts.CATALOG_SKILL_FORMAT,
		skill_id    = skill_id,
		revision    = rev.revision,
		name        = slug,
		title       = rev.title,
		description = rev.description,
		body        = rev.body,
		files       = rev.files,
	}
	encoded, err := json.marshal(blob, allocator = allocator)
	if err != nil do return ""
	return string(encoded)
}

catalog_blob_hash :: proc(skill_id, slug: string, rev: domain.Skill_Revision, allocator := context.allocator) -> string {
	return contracts.agent_scaffold_hash(render_catalog_blob(skill_id, slug, rev, context.temp_allocator), allocator)
}

// catalog_blob_by_hash serves a catalog blob from the database (§4.1): the
// owner's revision with this blob_hash is rendered again and returned only
// when the render hashes to the requested hash. Catalog blobs never enter the
// fragment cache. The body is allocated with allocator.
catalog_blob_by_hash :: proc(s: ^Skill_Service, owner: domain.User_ID, hash: string, allocator := context.allocator) -> (string, bool) {
	if s == nil || s.skills == nil || owner == "" || !strings.has_prefix(hash, "sha256:") do return "", false
	// The row is scratch: only the rendered body (on allocator) outlives this call.
	context.allocator = context.temp_allocator
	slug, rev, found, _ := iface.skill_revision_by_blob_hash(s.skills, owner, hash)
	if !found do return "", false
	body := render_catalog_blob(rev.skill_id, slug, rev, allocator)
	if body == "" do return "", false
	if contracts.agent_scaffold_hash(body, context.temp_allocator) != hash {
		delete(body, allocator)
		return "", false
	}
	return body, true
}

// ── Commands ────────────────────────────────────────────────────────────────

@(private = "file")
owner_for_write :: proc(auth: contracts.Auth_Context) -> (domain.User_ID, bool, domain.Domain_Error) {
	owner, ok, err := ownership.owner_from_auth(auth)
	if !ok do return "", false, err
	// Agents cannot author catalog skills (REQ-SKILL-9); they propose memories.
	if auth.kind == .Instance_Token do return "", false, domain.domain_error(.Forbidden, "agents cannot create or edit catalog skills; propose a skill memory instead")
	return owner, true, {}
}

create_skill :: proc(s: ^Skill_Service, auth: contracts.Auth_Context, input: Skill_Write_Input) -> (contracts.Skill_Detail, bool, domain.Domain_Error) {
	if s == nil || s.skills == nil do return {}, false, domain.domain_error(.Internal_Error, "skill repository is not configured")
	owner, ok, err := owner_for_write(auth)
	if !ok do return {}, false, err
	if slug_err := validate_slug(input.slug); slug_err.code != .None do return {}, false, slug_err
	source := input.source if input.source != "" else contracts.SKILL_SOURCE_WIRE[.User]
	// "memory" is set only by conversion (T9); built-in is never a catalog row.
	if source != contracts.SKILL_SOURCE_WIRE[.User] && source != contracts.SKILL_SOURCE_WIRE[.Imported] {
		return {}, false, domain.domain_error(.Validation_Failed, "skill source must be user or imported")
	}
	if text_err := validate_revision_text(s, owner, input.title, input.description, input.body, input.files); text_err.code != .None {
		return {}, false, text_err
	}
	now := platform.clock_now(s.clock)
	skill_id := platform.generate_id(s.ids, "skl_")
	rev := domain.Skill_Revision{
		skill_id = skill_id, revision = 1,
		title = input.title, description = input.description, body = input.body, files = input.files,
		created_at = now,
	}
	rev.blob_hash = catalog_blob_hash(skill_id, input.slug, rev)
	row := domain.Skill{
		skill_id = skill_id, owner_user_id = owner, slug = input.slug, source = source,
		title = input.title, description = input.description, current_revision = 1,
		status = contracts.SKILL_STATUS_WIRE[.Active], created_at = now, updated_at = now,
	}
	saved, created, create_err := iface.skill_create(s.skills, row, rev, contracts.SKILL_CATALOG_PER_OWNER_MAX)
	if !created do return {}, false, create_err
	return catalog_detail(saved, rev), true, {}
}

update_skill :: proc(s: ^Skill_Service, auth: contracts.Auth_Context, slug: string, input: Skill_Write_Input) -> (contracts.Skill_Detail, bool, domain.Domain_Error) {
	if s == nil || s.skills == nil do return {}, false, domain.domain_error(.Internal_Error, "skill repository is not configured")
	owner, ok, err := owner_for_write(auth)
	if !ok do return {}, false, err
	current, cur_rev, found, get_err := writable_catalog_skill(s, owner, slug)
	if !found do return {}, false, get_err
	if !input.has_expected_revision do return {}, false, domain.domain_error(.Validation_Failed, "expected_revision is required")
	if input.expected_revision != current.current_revision {
		return {}, false, domain.skill_error(.Conflict, domain.SKILL_ERROR_REVISION_CONFLICT, fmt.tprintf("the skill is at revision %d; reload and retry", current.current_revision))
	}
	next := cur_rev
	if input.has_title do next.title = input.title
	if input.has_description do next.description = input.description
	if input.has_body do next.body = input.body
	if input.has_files do next.files = input.files
	if next.title == cur_rev.title && next.description == cur_rev.description && next.body == cur_rev.body && next.files == cur_rev.files {
		// Nothing changed: no new revision, nothing for bridges to refetch.
		return catalog_detail(current, cur_rev), true, {}
	}
	if text_err := validate_revision_text(s, owner, next.title, next.description, next.body, next.files); text_err.code != .None {
		return {}, false, text_err
	}
	now := platform.clock_now(s.clock)
	next.revision = current.current_revision + 1
	next.created_at = now
	next.blob_hash = catalog_blob_hash(current.skill_id, current.slug, next)
	saved, updated, upd_err := iface.skill_add_revision(s.skills, domain.Skill_Revision_Write{
		owner_user_id = owner, skill_id = current.skill_id, expected_revision = input.expected_revision,
		revision = next, updated_at = now,
	})
	if !updated do return {}, false, upd_err
	notify_skill_sync_skill(s, owner, current.skill_id)
	return catalog_detail(saved, next), true, {}
}

set_skill_status :: proc(s: ^Skill_Service, auth: contracts.Auth_Context, slug: string, status: contracts.Skill_Status) -> (contracts.Skill_Detail, bool, domain.Domain_Error) {
	if s == nil || s.skills == nil do return {}, false, domain.domain_error(.Internal_Error, "skill repository is not configured")
	owner, ok, err := owner_for_write(auth)
	if !ok do return {}, false, err
	current, cur_rev, found, get_err := writable_catalog_skill(s, owner, slug)
	if !found do return {}, false, get_err
	wire := contracts.SKILL_STATUS_WIRE[status]
	if current.status == wire do return catalog_detail(current, cur_rev), true, {}
	saved, updated, upd_err := iface.skill_set_status(s.skills, owner, current.skill_id, wire, platform.clock_now(s.clock))
	if !updated do return {}, false, upd_err
	notify_skill_sync_skill(s, owner, current.skill_id)
	return catalog_detail(saved, cur_rev), true, {}
}

archive_skill :: proc(s: ^Skill_Service, auth: contracts.Auth_Context, slug: string) -> (contracts.Skill_Detail, bool, domain.Domain_Error) {
	return set_skill_status(s, auth, slug, .Archived)
}

restore_skill :: proc(s: ^Skill_Service, auth: contracts.Auth_Context, slug: string) -> (contracts.Skill_Detail, bool, domain.Domain_Error) {
	return set_skill_status(s, auth, slug, .Active)
}

// writable_catalog_skill resolves slug to the owner's catalog skill and its
// current revision; built-in and memory skills answer skill_read_only.
@(private = "file")
writable_catalog_skill :: proc(s: ^Skill_Service, owner: domain.User_ID, slug: string) -> (domain.Skill, domain.Skill_Revision, bool, domain.Domain_Error) {
	if _, builtin := contracts.agent_scaffold_skill(slug); builtin {
		return {}, {}, false, domain.skill_error(.Forbidden, domain.SKILL_ERROR_READ_ONLY, "built-in skills ship with Heimdall and cannot be changed")
	}
	if strings.has_prefix(slug, domain.SKILL_MEMORY_SLUG_PREFIX) {
		return {}, {}, false, domain.skill_error(.Forbidden, domain.SKILL_ERROR_READ_ONLY, "memory skills are managed on the Memory page")
	}
	current, found, err := iface.skill_get_by_slug(s.skills, owner, slug)
	if !found do return {}, {}, false, err
	rev, rev_found, rev_err := iface.skill_get_revision(s.skills, owner, current.skill_id, current.current_revision)
	if !rev_found do return {}, {}, false, rev_err
	return current, rev, true, {}
}

// ── Queries ─────────────────────────────────────────────────────────────────

catalog_detail :: proc(row: domain.Skill, rev: domain.Skill_Revision) -> contracts.Skill_Detail {
	return contracts.Skill_Detail{
		slug = row.slug, skill_id = row.skill_id, source = row.source, source_ref = row.source_ref,
		status = row.status, title = rev.title, description = rev.description, body = rev.body,
		files = rev.files, revision = rev.revision, current_revision = row.current_revision,
		blob_hash = rev.blob_hash, installs = {}, created_at = row.created_at, updated_at = row.updated_at,
	}
}

@(private = "file")
builtin_detail :: proc(slug, content: string) -> contracts.Skill_Detail {
	return contracts.Skill_Detail{
		slug = slug, content = content, source = contracts.SKILL_SOURCE_WIRE[.Builtin],
		status = contracts.SKILL_STATUS_WIRE[.Active], installs = {},
	}
}

@(private = "file")
memory_skill_status :: proc(m: domain.Memory) -> (string, bool) {
	switch m.status {
	case "active":   return contracts.SKILL_STATUS_WIRE[.Active], true
	case "archived": return contracts.SKILL_STATUS_WIRE[.Archived], true
	}
	return "", false // pending proposals and other states are not skills yet
}

// memory_skills lists the owner's active and archived skill memories
// (temp-allocated).
memory_skills :: proc(s: ^Skill_Service, owner: domain.User_ID) -> ([]domain.Memory, domain.Domain_Error) {
	if s.content == nil do return nil, {}
	memories, err := iface.content_list_memories(s.content, owner)
	if err.code != .None do return nil, err
	out := make([dynamic]domain.Memory, 0, len(memories), context.temp_allocator)
	for m in memories {
		if m.type != .Skill do continue
		if _, ok := memory_skill_status(m); ok do append(&out, m)
	}
	return out[:], {}
}

@(private = "file")
memory_detail :: proc(m: domain.Memory, slug: string) -> contracts.Skill_Detail {
	status, _ := memory_skill_status(m)
	return contracts.Skill_Detail{
		slug = slug, source = contracts.SKILL_SOURCE_WIRE[.Memory], source_ref = m.memory_id,
		status = status, title = m.title, description = m.description, body = m.body,
		installs = {}, created_at = m.created_at, updated_at = m.updated_at,
	}
}

// get_skill returns any source's detail. revision > 0 selects an older
// catalog revision's sealed text; 0 means current.
get_skill :: proc(s: ^Skill_Service, auth: contracts.Auth_Context, slug: string, revision: i64 = 0) -> (contracts.Skill_Detail, bool, domain.Domain_Error) {
	if s == nil || s.skills == nil do return {}, false, domain.domain_error(.Internal_Error, "skill repository is not configured")
	owner, ok, err := ownership.owner_from_auth(auth)
	if !ok do return {}, false, err
	if content, builtin := contracts.agent_scaffold_skill(slug); builtin {
		if revision > 0 do return {}, false, domain.domain_error(.Not_Found, "built-in skills have no revisions")
		detail := builtin_detail(slug, content)
		deliveries, del_err := bridge_deliveries_for(s, owner, contracts.SKILL_KIND_WIRE[.Builtin], slug)
		if del_err.code != .None do return {}, false, del_err
		detail.deliveries = deliveries
		return detail, true, {}
	}
	if strings.has_prefix(slug, domain.SKILL_MEMORY_SLUG_PREFIX) {
		if revision > 0 do return {}, false, domain.domain_error(.Not_Found, "memory skills have no revisions")
		memories, list_err := memory_skills(s, owner)
		if list_err.code != .None do return {}, false, list_err
		for m in memories {
			if domain.skill_memory_slug(m.memory_id, context.temp_allocator) != slug do continue
			detail := memory_detail(m, slug)
			deliveries, del_err := bridge_deliveries_for(s, owner, contracts.SKILL_KIND_WIRE[.Memory], m.memory_id)
			if del_err.code != .None do return {}, false, del_err
			detail.deliveries = deliveries
			return detail, true, {}
		}
		return {}, false, domain.domain_error(.Not_Found, "skill not found")
	}
	row, found, get_err := iface.skill_get_by_slug(s.skills, owner, slug)
	if !found do return {}, false, get_err
	want := revision if revision > 0 else row.current_revision
	rev, rev_found, rev_err := iface.skill_get_revision(s.skills, owner, row.skill_id, want)
	if !rev_found do return {}, false, rev_err
	detail := catalog_detail(row, rev)
	installs, inst_err := skill_installs_for(s, owner, row.skill_id)
	if inst_err.code != .None do return {}, false, inst_err
	detail.installs = installs
	deliveries, del_err := bridge_deliveries_for(s, owner, contracts.SKILL_KIND_WIRE[.Catalog], row.skill_id)
	if del_err.code != .None do return {}, false, del_err
	detail.deliveries = deliveries
	return detail, true, {}
}

list_skill_revisions :: proc(s: ^Skill_Service, auth: contracts.Auth_Context, slug: string) -> ([]contracts.Skill_Revision_Summary, domain.Domain_Error) {
	if s == nil || s.skills == nil do return nil, domain.domain_error(.Internal_Error, "skill repository is not configured")
	owner, ok, err := ownership.owner_from_auth(auth)
	if !ok do return nil, err
	if _, builtin := contracts.agent_scaffold_skill(slug); builtin || strings.has_prefix(slug, domain.SKILL_MEMORY_SLUG_PREFIX) {
		return nil, domain.skill_error(.Not_Found, domain.SKILL_ERROR_READ_ONLY, "only catalog skills have revisions")
	}
	row, found, get_err := iface.skill_get_by_slug(s.skills, owner, slug)
	if !found do return nil, get_err
	revs, list_err := iface.skill_list_revisions(s.skills, owner, row.skill_id)
	if list_err.code != .None do return nil, list_err
	out := make([]contracts.Skill_Revision_Summary, len(revs))
	for r, i in revs do out[i] = contracts.Skill_Revision_Summary{revision = r.revision, blob_hash = r.blob_hash, created_at = r.created_at}
	return out, {}
}

// list_skills merges built-in, memory and catalog skills, sorted by slug, with
// keyset paging on the slug. The merged set is bounded (18 built-ins, the
// owner's skill memories, at most 500 catalog skills), so it is built in memory.
list_skills :: proc(s: ^Skill_Service, auth: contracts.Auth_Context, input: Skill_List_Input) -> (Skill_List_Page, domain.Domain_Error) {
	if s == nil || s.skills == nil do return {}, domain.domain_error(.Internal_Error, "skill repository is not configured")
	owner, ok, err := ownership.owner_from_auth(auth)
	if !ok do return {}, err
	source_filter: Maybe(contracts.Skill_Source)
	if input.source != "" {
		src, valid := contracts.skill_source_parse(input.source)
		if !valid do return {}, domain.domain_error(.Validation_Failed, "unknown skill source")
		source_filter = src
	}
	if input.status != "" {
		if _, valid := contracts.skill_status_parse(input.status); !valid do return {}, domain.domain_error(.Validation_Failed, "unknown skill status")
	}
	wants :: proc(filter: Maybe(contracts.Skill_Source), src: contracts.Skill_Source) -> bool {
		want, set := filter.?
		return !set || want == src
	}
	rows := make([dynamic]contracts.Skill_Summary, context.temp_allocator)
	active := contracts.SKILL_STATUS_WIRE[.Active]

	// Built-ins are always active and always delivered (REQ-SKILL-8).
	if wants(source_filter, .Builtin) && (input.status == "" || input.status == active) {
		for b in contracts.AGENT_SCAFFOLD_SKILLS {
			append(&rows, contracts.Skill_Summary{slug = b.slug, source = contracts.SKILL_SOURCE_WIRE[.Builtin], status = active})
		}
	}
	if wants(source_filter, .Memory) {
		memories, mem_err := memory_skills(s, owner)
		if mem_err.code != .None do return {}, mem_err
		for m in memories {
			status, _ := memory_skill_status(m)
			if input.status != "" && status != input.status do continue
			// "Installed" for a memory skill means its approval delivers it.
			if input.installed && status != active do continue
			append(&rows, contracts.Skill_Summary{
				slug = domain.skill_memory_slug(m.memory_id, context.temp_allocator), source = contracts.SKILL_SOURCE_WIRE[.Memory],
				source_ref = m.memory_id, status = status, title = m.title, description = m.description,
			})
		}
	}
	// Catalog rows: source "memory" here means a converted memory skill.
	catalog_source := ""
	include_catalog := true
	if src, set := source_filter.?; set {
		// No catalog row is built-in.
		include_catalog = src != .Builtin
		catalog_source = contracts.SKILL_SOURCE_WIRE[src]
	}
	if include_catalog {
		catalog, list_err := iface.skill_list(s.skills, domain.Skill_Filter{owner_user_id = owner, status = input.status, source = catalog_source})
		if list_err.code != .None do return {}, list_err
		for c in catalog {
			if input.installed && (c.status != active || c.installs_enabled == 0) do continue
			append(&rows, contracts.Skill_Summary{
				slug = c.slug, skill_id = c.skill_id, source = c.source, source_ref = c.source_ref,
				status = c.status, title = c.title, description = c.description, revision = c.current_revision,
				installs_total = c.installs_total, installs_enabled = c.installs_enabled,
			})
		}
	}

	slice.sort_by(rows[:], proc(a, b: contracts.Skill_Summary) -> bool { return a.slug < b.slug })
	if stats_err := fill_usage_stats(s, owner, rows[:]); stats_err.code != .None do return {}, stats_err
	query := strings.to_lower(strings.trim_space(input.query), context.temp_allocator)
	limit := input.limit
	if limit <= 0 do limit = SKILL_LIST_DEFAULT_LIMIT
	if limit > SKILL_LIST_MAX_LIMIT do limit = SKILL_LIST_MAX_LIMIT
	page := make([dynamic]contracts.Skill_Summary, 0, limit)
	has_more := false
	for r in rows {
		if input.cursor != "" && r.slug <= input.cursor do continue
		if query != "" && !strings.contains(r.slug, query) do continue
		if len(page) == limit { has_more = true; break }
		append(&page, r)
	}
	next := ""
	if has_more do next = page[len(page) - 1].slug
	return Skill_List_Page{rows = page[:], next_cursor = next, has_more = has_more}, {}
}
