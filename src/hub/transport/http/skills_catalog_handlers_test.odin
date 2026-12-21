package http

// Skill catalog REST (docs/plans/skills-catalog-and-usage.md §3.2, ticket T2a).
// Drives the production handlers with real session-cookie auth, a real SQLite
// skill repository and a fake vault directory in which only `skills_sealed`
// owns a vault (everyone else is in the vaultless, plaintext-allowed mode).
// The compiled-lookup coverage stays in tests/hub_skills_handler_test.odin.

import "core:fmt"
import "core:strings"
import "core:testing"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import platform "odin_test:hub/platform"
import sqlite "odin_test:hub/repository/sqlite"
import auth_service "odin_test:hub/service/auth"
import skill_service "odin_test:hub/service/skill"
import user_service "odin_test:hub/service/user"
import vault "odin_test:lib/vault"

@(private = "file")
Skills_Fixture :: struct {
	conn:           sqlite.Conn,
	us_repo_sqlite: sqlite.User_Repo_SQLite,
	us_repo:        iface.User_Repository,
	clock:          platform.Clock,
	ids:            platform.ID_Generator,
	us_svc:         user_service.User_Service,
	auth_svc:       auth_service.Auth_Service,
	skills_impl:    sqlite.Skill_Repo_SQLite,
	skills_repo:    iface.Skill_Repository,
	content_impl:   sqlite.Content_Repo_SQLite,
	content_repo:   iface.Content_Repository,
	agents_impl:    sqlite.Agent_Repo_SQLite,
	agents_repo:    iface.Agent_Repository,
	projects_impl:  sqlite.Project_Repo_SQLite,
	projects_repo:  iface.Project_Repository,
	sealed_owner:   string,
	vault_repo:     iface.Vault_Directory_Repository,
	svc:            skill_service.Skill_Service,
	h:              Skills_Handlers,
}

@(private = "file")
skills_fixture_vault_get :: proc(ctx: rawptr, user_id: string) -> (domain.Vault_Directory, bool, domain.Domain_Error) {
	f := (^Skills_Fixture)(ctx)
	if f.sealed_owner != "" && user_id == f.sealed_owner do return domain.Vault_Directory{user_id = user_id, current_epoch = 1}, true, {}
	return {}, false, {}
}

@(private = "file")
setup_skills_fixture :: proc(t: ^testing.T) -> ^Skills_Fixture {
	f := new(Skills_Fixture)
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
	f.skills_repo = sqlite.new_skill_repository(&f.skills_impl, &f.conn)
	f.content_repo = sqlite.new_content_repository(&f.content_impl, &f.conn)
	f.vault_repo = iface.Vault_Directory_Repository{ctx = rawptr(f), get_directory = skills_fixture_vault_get}
	f.svc = skill_service.new_skill_service(&f.skills_repo, &f.content_repo, &f.vault_repo, &f.clock, &f.ids)
	f.agents_repo = sqlite.new_agent_repository(&f.agents_impl, &f.conn)
	f.projects_repo = sqlite.new_project_repository(&f.projects_impl, &f.conn)
	f.svc.agents = &f.agents_repo
	f.svc.projects = &f.projects_repo
	f.h = Skills_Handlers{auth = &f.auth_svc, skills = &f.svc}
	return f
}

@(private = "file")
teardown_skills_fixture :: proc(f: ^Skills_Fixture) {
	sqlite.close(&f.conn)
	free(f)
}

// The user id a session for `username` resolves to (auto-provisioned).
@(private = "file")
skills_user_id :: proc(t: ^testing.T, f: ^Skills_Fixture, username: string) -> string {
	headers := http_test_login(t, &f.auth_svc, username)
	ctx, ok, _ := auth_service.resolve_auth_any(&f.auth_svc, auth_service.Auth_Request{remote_addr = "127.0.0.1:4444", headers = headers})
	testing.expect(t, ok, "session user resolved")
	return strings.clone(ctx.user_id)
}

@(private = "file")
skills_call :: proc(f: ^Skills_Fixture, handler: Handler_Proc, method, path, query, body, username: string) -> Response {
	headers: []contracts.HTTP_Header
	if username != "" do headers = http_test_session_headers(&f.auth_svc, username)
	return handler(rawptr(&f.h), Request{
		method = method, path = path, query = query, body = body,
		request_id = "req_skills", remote_addr = "127.0.0.1:4444", headers = headers,
	})
}

