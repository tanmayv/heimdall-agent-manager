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

	resp = skills_call(f, create_skill_handler, "POST", "/api/v1/skills", "", `{"slug":"x","body":"b","install":{"scope_kind":"global"}}`, me)
	expect_status(t, resp, 501, "install on create is deferred to T2b")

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
