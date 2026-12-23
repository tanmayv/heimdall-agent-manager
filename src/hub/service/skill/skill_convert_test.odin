package skill

import "core:strings"
import "core:testing"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import platform "odin_test:hub/platform"
import iface "odin_test:hub/repository/iface"
import sqlite "odin_test:hub/repository/sqlite"

// Memory conversion (plan §2.6, ticket T9): every row of the targeting table,
// atomicity of the unit of work, and rejection of read-only sources.

@(private = "file")
Convert_Vault :: struct {
	enrolled: string,
}

@(private = "file")
convert_vault_get_directory :: proc(ctx: rawptr, user_id: string) -> (domain.Vault_Directory, bool, domain.Domain_Error) {
	f := (^Convert_Vault)(ctx)
	if user_id == f.enrolled do return domain.Vault_Directory{user_id = user_id, current_epoch = 1}, true, {}
	return {}, false, {}
}

@(private = "file")
Convert_Fixture :: struct {
	conn:         sqlite.Conn,
	skills_impl:  sqlite.Skill_Repo_SQLite,
	content_impl: sqlite.Content_Repo_SQLite,
	repos:        iface.Repositories,
	uow_impl:     sqlite.SQLite_Unit_Of_Work_Factory,
	uow:          iface.Unit_Of_Work_Factory,
	fake_vault:   Convert_Vault,
	vault_repo:   iface.Vault_Directory_Repository,
	clock:        platform.Clock,
	ids:          platform.ID_Generator,
	svc:          Skill_Service,
	// The archive hook fails when set, after the skill and installs were written.
	fail_archive: bool,
	archived:     int,
}

// convert_test_archive stands in for the content service: it archives the
// memory through the same connection, inside the conversion's transaction.
@(private = "file")
convert_test_archive :: proc(ctx: rawptr, auth: contracts.Auth_Context, memory_id: string) -> domain.Domain_Error {
	f := (^Convert_Fixture)(ctx)
	m, found, err := iface.content_get_memory(&f.repos.content, memory_id)
	if !found do return err
	if f.fail_archive do return domain.domain_error(.Internal_Error, "archive failed")
	m.archived_from = m.status
	m.status = "archived"
	_, saved, save_err := iface.content_save_memory(&f.repos.content, m)
	if !saved do return save_err
	f.archived += 1
	return {}
}

@(private = "file")
convert_setup :: proc(t: ^testing.T) -> ^Convert_Fixture {
	f := new(Convert_Fixture)
	conn, open_ok, _ := sqlite.open(":memory:")
	testing.expect(t, open_ok, "sqlite open")
	f.conn = conn
	mig_ok, _ := sqlite.run_migrations(&f.conn)
	testing.expect(t, mig_ok, "migrations")
	f.repos.skills = sqlite.new_skill_repository(&f.skills_impl, &f.conn)
	f.repos.content = sqlite.new_content_repository(&f.content_impl, &f.conn)
	f.uow = sqlite.new_unit_of_work_factory(&f.uow_impl, &f.conn, &f.repos)
	f.fake_vault = Convert_Vault{enrolled = "owner_sealed"}
	f.vault_repo = iface.Vault_Directory_Repository{ctx = rawptr(&f.fake_vault), get_directory = convert_vault_get_directory}
	f.clock = platform.real_clock()
	f.ids = platform.real_id_generator()
	f.svc = new_skill_service(&f.repos.skills, &f.repos.content, &f.vault_repo, &f.clock, &f.ids)
	f.svc.uow_factory = &f.uow
	f.svc.memory_archive = Skill_Memory_Archive_Hook{ctx = rawptr(f), archive = convert_test_archive}
	return f
}

@(private = "file")
convert_teardown :: proc(f: ^Convert_Fixture) {
	sqlite.close(&f.conn)
	free(f)
}

@(private = "file")
owner_auth :: proc(id: string) -> contracts.Auth_Context {
	return contracts.Auth_Context{kind = .Session, user_id = id}
}