@(private = "file")
skills_sealed :: proc(plaintext: string) -> string {
	key: [vault.KEY_BYTES]byte
	for i in 0 ..< len(key) do key[i] = u8(i + 7)
	token, ok := vault.seal_with_key(transmute([]byte)plaintext, key[:], vault.Vault_Id{8, 7, 6, 5, 4, 3, 2, 1}, 1, context.temp_allocator)
	assert(ok, "seal")
	return token
}

@(private = "file")
skills_create_body :: proc(slug: string, sealed: bool) -> string {
	if !sealed do return fmt.tprintf(`{{"slug":"%s","title":"T","description":"D","body":"# Body"}}`, slug)
	return fmt.tprintf(`{{"slug":"%s","title":"%s","description":"%s","body":"%s"}}`, slug, skills_sealed("T"), skills_sealed("D"), skills_sealed("# Body"))
}

@(private = "file")
expect_status :: proc(t: ^testing.T, resp: Response, status: int, what: string, loc := #caller_location) {
	testing.expectf(t, resp.status == status, "%s: want %d, got %d (%s)", what, status, resp.status, resp.body, loc = loc)
}

@(test)
test_skills_rest_require_user_auth :: proc(t: ^testing.T) {
	f := setup_skills_fixture(t)
	defer teardown_skills_fixture(f)
	routes := [?]struct{name: string, handler: Handler_Proc, method, path, body: string}{
		{"list", list_skills_handler, "GET", "/api/v1/skills", ""},
		{"create", create_skill_handler, "POST", "/api/v1/skills", skills_create_body("x", false)},
		{"detail", skill_detail_handler, "GET", "/api/v1/skills/x", ""},
		{"patch", patch_skill_handler, "PATCH", "/api/v1/skills/x", `{"expected_revision":1}`},
		{"archive", archive_skill_handler, "POST", "/api/v1/skills/x/archive", ""},
		{"restore", restore_skill_handler, "POST", "/api/v1/skills/x/restore", ""},
		{"revisions", list_skill_revisions_handler, "GET", "/api/v1/skills/x/revisions", ""},
		{"list installs", list_skill_installs_handler, "GET", "/api/v1/skill-installs", ""},
		{"put install", put_skill_install_handler, "PUT", "/api/v1/skill-installs", `{"slug":"x","scope_kind":"global"}`},
		{"delete install", delete_skill_install_handler, "DELETE", "/api/v1/skill-installs/ski_x", ""},
		{"effective", skill_effective_handler, "GET", "/api/v1/skill-effective", ""},
	}
	for r in routes {
		resp := skills_call(f, r.handler, r.method, r.path, "", r.body, "")
		expect_status(t, resp, 401, r.name)
	}
}

