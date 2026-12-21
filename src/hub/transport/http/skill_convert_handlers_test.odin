package http

// POST /api/v1/skills/<mem-slug>/convert (docs/plans/skills-catalog-and-usage.md
// §2.6, ticket T9) through the production handler, with real session auth, a
// real unit of work and the real content service archiving the memory (the same
// adapter the Hub wires), so its nested savepoint and memory.state event run
// inside the conversion's transaction.

import "core:fmt"
import "core:strings"
import "core:testing"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import platform "odin_test:hub/platform"
import sqlite "odin_test:hub/repository/sqlite"
import auth_service "odin_test:hub/service/auth"
import content_service "odin_test:hub/service/content"
import skill_service "odin_test:hub/service/skill"
import user_service "odin_test:hub/service/user"

@(private = "file")
Convert_Fixture :: struct {
	conn:           sqlite.Conn,
	us_repo_sqlite: sqlite.User_Repo_SQLite,
	us_repo:        iface.User_Repository,
	clock:          platform.Clock,
	ids:            platform.ID_Generator,
	us_svc:         user_service.User_Service,
	auth_svc:       auth_service.Auth_Service,
	skills_impl:    sqlite.Skill_Repo_SQLite,
	content_impl:   sqlite.Content_Repo_SQLite,
	outbox_impl:    sqlite.Event_Outbox_Repo_SQLite,
	repos:          iface.Repositories,
	uow_impl:       sqlite.SQLite_Unit_Of_Work_Factory,
	uow:            iface.Unit_Of_Work_Factory,
	content:        content_service.Content_Service,
	vault_repo:     iface.Vault_Directory_Repository,
	svc:            skill_service.Skill_Service,
	h:              Skills_Handlers,
}

@(private = "file")
convert_no_vault :: proc(ctx: rawptr, user_id: string) -> (domain.Vault_Directory, bool, domain.Domain_Error) {
	return {}, false, {}
}

@(private = "file")
convert_archive_memory :: proc(ctx: rawptr, auth: contracts.Auth_Context, memory_id: string) -> domain.Domain_Error {
	_, ok, err := content_service.archive_memory((^content_service.Content_Service)(ctx), auth, memory_id)
	if !ok do return err
	return {}
}

@(private = "file")
setup_convert_fixture :: proc(t: ^testing.T) -> ^Convert_Fixture {
	f := new(Convert_Fixture)
	conn, open_ok, _ := sqlite.open(":memory:")
	testing.expect(t, open_ok, "sqlite open ok")
	f.conn = conn
	mig_ok, _ := sqlite.run_migrations(&f.conn)
	testing.expect(t, mig_ok, "migrations ok")
	f.us_repo = sqlite.new_user_repository(&f.us_repo_sqlite, &f.conn)
	f.clock = platform.real_clock()
	f.ids = http_test_id_generator()
	f.us_svc = user_service.new_user_service_basic(&f.us_repo, &f.clock, &f.ids)
	f.auth_svc = auth_service.new_auth_service(auth_service.Auth_Config{auto_provision_users = true}, &f.us_svc)
	f.auth_svc.clock = &f.clock
	f.auth_svc.ids = &f.ids
	f.repos.skills = sqlite.new_skill_repository(&f.skills_impl, &f.conn)
	f.repos.content = sqlite.new_content_repository(&f.content_impl, &f.conn)
	f.repos.event_outbox = sqlite.new_event_outbox_repository(&f.outbox_impl, &f.conn)
	f.uow = sqlite.new_unit_of_work_factory(&f.uow_impl, &f.conn, &f.repos)
	f.content = content_service.new_content_service(&f.repos.content, nil, nil, nil, nil, &f.clock, &f.ids)
	f.content.uow_factory = &f.uow
	// No vault directory entries: every owner is vaultless (plaintext allowed).
	f.vault_repo = iface.Vault_Directory_Repository{get_directory = convert_no_vault}
	f.svc = skill_service.new_skill_service(&f.repos.skills, &f.repos.content, &f.vault_repo, &f.clock, &f.ids)
	f.svc.uow_factory = &f.uow
	f.svc.memory_archive = skill_service.Skill_Memory_Archive_Hook{ctx = rawptr(&f.content), archive = convert_archive_memory}
	f.h = Skills_Handlers{auth = &f.auth_svc, skills = &f.svc}
	return f
}

@(private = "file")
teardown_convert_fixture :: proc(f: ^Convert_Fixture) {
	sqlite.close(&f.conn)
	free(f)
}

@(private = "file")
convert_call :: proc(f: ^Convert_Fixture, path, body, username: string) -> Response {
	headers: []contracts.HTTP_Header
	if username != "" do headers = http_test_session_headers(&f.auth_svc, username)
	return convert_skill_handler(rawptr(&f.h), Request{
		method = "POST", path = path, body = body,
		request_id = "req_convert", remote_addr = "127.0.0.1:4444", headers = headers,
	})
}