@(private = "file")
save_skill_memory :: proc(t: ^testing.T, f: ^Convert_Fixture, m: domain.Memory) {
	m := m
	now := platform.clock_now(&f.clock)
	if m.owner_user_id == "" do m.owner_user_id = "owner_plain"
	if m.status == "" do m.status = "active"
	if m.title == "" do m.title = "Release checklist"
	if m.description == "" do m.description = "Use before a release"
	if m.body == "" do m.body = "# Steps"
	m.type = .Skill
	m.created_at, m.updated_at = now, now
	_, saved, err := iface.content_save_memory(&f.repos.content, m)
	testing.expectf(t, saved, "memory %s saved: %v", m.memory_id, err)
}

@(private = "file")
memory_status :: proc(f: ^Convert_Fixture, memory_id: string) -> string {
	m, _, _ := iface.content_get_memory(&f.repos.content, memory_id)
	return m.status
}

@(private = "file")
expect_detail :: proc(t: ^testing.T, err: domain.Domain_Error, code: domain.Error_Code, detail: string, loc := #caller_location) {
	testing.expect_value(t, err.code, code, loc = loc)
	testing.expectf(t, strings.contains(err.details_json, detail), "details %q should carry %q", err.details_json, detail, loc = loc)
}

@(private = "file")
global_install :: proc() -> []Skill_Install_Input {
	out := make([]Skill_Install_Input, 1, context.temp_allocator)
	out[0] = Skill_Install_Input{scope_kind = "global"}
	return out
}

// §2.6 table, row by row, on the pure planner (agent and project ids need no
// ownership check here; the end-to-end tests below cover installs).
@(test)
test_skill_convert_plan_covers_every_targeting_row :: proc(t: ^testing.T) {
	// Row 1: all four lists empty -> one global install.
	p := skill_convert_plan(domain.Memory{})
	testing.expect(t, p.automatic, "empty targeting is automatic")
	testing.expect_value(t, len(p.installs), 1)
	testing.expect_value(t, p.installs[0].scope_kind, "global")
	testing.expect_value(t, p.installs[0].scope_id, "")

	// Row 2: bridge_ids empty and exactly one other list -> one install per id.
	p = skill_convert_plan(domain.Memory{agent_ids = {"agt_a", "agt_b"}})
	testing.expect(t, p.automatic, "agents only is automatic")
	testing.expect_value(t, len(p.installs), 2)
	testing.expect(t, p.installs[0].scope_kind == "agent" && p.installs[0].scope_id == "agt_a", "agent install a")
	testing.expect(t, p.installs[1].scope_kind == "agent" && p.installs[1].scope_id == "agt_b", "agent install b")
	p = skill_convert_plan(domain.Memory{project_ids = {"prj_a"}})
	testing.expect(t, p.automatic && len(p.installs) == 1 && p.installs[0].scope_kind == "project" && p.installs[0].scope_id == "prj_a", "project only")
	p = skill_convert_plan(domain.Memory{template_ids = {"tmpl_worker", "tmpl_reviewer"}})
	testing.expect(t, p.automatic && len(p.installs) == 2 && p.installs[0].scope_kind == "template", "templates only")

	// Row 3: two or more of agent/project/template lists -> not automatic.
	for m in ([]domain.Memory{
		{agent_ids = {"agt_a"}, project_ids = {"prj_a"}},
		{project_ids = {"prj_a"}, template_ids = {"tmpl_worker"}},
		{agent_ids = {"agt_a"}, template_ids = {"tmpl_worker"}},
		{agent_ids = {"agt_a"}, project_ids = {"prj_a"}, template_ids = {"tmpl_worker"}},
	}) {
		p = skill_convert_plan(m)
		testing.expect(t, !p.automatic && len(p.installs) == 0, "AND across dimensions is not automatic")
		testing.expect(t, strings.contains(p.reason, "A and B"), "reason explains the AND")
	}

	// Row 4: bridge_ids non-empty -> not automatic, alone or with other lists.
	for m in ([]domain.Memory{{bridge_ids = {"brg_a"}}, {bridge_ids = {"brg_a"}, template_ids = {"tmpl_worker"}}}) {
		p = skill_convert_plan(m)
		testing.expect(t, !p.automatic, "bridge-limited is not automatic")
		testing.expect(t, strings.contains(p.reason, "bridge"), "reason names the bridge limit")
	}
}