@(test)
test_skills_rest_lifecycle :: proc(t: ^testing.T) {
	f := setup_skills_fixture(t)
	defer teardown_skills_fixture(f)
	f.sealed_owner = skills_user_id(t, f, "skills_sealed")
	defer delete(f.sealed_owner)
	me :: "skills_sealed"

	// Unsealed text is refused for an owner with a vault.
	resp := skills_call(f, create_skill_handler, "POST", "/api/v1/skills", "", skills_create_body("deploy", false), me)
	expect_status(t, resp, 400, "unsealed create")
	testing.expect(t, strings.contains(resp.body, domain.SKILL_ERROR_NOT_SEALED), resp.body)

	resp = skills_call(f, create_skill_handler, "POST", "/api/v1/skills", "", skills_create_body("Bad_Name", true), me)
	expect_status(t, resp, 400, "invalid slug")
	testing.expect(t, strings.contains(resp.body, domain.SKILL_ERROR_SLUG_INVALID), resp.body)

	builtin := contracts.AGENT_SCAFFOLD_SKILLS[0].slug
	resp = skills_call(f, create_skill_handler, "POST", "/api/v1/skills", "", skills_create_body(builtin, true), me)
	expect_status(t, resp, 409, "reserved built-in slug")
	testing.expect(t, strings.contains(resp.body, domain.SKILL_ERROR_SLUG_TAKEN), resp.body)

	resp = skills_call(f, create_skill_handler, "POST", "/api/v1/skills", "", `{"slug":"x","body":"b","install":"global"}`, me)
	expect_status(t, resp, 400, "install must be an object")

	resp = skills_call(f, create_skill_handler, "POST", "/api/v1/skills", "", skills_create_body("deploy", true), me)
	expect_status(t, resp, 201, "sealed create")
	testing.expect(t, strings.contains(resp.body, `"slug":"deploy"`) && strings.contains(resp.body, `"revision":1`), resp.body)
	testing.expect(t, strings.contains(resp.body, `"blob_hash":"sha256:`), resp.body)
	testing.expect(t, strings.contains(resp.body, `"installs":[]`), resp.body)

	resp = skills_call(f, skill_detail_handler, "GET", "/api/v1/skills/deploy", "", "", me)
	expect_status(t, resp, 200, "detail")
	testing.expect(t, strings.contains(resp.body, `"source":"user"`), resp.body)

	// PATCH: expected_revision required and checked; slug immutable.
	new_body := skills_sealed("# Body v2")
	resp = skills_call(f, patch_skill_handler, "PATCH", "/api/v1/skills/deploy", "", fmt.tprintf(`{{"body":"%s"}}`, new_body), me)
	expect_status(t, resp, 400, "patch without expected_revision")
	resp = skills_call(f, patch_skill_handler, "PATCH", "/api/v1/skills/deploy", "", fmt.tprintf(`{{"body":"%s","expected_revision":1.5}}`, new_body), me)
	expect_status(t, resp, 400, "non-integer expected_revision")
	resp = skills_call(f, patch_skill_handler, "PATCH", "/api/v1/skills/deploy", "", `{"slug":"other","expected_revision":1}`, me)
	expect_status(t, resp, 400, "slug cannot change")
	resp = skills_call(f, patch_skill_handler, "PATCH", "/api/v1/skills/deploy", "", fmt.tprintf(`{{"body":"%s","expected_revision":3}}`, new_body), me)
	expect_status(t, resp, 409, "stale expected_revision")
	testing.expect(t, strings.contains(resp.body, domain.SKILL_ERROR_REVISION_CONFLICT), resp.body)
	resp = skills_call(f, patch_skill_handler, "PATCH", "/api/v1/skills/deploy", "", `{"title":"plain","expected_revision":1}`, me)
	expect_status(t, resp, 400, "unsealed patch")
	resp = skills_call(f, patch_skill_handler, "PATCH", "/api/v1/skills/deploy", "", fmt.tprintf(`{{"body":"%s","expected_revision":1}}`, new_body), me)
	expect_status(t, resp, 200, "patch")
	testing.expect(t, strings.contains(resp.body, `"revision":2`), resp.body)

	resp = skills_call(f, list_skill_revisions_handler, "GET", "/api/v1/skills/deploy/revisions", "", "", me)
	expect_status(t, resp, 200, "revisions")
	testing.expect(t, strings.contains(resp.body, `"revision":2`) && strings.contains(resp.body, `"revision":1`), resp.body)
	resp = skills_call(f, skill_detail_handler, "GET", "/api/v1/skills/deploy", "revision=1", "", me)
	expect_status(t, resp, 200, "old revision")
	testing.expect(t, strings.contains(resp.body, `"revision":1`) && strings.contains(resp.body, `"current_revision":2`), resp.body)
	resp = skills_call(f, skill_detail_handler, "GET", "/api/v1/skills/deploy", "revision=zero", "", me)
	expect_status(t, resp, 400, "bad revision query")

	resp = skills_call(f, archive_skill_handler, "POST", "/api/v1/skills/deploy/archive", "", "", me)
	expect_status(t, resp, 200, "archive")
	testing.expect(t, strings.contains(resp.body, `"status":"archived"`), resp.body)
	resp = skills_call(f, list_skills_handler, "GET", "/api/v1/skills", "status=archived", "", me)
	expect_status(t, resp, 200, "list archived")
	testing.expect(t, strings.contains(resp.body, `"slug":"deploy"`), resp.body)
	resp = skills_call(f, restore_skill_handler, "POST", "/api/v1/skills/deploy/restore", "", "", me)
	expect_status(t, resp, 200, "restore")
	testing.expect(t, strings.contains(resp.body, `"status":"active"`), resp.body)

	// The merged list carries built-ins too, with paging metadata.
	resp = skills_call(f, list_skills_handler, "GET", "/api/v1/skills", "limit=500", "", me)
	expect_status(t, resp, 200, "list")
	testing.expect(t, strings.contains(resp.body, fmt.tprintf(`"slug":"%s"`, builtin)), resp.body)
	testing.expect(t, strings.contains(resp.body, `"has_more":false`), resp.body)
	resp = skills_call(f, list_skills_handler, "GET", "/api/v1/skills", "limit=1", "", me)
	testing.expect(t, strings.contains(resp.body, `"has_more":true`), resp.body)
	resp = skills_call(f, list_skills_handler, "GET", "/api/v1/skills", "source=plugin", "", me)
	expect_status(t, resp, 400, "unknown source")
}