@(private = "file")
convert_user_id :: proc(t: ^testing.T, f: ^Convert_Fixture, username: string) -> string {
	headers := http_test_login(t, &f.auth_svc, username)
	ctx, ok, _ := auth_service.resolve_auth_any(&f.auth_svc, auth_service.Auth_Request{remote_addr = "127.0.0.1:4444", headers = headers})
	testing.expect(t, ok, "session user resolved")
	return strings.clone(ctx.user_id)
}

@(private = "file")
convert_memory :: proc(t: ^testing.T, f: ^Convert_Fixture, owner, memory_id: string, m: domain.Memory) {
	m := m
	now := platform.clock_now(&f.clock)
	m.memory_id, m.owner_user_id, m.type, m.status = memory_id, domain.User_ID(owner), .Skill, "active"
	m.title, m.description, m.body = "Release checklist", "Use before a release", "# Steps"
	m.created_at, m.updated_at = now, now
	_, saved, err := iface.content_save_memory(&f.repos.content, m)
	testing.expectf(t, saved, "memory saved: %v", err)
}

@(private = "file")
convert_expect :: proc(t: ^testing.T, resp: Response, status: int, what: string, loc := #caller_location) {
	testing.expectf(t, resp.status == status, "%s: want %d, got %d (%s)", what, status, resp.status, resp.body, loc = loc)
}

@(test)
test_skill_convert_rest_route :: proc(t: ^testing.T) {
	f := setup_convert_fixture(t)
	defer teardown_convert_fixture(f)
	owner := convert_user_id(t, f, "convert_owner")
	convert_memory(t, f, owner, "mem_rest01", {})
	convert_memory(t, f, owner, "mem_rest02", domain.Memory{project_ids = {"prj_a"}, template_ids = {domain.TEMPLATE_WORKER_ID}})

	convert_expect(t, convert_call(f, "/api/v1/skills/mem-rest01/convert", `{"slug":"release-checklist","keep_targeting":true}`, ""), 401, "anonymous")
	convert_expect(t, convert_call(f, "/api/v1/skills/mem-rest01/convert", `{"slug":"release-checklist","installs":{}}`, "convert_owner"), 400, "installs must be an array")
	convert_expect(t, convert_call(f, "/api/v1/skills/mem-rest01/convert", `{"slug":"release-checklist","keep_targeting":"yes"}`, "convert_owner"), 400, "keep_targeting must be a boolean")

	builtin := convert_call(f, fmt.tprintf("/api/v1/skills/%s/convert", contracts.AGENT_SCAFFOLD_SKILLS[0].slug), `{"slug":"copy","installs":[{"scope_kind":"global"}]}`, "convert_owner")
	convert_expect(t, builtin, 403, "built-in is read-only")
	testing.expect(t, strings.contains(builtin.body, domain.SKILL_ERROR_READ_ONLY), "skill_read_only code")

	refused := convert_call(f, "/api/v1/skills/mem-rest02/convert", `{"slug":"and-skill","keep_targeting":true}`, "convert_owner")
	convert_expect(t, refused, 409, "AND targeting")
	testing.expect(t, strings.contains(refused.body, domain.SKILL_ERROR_TARGETING_NOT_CONVERTIBLE), "targeting_not_convertible code")

	ok := convert_call(f, "/api/v1/skills/mem-rest01/convert", `{"slug":"release-checklist","keep_targeting":true,"installs":[{"scope_kind":"global"}]}`, "convert_owner")
	convert_expect(t, ok, 201, "convert")
	testing.expect(t, strings.contains(ok.body, `"source":"memory"`) && strings.contains(ok.body, `"source_ref":"mem_rest01"`), "converted skill carries its origin")
	testing.expect(t, strings.contains(ok.body, `"scope_kind":"global"`), "install created")

	// The real content service archived the memory in the same transaction.
	m, found, _ := iface.content_get_memory(&f.repos.content, "mem_rest01")
	testing.expect(t, found && m.status == "archived" && m.archived_from == "active", "memory archived by the content service")
	row, exists, _ := iface.skill_get_by_slug(&f.repos.skills, domain.User_ID(owner), "release-checklist")
	testing.expect(t, exists && row.installs_total == 1, "catalog row and install committed")

	// Explicit scopes convert the AND-targeted memory.
	explicit := convert_call(f, "/api/v1/skills/mem-rest02/convert", fmt.tprintf(`{{"slug":"and-skill","installs":[{{"scope_kind":"template","scope_id":"%s"}}]}}`, domain.TEMPLATE_WORKER_ID), "convert_owner")
	convert_expect(t, explicit, 201, "explicit scopes")

	// Another user cannot see or convert the owner's memory.
	convert_memory(t, f, owner, "mem_rest03", {})
	_ = convert_user_id(t, f, "convert_other")
	convert_expect(t, convert_call(f, "/api/v1/skills/mem-rest03/convert", `{"slug":"stolen","keep_targeting":true}`, "convert_other"), 404, "cross-owner")
}