@(test)
test_skill_convert_keep_targeting_global_copies_and_archives :: proc(t: ^testing.T) {
	f := convert_setup(t)
	defer convert_teardown(f)
	auth := owner_auth("owner_plain")
	save_skill_memory(t, f, domain.Memory{memory_id = "mem_global01"})

	detail, ok, err := convert_memory_skill(&f.svc, auth, "mem-global01", Skill_Convert_Input{slug = "release-checklist", keep_targeting = true})
	testing.expectf(t, ok, "convert: %v", err)
	testing.expect_value(t, detail.slug, "release-checklist")
	testing.expect_value(t, detail.source, "memory")
	testing.expect_value(t, detail.source_ref, "mem_global01")
	testing.expect_value(t, detail.revision, 1)
	testing.expect_value(t, detail.title, "Release checklist")
	testing.expect_value(t, detail.description, "Use before a release")
	testing.expect_value(t, detail.body, "# Steps")
	testing.expect_value(t, len(detail.installs), 1)
	testing.expect_value(t, detail.installs[0].scope_kind, "global")
	testing.expect(t, detail.installs[0].enabled, "install enabled")
	testing.expect_value(t, memory_status(f, "mem_global01"), "archived")

	// The catalog skill is readable and its blob hash matches a render.
	got, found, _ := get_skill(&f.svc, auth, "release-checklist")
	testing.expect(t, found && got.blob_hash != "" && got.blob_hash == detail.blob_hash, "catalog skill readable")
	body, served := catalog_blob_by_hash(&f.svc, "owner_plain", got.blob_hash, context.temp_allocator)
	testing.expect(t, served && strings.contains(body, "\"name\":\"release-checklist\""), "blob served from the database")

	// The old mem-* identity still resolves, so its usage history stays visible.
	old, old_found, _ := get_skill(&f.svc, auth, "mem-global01")
	testing.expect(t, old_found && old.status == "archived" && old.source == "memory", "archived memory skill still readable")
	kind, ref, ref_err := resolve_skill_ref(&f.svc, "owner_plain", "mem-global01")
	testing.expect_value(t, ref_err.code, domain.Error_Code.None)
	testing.expect_value(t, kind, "memory")
	testing.expect_value(t, ref, "mem_global01")

	// Converting it again is refused: the memory is archived now.
	_, again, again_err := convert_memory_skill(&f.svc, auth, "mem-global01", Skill_Convert_Input{slug = "other", keep_targeting = true})
	testing.expect(t, !again && again_err.code == .Conflict, "an archived memory cannot be converted")
}

@(test)
test_skill_convert_keep_targeting_one_dimension_and_explicit_match :: proc(t: ^testing.T) {
	f := convert_setup(t)
	defer convert_teardown(f)
	auth := owner_auth("owner_plain")
	save_skill_memory(t, f, domain.Memory{memory_id = "mem_tmpl01", template_ids = {domain.TEMPLATE_WORKER_ID, domain.TEMPLATE_REVIEWER_ID}})

	// An explicit list that differs from the targeting is refused with keep_targeting.
	wrong := global_install()
	_, ok, err := convert_memory_skill(&f.svc, auth, "mem-tmpl01", Skill_Convert_Input{slug = "tmpl-skill", keep_targeting = true, installs = wrong})
	testing.expect(t, !ok && err.code == .Validation_Failed, "installs must match the targeting")
	testing.expect_value(t, memory_status(f, "mem_tmpl01"), "active")

	// The same set in another order is accepted (the UI pre-fills it).
	match := make([]Skill_Install_Input, 2, context.temp_allocator)
	match[0] = Skill_Install_Input{scope_kind = "template", scope_id = domain.TEMPLATE_REVIEWER_ID}
	match[1] = Skill_Install_Input{scope_kind = "template", scope_id = domain.TEMPLATE_WORKER_ID}
	detail, converted, conv_err := convert_memory_skill(&f.svc, auth, "mem-tmpl01", Skill_Convert_Input{slug = "tmpl-skill", keep_targeting = true, installs = match})
	testing.expectf(t, converted, "convert: %v", conv_err)
	testing.expect_value(t, len(detail.installs), 2)
	for i in detail.installs do testing.expect_value(t, i.scope_kind, "template")
	installs, _ := list_skill_installs(&f.svc, auth, "tmpl-skill", "", "")
	testing.expect_value(t, len(installs), 2)
}