@(test)
test_skills_rest_builtin_keeps_viewer_shape_and_is_read_only :: proc(t: ^testing.T) {
	f := setup_skills_fixture(t)
	defer teardown_skills_fixture(f)
	builtin := contracts.AGENT_SCAFFOLD_SKILLS[0]
	resp := skills_call(f, skill_detail_handler, "GET", fmt.tprintf("/api/v1/skills/%s", builtin.slug), "", "", "skills_viewer")
	expect_status(t, resp, 200, "built-in detail")
	testing.expect(t, strings.contains(resp.body, fmt.tprintf(`"slug":"%s","content":"`, builtin.slug)), "keeps {slug, content}")
	testing.expect(t, strings.contains(resp.body, `"source":"builtin"`), resp.body)

	path := fmt.tprintf("/api/v1/skills/%s", builtin.slug)
	resp = skills_call(f, patch_skill_handler, "PATCH", path, "", `{"body":"x","expected_revision":1}`, "skills_viewer")
	expect_status(t, resp, 403, "built-in patch")
	testing.expect(t, strings.contains(resp.body, domain.SKILL_ERROR_READ_ONLY), resp.body)
	resp = skills_call(f, archive_skill_handler, "POST", fmt.tprintf("%s/archive", path), "", "", "skills_viewer")
	expect_status(t, resp, 403, "built-in archive")
	resp = skills_call(f, patch_skill_handler, "PATCH", "/api/v1/skills/mem-abc", "", `{"body":"x","expected_revision":1}`, "skills_viewer")
	expect_status(t, resp, 403, "memory patch")
	resp = skills_call(f, skill_detail_handler, "GET", "/api/v1/skills/no-such-skill", "", "", "skills_viewer")
	expect_status(t, resp, 404, "unknown slug")
}

@(test)
test_skills_rest_cross_owner_denied :: proc(t: ^testing.T) {
	f := setup_skills_fixture(t)
	defer teardown_skills_fixture(f)
	// Neither owner has a vault: plaintext is accepted (vaultless mode).
	resp := skills_call(f, create_skill_handler, "POST", "/api/v1/skills", "", skills_create_body("private", false), "skills_owner_a")
	expect_status(t, resp, 201, "vaultless create")

	intruder :: "skills_owner_b"
	resp = skills_call(f, skill_detail_handler, "GET", "/api/v1/skills/private", "", "", intruder)
	expect_status(t, resp, 404, "cross-owner detail")
	resp = skills_call(f, patch_skill_handler, "PATCH", "/api/v1/skills/private", "", `{"body":"x","expected_revision":1}`, intruder)
	expect_status(t, resp, 404, "cross-owner patch")
	resp = skills_call(f, archive_skill_handler, "POST", "/api/v1/skills/private/archive", "", "", intruder)
	expect_status(t, resp, 404, "cross-owner archive")
	resp = skills_call(f, restore_skill_handler, "POST", "/api/v1/skills/private/restore", "", "", intruder)
	expect_status(t, resp, 404, "cross-owner restore")
	resp = skills_call(f, list_skill_revisions_handler, "GET", "/api/v1/skills/private/revisions", "", "", intruder)
	expect_status(t, resp, 404, "cross-owner revisions")
	resp = skills_call(f, list_skills_handler, "GET", "/api/v1/skills", "source=user", "", intruder)
	expect_status(t, resp, 200, "intruder list")
	testing.expect(t, !strings.contains(resp.body, `"slug":"private"`), resp.body)
	// The intruder may create its own skill with the same name.
	resp = skills_call(f, create_skill_handler, "POST", "/api/v1/skills", "", skills_create_body("private", false), intruder)
	expect_status(t, resp, 201, "same slug, other owner")
}

// ── Installs and the effective set (ticket T2b) ─────────────────────────────

// skills_seed_targets gives `username` an agent (worker template) and a project.
@(private = "file")
skills_seed_targets :: proc(t: ^testing.T, f: ^Skills_Fixture, username, agent_id, project_id: string) {
	owner := domain.User_ID(skills_user_id(t, f, username))
	_, a_ok, a_err := iface.agent_save(&f.agents_repo, domain.Agent{agent_id = agent_id, owner_user_id = owner, name = agent_id, slug = agent_id, template_id = domain.TEMPLATE_WORKER_ID, state = .Active})
	testing.expectf(t, a_ok, "agent save: %v", a_err)
	_, p_ok, p_err := iface.project_save(&f.projects_repo, domain.Project{project_id = domain.Project_ID(project_id), owner_user_id = owner, name = project_id, slug = project_id})
	testing.expectf(t, p_ok, "project save: %v", p_err)
}

// skills_install_id extracts the first install_id from a response body.
@(private = "file")
skills_install_id :: proc(body: string) -> string {
	key :: `"install_id":"`
	at := strings.index(body, key)
	if at < 0 do return ""
	rest := body[at + len(key):]
	end := strings.index_byte(rest, '"')
	return rest[:end] if end >= 0 else ""
}