@(test)
test_skill_convert_not_convertible_needs_explicit_scopes :: proc(t: ^testing.T) {
	f := convert_setup(t)
	defer convert_teardown(f)
	auth := owner_auth("owner_plain")
	save_skill_memory(t, f, domain.Memory{memory_id = "mem_and01", project_ids = {"prj_x"}, template_ids = {domain.TEMPLATE_WORKER_ID}})
	save_skill_memory(t, f, domain.Memory{memory_id = "mem_brg01", bridge_ids = {"brg_x"}})

	for slug in ([]string{"mem-and01", "mem-brg01"}) {
		_, ok, err := convert_memory_skill(&f.svc, auth, slug, Skill_Convert_Input{slug = "x-skill", keep_targeting = true, installs = global_install()})
		testing.expectf(t, !ok, "%s: keep_targeting must be refused", slug)
		expect_detail(t, err, .Conflict, domain.SKILL_ERROR_TARGETING_NOT_CONVERTIBLE)
		// Without any scope the request is refused too: the choice is forced.
		_, ok, err = convert_memory_skill(&f.svc, auth, slug, Skill_Convert_Input{slug = "x-skill"})
		testing.expectf(t, !ok && err.code == .Validation_Failed, "%s: a scope choice is required", slug)
	}
	testing.expect_value(t, memory_status(f, "mem_and01"), "active")
	testing.expect_value(t, memory_status(f, "mem_brg01"), "active")
	_, exists, _ := iface.skill_get_by_slug(&f.repos.skills, "owner_plain", "x-skill")
	testing.expect(t, !exists, "nothing created by refused conversions")

	// An explicit choice converts it.
	detail, ok, err := convert_memory_skill(&f.svc, auth, "mem-brg01", Skill_Convert_Input{slug = "x-skill", installs = global_install()})
	testing.expectf(t, ok, "explicit convert: %v", err)
	testing.expect_value(t, len(detail.installs), 1)
	testing.expect_value(t, memory_status(f, "mem_brg01"), "archived")
}

@(test)
test_skill_convert_is_atomic :: proc(t: ^testing.T) {
	f := convert_setup(t)
	defer convert_teardown(f)
	auth := owner_auth("owner_plain")
	save_skill_memory(t, f, domain.Memory{memory_id = "mem_atomic01"})

	// The archive step fails after the skill and install rows were written:
	// the whole unit of work rolls back.
	f.fail_archive = true
	_, ok, err := convert_memory_skill(&f.svc, auth, "mem-atomic01", Skill_Convert_Input{slug = "atomic-skill", keep_targeting = true})
	testing.expect(t, !ok && err.code == .Internal_Error, "archive failure fails the conversion")
	_, exists, _ := iface.skill_get_by_slug(&f.repos.skills, "owner_plain", "atomic-skill")
	testing.expect(t, !exists, "skill rolled back")
	installs, _ := iface.skill_install_list(&f.repos.skills, domain.Skill_Install_Filter{owner_user_id = "owner_plain"})
	testing.expect_value(t, len(installs), 0)
	testing.expect_value(t, memory_status(f, "mem_atomic01"), "active")

	// A failing install (slug collision on create) archives nothing either.
	f.fail_archive = false
	_, made, _ := create_skill(&f.svc, auth, Skill_Write_Input{slug = "taken", body = "x", has_body = true})
	testing.expect(t, made, "pre-existing skill")
	_, ok, err = convert_memory_skill(&f.svc, auth, "mem-atomic01", Skill_Convert_Input{slug = "taken", keep_targeting = true})
	testing.expect(t, !ok, "slug collision refused")
	expect_detail(t, err, .Conflict, domain.SKILL_ERROR_SLUG_TAKEN)
	testing.expect_value(t, f.archived, 0)
	testing.expect_value(t, memory_status(f, "mem_atomic01"), "active")

	// The repository is usable after the rollback, and the retry succeeds.
	_, ok, err = convert_memory_skill(&f.svc, auth, "mem-atomic01", Skill_Convert_Input{slug = "atomic-skill", keep_targeting = true})
	testing.expectf(t, ok, "retry: %v", err)
	testing.expect_value(t, memory_status(f, "mem_atomic01"), "archived")
}