@(test)
test_skill_installs_rest_routes :: proc(t: ^testing.T) {
	f := setup_skills_fixture(t)
	defer teardown_skills_fixture(f)
	me :: "skills_installer"
	skills_seed_targets(t, f, me, "agt_inst_me", "proj_inst_me")
	resp := skills_call(f, create_skill_handler, "POST", "/api/v1/skills", "", skills_create_body("tool", false), me)
	expect_status(t, resp, 201, "create")

	// PUT creates (201), then updates the same row (200).
	resp = skills_call(f, put_skill_install_handler, "PUT", "/api/v1/skill-installs", "", `{"slug":"tool","scope_kind":"global"}`, me)
	expect_status(t, resp, 201, "install globally")
	testing.expect(t, strings.contains(resp.body, `"enabled":true`) && strings.contains(resp.body, `"scope_kind":"global"`), resp.body)
	global_id := strings.clone(skills_install_id(resp.body), context.temp_allocator)
	resp = skills_call(f, put_skill_install_handler, "PUT", "/api/v1/skill-installs", "", `{"slug":"tool","scope_kind":"global","pinned_revision":1}`, me)
	expect_status(t, resp, 200, "update the global install")
	testing.expect(t, skills_install_id(resp.body) == global_id && strings.contains(resp.body, `"pinned_revision":1`), resp.body)

	// An agent exclusion and a project install.
	resp = skills_call(f, put_skill_install_handler, "PUT", "/api/v1/skill-installs", "", `{"slug":"tool","scope_kind":"agent","scope_id":"agt_inst_me","enabled":false}`, me)
	expect_status(t, resp, 201, "agent exclusion")
	resp = skills_call(f, put_skill_install_handler, "PUT", "/api/v1/skill-installs", "", `{"slug":"tool","scope_kind":"project","scope_id":"proj_inst_me"}`, me)
	expect_status(t, resp, 201, "project install")

	resp = skills_call(f, list_skill_installs_handler, "GET", "/api/v1/skill-installs", "skill=tool", "", me)
	expect_status(t, resp, 200, "list by skill")
	testing.expect(t, strings.count(resp.body, `"install_id":`) == 3, resp.body)
	resp = skills_call(f, list_skill_installs_handler, "GET", "/api/v1/skill-installs", "scope_kind=agent&scope_id=agt_inst_me", "", me)
	expect_status(t, resp, 200, "list by scope")
	testing.expect(t, strings.count(resp.body, `"install_id":`) == 1 && strings.contains(resp.body, `"enabled":false`), resp.body)
	resp = skills_call(f, list_skill_installs_handler, "GET", "/api/v1/skill-installs", "scope_kind=bridge", "", me)
	expect_status(t, resp, 400, "unknown scope kind")
	resp = skills_call(f, list_skill_installs_handler, "GET", "/api/v1/skill-installs", "skill=missing", "", me)
	expect_status(t, resp, 404, "unknown skill")

	// The detail view carries the installs.
	resp = skills_call(f, skill_detail_handler, "GET", "/api/v1/skills/tool", "", "", me)
	expect_status(t, resp, 200, "detail")
	testing.expect(t, strings.count(resp.body, `"install_id":`) == 3, resp.body)

	// The effective set: built-ins delivered; "tool" excluded by the agent install.
	resp = skills_call(f, skill_effective_handler, "GET", "/api/v1/skill-effective", "agent_id=agt_inst_me&project_id=proj_inst_me", "", me)
	expect_status(t, resp, 200, "effective")
	builtin := contracts.AGENT_SCAFFOLD_SKILLS[0].slug
	testing.expect(t, strings.contains(resp.body, fmt.tprintf(`"slug":"%s","skill_id":"","source":"builtin"`, builtin)), resp.body)
	testing.expect(t, strings.contains(resp.body, `"slug":"tool"`) && strings.contains(resp.body, `"delivered":false`), resp.body)
	testing.expect(t, strings.contains(resp.body, fmt.tprintf(`"template_id":"%s"`, domain.TEMPLATE_WORKER_ID)), resp.body)
	resp = skills_call(f, skill_effective_handler, "GET", "/api/v1/skill-effective", "", "", me)
	expect_status(t, resp, 400, "agent_id required")

	// Read-only sources and malformed bodies.
	resp = skills_call(f, put_skill_install_handler, "PUT", "/api/v1/skill-installs", "", fmt.tprintf(`{{"slug":"%s","scope_kind":"global"}}`, builtin), me)
	expect_status(t, resp, 403, "built-in install")
	testing.expect(t, strings.contains(resp.body, domain.SKILL_ERROR_READ_ONLY), resp.body)
	resp = skills_call(f, put_skill_install_handler, "PUT", "/api/v1/skill-installs", "", `{"slug":"mem-abc","scope_kind":"global"}`, me)
	expect_status(t, resp, 403, "memory install")
	testing.expect(t, strings.contains(resp.body, domain.SKILL_ERROR_READ_ONLY), resp.body)
	resp = skills_call(f, put_skill_install_handler, "PUT", "/api/v1/skill-installs", "", `{"slug":"tool","scope_kind":"global","enabled":"yes"}`, me)
	expect_status(t, resp, 400, "non-boolean enabled")
	resp = skills_call(f, put_skill_install_handler, "PUT", "/api/v1/skill-installs", "", `{"slug":"tool","scope_kind":"global","pinned_revision":-1}`, me)
	expect_status(t, resp, 400, "negative pin")
	resp = skills_call(f, put_skill_install_handler, "PUT", "/api/v1/skill-installs", "", `{"slug":"tool","scope_kind":"global","pinned_revision":9}`, me)
	expect_status(t, resp, 400, "pin past the current revision")
	resp = skills_call(f, put_skill_install_handler, "PUT", "/api/v1/skill-installs", "", `{"slug":"tool"}`, me)
	expect_status(t, resp, 400, "scope_kind required")

	// Create and install in one call; a bad install creates nothing.
	resp = skills_call(f, create_skill_handler, "POST", "/api/v1/skills", "", `{"slug":"bundled","body":"b","install":{"scope_kind":"agent","scope_id":"agt_missing"}}`, me)
	expect_status(t, resp, 404, "create with a bad install target")
	resp = skills_call(f, skill_detail_handler, "GET", "/api/v1/skills/bundled", "", "", me)
	expect_status(t, resp, 404, "nothing was created")
	resp = skills_call(f, create_skill_handler, "POST", "/api/v1/skills", "", `{"slug":"bundled","body":"b","install":{"scope_kind":"agent","scope_id":"agt_inst_me"}}`, me)
	expect_status(t, resp, 201, "create with install")
	testing.expect(t, strings.contains(resp.body, `"scope_id":"agt_inst_me"`) && strings.contains(resp.body, `"slug":"bundled"`), resp.body)
	resp = skills_call(f, skill_effective_handler, "GET", "/api/v1/skill-effective", "agent_id=agt_inst_me", "", me)
	testing.expect(t, strings.contains(resp.body, `"slug":"bundled","skill_id":"skl_`), resp.body)

	// Uninstall, then a second delete is 404.
	path := fmt.tprintf("/api/v1/skill-installs/%s", global_id)
	resp = skills_call(f, delete_skill_install_handler, "DELETE", path, "", "", me)
	expect_status(t, resp, 200, "uninstall")
	testing.expect(t, skills_install_id(resp.body) == global_id, resp.body)
	resp = skills_call(f, delete_skill_install_handler, "DELETE", path, "", "", me)
	expect_status(t, resp, 404, "uninstall twice")
}

@(test)
test_skill_installs_rest_cross_owner_denied :: proc(t: ^testing.T) {
	f := setup_skills_fixture(t)
	defer teardown_skills_fixture(f)
	owner :: "skills_inst_owner"
	intruder :: "skills_inst_intruder"
	skills_seed_targets(t, f, owner, "agt_inst_owner", "proj_inst_owner")
	skills_seed_targets(t, f, intruder, "agt_inst_intruder", "proj_inst_intruder")
	resp := skills_call(f, create_skill_handler, "POST", "/api/v1/skills", "", skills_create_body("owned", false), owner)
	expect_status(t, resp, 201, "owner create")
	resp = skills_call(f, put_skill_install_handler, "PUT", "/api/v1/skill-installs", "", `{"slug":"owned","scope_kind":"agent","scope_id":"agt_inst_owner"}`, owner)
	expect_status(t, resp, 201, "owner install")
	owner_install := strings.clone(skills_install_id(resp.body), context.temp_allocator)
	resp = skills_call(f, create_skill_handler, "POST", "/api/v1/skills", "", skills_create_body("mine", false), intruder)
	expect_status(t, resp, 201, "intruder create")

	// The owner's skill, agent, project and install are invisible to the intruder.
	resp = skills_call(f, put_skill_install_handler, "PUT", "/api/v1/skill-installs", "", `{"slug":"owned","scope_kind":"global"}`, intruder)
	expect_status(t, resp, 404, "install another owner's skill")
	resp = skills_call(f, put_skill_install_handler, "PUT", "/api/v1/skill-installs", "", `{"slug":"mine","scope_kind":"agent","scope_id":"agt_inst_owner"}`, intruder)
	expect_status(t, resp, 404, "target another owner's agent")
	resp = skills_call(f, put_skill_install_handler, "PUT", "/api/v1/skill-installs", "", `{"slug":"mine","scope_kind":"project","scope_id":"proj_inst_owner"}`, intruder)
	expect_status(t, resp, 404, "target another owner's project")
	resp = skills_call(f, create_skill_handler, "POST", "/api/v1/skills", "", `{"slug":"sneaky","body":"b","install":{"scope_kind":"agent","scope_id":"agt_inst_owner"}}`, intruder)
	expect_status(t, resp, 404, "create with an install on another owner's agent")
	resp = skills_call(f, delete_skill_install_handler, "DELETE", fmt.tprintf("/api/v1/skill-installs/%s", owner_install), "", "", intruder)
	expect_status(t, resp, 404, "delete another owner's install")
	resp = skills_call(f, list_skill_installs_handler, "GET", "/api/v1/skill-installs", "", "", intruder)
	expect_status(t, resp, 200, "intruder list")
	testing.expect(t, !strings.contains(resp.body, owner_install), resp.body)
	resp = skills_call(f, list_skill_installs_handler, "GET", "/api/v1/skill-installs", "skill=owned", "", intruder)
	expect_status(t, resp, 404, "list another owner's skill")
	resp = skills_call(f, skill_effective_handler, "GET", "/api/v1/skill-effective", "agent_id=agt_inst_owner", "", intruder)
	expect_status(t, resp, 404, "effective set of another owner's agent")
	resp = skills_call(f, skill_effective_handler, "GET", "/api/v1/skill-effective", "agent_id=agt_inst_intruder&project_id=proj_inst_owner", "", intruder)
	expect_status(t, resp, 404, "effective set in another owner's project")

	// The owner's install survived every attempt.
	resp = skills_call(f, list_skill_installs_handler, "GET", "/api/v1/skill-installs", "skill=owned", "", owner)
	testing.expect(t, strings.contains(resp.body, owner_install), resp.body)
}