@(test)
test_skill_convert_rejects_read_only_sources_and_agents :: proc(t: ^testing.T) {
	f := convert_setup(t)
	defer convert_teardown(f)
	auth := owner_auth("owner_plain")
	builtin := contracts.AGENT_SCAFFOLD_SKILLS[0].slug
	_, ok, err := convert_memory_skill(&f.svc, auth, builtin, Skill_Convert_Input{slug = "copy", installs = global_install()})
	testing.expect(t, !ok, "built-in refused")
	expect_detail(t, err, .Forbidden, domain.SKILL_ERROR_READ_ONLY)

	_, made, _ := create_skill(&f.svc, auth, Skill_Write_Input{slug = "catalog-one", body = "x", has_body = true})
	testing.expect(t, made, "catalog skill")
	_, ok, err = convert_memory_skill(&f.svc, auth, "catalog-one", Skill_Convert_Input{slug = "copy", installs = global_install()})
	testing.expect(t, !ok, "catalog skill refused")
	expect_detail(t, err, .Forbidden, domain.SKILL_ERROR_READ_ONLY)

	_, ok, err = convert_memory_skill(&f.svc, auth, "mem-missing", Skill_Convert_Input{slug = "copy", installs = global_install()})
	testing.expect(t, !ok && err.code == .Not_Found, "unknown memory")

	// Another owner's memory is invisible.
	save_skill_memory(t, f, domain.Memory{memory_id = "mem_other01", owner_user_id = "owner_other"})
	_, ok, err = convert_memory_skill(&f.svc, auth, "mem-other01", Skill_Convert_Input{slug = "copy", installs = global_install()})
	testing.expect(t, !ok && err.code == .Not_Found, "cross-owner memory is not found")
	testing.expect_value(t, memory_status(f, "mem_other01"), "active")

	// Agents cannot convert (REQ-SKILL-9).
	save_skill_memory(t, f, domain.Memory{memory_id = "mem_agent01"})
	agent := contracts.Auth_Context{kind = .Instance_Token, user_id = "owner_plain", agent_instance_id = "inst_x"}
	_, ok, err = convert_memory_skill(&f.svc, agent, "mem-agent01", Skill_Convert_Input{slug = "copy", installs = global_install()})
	testing.expect(t, !ok && err.code == .Forbidden, "agent token refused")

	// Reserved or invalid target slugs are refused before anything is written.
	_, ok, err = convert_memory_skill(&f.svc, auth, "mem-agent01", Skill_Convert_Input{slug = "mem-agent01", installs = global_install()})
	testing.expect(t, !ok, "mem- prefix reserved")
	expect_detail(t, err, .Conflict, domain.SKILL_ERROR_SLUG_TAKEN)
	testing.expect_value(t, memory_status(f, "mem_agent01"), "active")
}

@(test)
test_skill_convert_enforces_sealing_for_vault_owners :: proc(t: ^testing.T) {
	f := convert_setup(t)
	defer convert_teardown(f)
	auth := owner_auth("owner_sealed")
	// A legacy plaintext memory of an owner with a vault cannot become a catalog skill.
	save_skill_memory(t, f, domain.Memory{memory_id = "mem_plain01", owner_user_id = "owner_sealed"})
	_, ok, err := convert_memory_skill(&f.svc, auth, "mem-plain01", Skill_Convert_Input{slug = "plain-copy", keep_targeting = true})
	testing.expect(t, !ok, "unsealed memory refused")
	expect_detail(t, err, .Validation_Failed, domain.SKILL_ERROR_NOT_SEALED)
	testing.expect_value(t, memory_status(f, "mem_plain01"), "active")

	// Sealed text is copied as is: the Hub never decrypts.
	title, desc, body := sealed("Title"), sealed("When"), sealed("# Body")
	save_skill_memory(t, f, domain.Memory{memory_id = "mem_seal01", owner_user_id = "owner_sealed", title = title, description = desc, body = body})
	detail, converted, conv_err := convert_memory_skill(&f.svc, auth, "mem-seal01", Skill_Convert_Input{slug = "sealed-copy", keep_targeting = true})
	testing.expectf(t, converted, "sealed convert: %v", conv_err)
	testing.expect(t, detail.title == title && detail.description == desc && detail.body == body, "ciphertext copied verbatim")
}
