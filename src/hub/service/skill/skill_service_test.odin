package skill

import "core:fmt"
import "core:strings"
import "core:testing"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import platform "odin_test:hub/platform"
import iface "odin_test:hub/repository/iface"
import sqlite "odin_test:hub/repository/sqlite"
import vault "odin_test:lib/vault"

// Fake vault directory: only `enrolled` owns a vault, so every other owner is
// in the vaultless (plaintext-allowed) mode.
@(private = "file")
Fake_Vault :: struct {
	enrolled: string,
	fail:     bool,
}

@(private = "file")
fake_vault_get_directory :: proc(ctx: rawptr, user_id: string) -> (domain.Vault_Directory, bool, domain.Domain_Error) {
	f := (^Fake_Vault)(ctx)
	if f.fail do return {}, false, domain.domain_error(.Internal_Error, "vault directory unavailable")
	if user_id == f.enrolled do return domain.Vault_Directory{user_id = user_id, current_epoch = 1}, true, {}
	return {}, false, {}
}

@(private = "file")
Fixture :: struct {
	conn:         sqlite.Conn,
	skills_impl:  sqlite.Skill_Repo_SQLite,
	skills:       iface.Skill_Repository,
	content_impl: sqlite.Content_Repo_SQLite,
	content:      iface.Content_Repository,
	fake_vault:   Fake_Vault,
	vault_repo:   iface.Vault_Directory_Repository,
	clock:        platform.Clock,
	ids:          platform.ID_Generator,
	svc:          Skill_Service,
}

@(private = "file")
setup :: proc(t: ^testing.T) -> ^Fixture {
	f := new(Fixture)
	conn, open_ok, _ := sqlite.open(":memory:")
	testing.expect(t, open_ok, "sqlite open")
	f.conn = conn
	mig_ok, _ := sqlite.run_migrations(&f.conn)
	testing.expect(t, mig_ok, "migrations")
	f.skills = sqlite.new_skill_repository(&f.skills_impl, &f.conn)
	f.content = sqlite.new_content_repository(&f.content_impl, &f.conn)
	f.fake_vault = Fake_Vault{enrolled = "owner_sealed"}
	f.vault_repo = iface.Vault_Directory_Repository{ctx = rawptr(&f.fake_vault), get_directory = fake_vault_get_directory}
	f.clock = platform.real_clock()
	f.ids = platform.real_id_generator()
	f.svc = new_skill_service(&f.skills, &f.content, &f.vault_repo, &f.clock, &f.ids)
	return f
}

@(private = "file")
teardown :: proc(f: ^Fixture) {
	sqlite.close(&f.conn)
	free(f)
}

@(private = "file")
user :: proc(id: string) -> contracts.Auth_Context {
	return contracts.Auth_Context{kind = .Session, user_id = id}
}

// sealed returns a well-formed vault:v2 envelope of plaintext.
sealed :: proc(plaintext: string) -> string {
	key: [vault.KEY_BYTES]byte
	for i in 0 ..< len(key) do key[i] = u8(i + 1)
	vid := vault.Vault_Id{1, 2, 3, 4, 5, 6, 7, 8}
	token, ok := vault.seal_with_key(transmute([]byte)plaintext, key[:], vid, 1, context.temp_allocator)
	assert(ok, "seal")
	return token
}

@(private = "file")
sealed_input :: proc(slug: string) -> Skill_Write_Input {
	return Skill_Write_Input{
		slug = slug, title = sealed("Title"), description = sealed("When to use"), body = sealed("# Body"),
		has_title = true, has_description = true, has_body = true,
	}
}

@(private = "file")
expect_detail_code :: proc(t: ^testing.T, err: domain.Domain_Error, code: domain.Error_Code, detail: string, loc := #caller_location) {
	testing.expect_value(t, err.code, code, loc = loc)
	testing.expectf(t, strings.contains(err.details_json, detail), "details %q should carry %q", err.details_json, detail, loc = loc)
}

@(test)
test_skill_create_validates_slug_and_reserved_names :: proc(t: ^testing.T) {
	f := setup(t)
	defer teardown(f)
	auth := user("owner_plain")
	for bad in ([]string{"", "Release", "a_b", "a/b", "../x", strings.repeat("a", 65, context.temp_allocator)}) {
		_, ok, err := create_skill(&f.svc, auth, Skill_Write_Input{slug = bad, body = "x", has_body = true})
		testing.expectf(t, !ok, "slug %q must be refused", bad)
		expect_detail_code(t, err, .Validation_Failed, domain.SKILL_ERROR_SLUG_INVALID)
	}
	builtin := contracts.AGENT_SCAFFOLD_SKILLS[0].slug
	for reserved in ([]string{builtin, "mem-anything"}) {
		_, ok, err := create_skill(&f.svc, auth, Skill_Write_Input{slug = reserved, body = "x", has_body = true})
		testing.expectf(t, !ok, "reserved %q must be refused", reserved)
		expect_detail_code(t, err, .Conflict, domain.SKILL_ERROR_SLUG_TAKEN)
	}
	_, ok, err := create_skill(&f.svc, auth, Skill_Write_Input{slug = "x", source = "memory", body = "x", has_body = true})
	testing.expect(t, !ok && err.code == .Validation_Failed, "source memory is set only by conversion")
	_, ok, err = create_skill(&f.svc, auth, Skill_Write_Input{slug = "x", body = "  ", has_body = true})
	testing.expect(t, !ok && err.code == .Validation_Failed, "empty body refused")

	_, ok, err = create_skill(&f.svc, auth, Skill_Write_Input{slug = "release-checklist", body = "plain", has_body = true})
	testing.expect(t, ok, "vaultless owner may write plaintext")
	_, ok, err = create_skill(&f.svc, auth, Skill_Write_Input{slug = "release-checklist", body = "plain", has_body = true})
	testing.expect(t, !ok, "duplicate slug refused")
	expect_detail_code(t, err, .Conflict, domain.SKILL_ERROR_SLUG_TAKEN)
	// Slugs are per owner.
	_, ok, _ = create_skill(&f.svc, user("owner_other"), Skill_Write_Input{slug = "release-checklist", body = "plain", has_body = true})
	testing.expect(t, ok, "another owner may reuse a slug")
}

@(test)
test_skill_sealing_enforced_for_enrolled_owner :: proc(t: ^testing.T) {
	f := setup(t)
	defer teardown(f)
	auth := user("owner_sealed")
	cases := [?]Skill_Write_Input{
		{slug = "a", title = "plain title", body = sealed("b"), has_title = true, has_body = true},
		{slug = "a", description = "plain", body = sealed("b"), has_description = true, has_body = true},
		{slug = "a", body = "plain body", has_body = true},
		{slug = "a", body = sealed("b"), files = `[{"path":"x","content":"y"}]`, has_body = true, has_files = true},
		{slug = "a", body = strings.concatenate({sealed("b"), " trailing"}, context.temp_allocator), has_body = true},
	}
	for c in cases {
		_, ok, err := create_skill(&f.svc, auth, c)
		testing.expect(t, !ok, "unsealed field refused")
		expect_detail_code(t, err, .Validation_Failed, domain.SKILL_ERROR_NOT_SEALED)
	}
	detail, ok, err := create_skill(&f.svc, auth, sealed_input("a"))
	testing.expectf(t, ok, "sealed create: %v", err)
	testing.expect_value(t, detail.revision, i64(1))

	// A vault directory error fails closed (sealing enforced).
	f.fake_vault.fail = true
	_, ok, err = create_skill(&f.svc, user("owner_plain"), Skill_Write_Input{slug = "b", body = "plain", has_body = true})
	testing.expect(t, !ok, "directory error enforces sealing")
	expect_detail_code(t, err, .Validation_Failed, domain.SKILL_ERROR_NOT_SEALED)
}

@(test)
test_skill_revisions_blob_hash_and_expected_revision :: proc(t: ^testing.T) {
	f := setup(t)
	defer teardown(f)
	auth := user("owner_sealed")
	created, ok, _ := create_skill(&f.svc, auth, sealed_input("deploy"))
	testing.expect(t, ok, "create")
	testing.expect(t, strings.has_prefix(created.blob_hash, "sha256:"), "blob hash format")
	rev1 := domain.Skill_Revision{revision = 1, title = created.title, description = created.description, body = created.body}
	testing.expect_value(t, created.blob_hash, catalog_blob_hash(created.skill_id, "deploy", rev1, context.temp_allocator))

	err: domain.Domain_Error
	_, ok, err = update_skill(&f.svc, auth, "deploy", Skill_Write_Input{body = sealed("v2"), has_body = true})
	testing.expect(t, !ok && err.code == .Validation_Failed, "expected_revision is required")
	_, ok, err = update_skill(&f.svc, auth, "deploy", Skill_Write_Input{body = sealed("v2"), has_body = true, expected_revision = 7, has_expected_revision = true})
	testing.expect(t, !ok, "stale expected_revision refused")
	expect_detail_code(t, err, .Conflict, domain.SKILL_ERROR_REVISION_CONFLICT)

	body2 := sealed("v2")
	updated, upd_ok, upd_err := update_skill(&f.svc, auth, "deploy", Skill_Write_Input{body = body2, has_body = true, expected_revision = 1, has_expected_revision = true})
	testing.expectf(t, upd_ok, "update: %v", upd_err)
	testing.expect_value(t, updated.revision, i64(2))
	testing.expect_value(t, updated.current_revision, i64(2))
	testing.expect_value(t, updated.body, body2)
	testing.expect_value(t, updated.title, created.title) // absent field kept
	testing.expect(t, updated.blob_hash != created.blob_hash, "a new revision has a new hash")

	// A no-op edit creates no revision.
	same, same_ok, _ := update_skill(&f.svc, auth, "deploy", Skill_Write_Input{body = body2, has_body = true, expected_revision = 2, has_expected_revision = true})
	testing.expect(t, same_ok && same.revision == 2, "no-op edit keeps revision")

	// Revision 1 stays readable and immutable.
	old, old_ok, _ := get_skill(&f.svc, auth, "deploy", 1)
	testing.expect(t, old_ok, "old revision readable")
	testing.expect_value(t, old.body, created.body)
	testing.expect_value(t, old.blob_hash, created.blob_hash)
	revs, revs_err := list_skill_revisions(&f.svc, auth, "deploy")
	testing.expect_value(t, revs_err.code, domain.Error_Code.None)
	testing.expect_value(t, len(revs), 2)
	if len(revs) == 2 {
		testing.expect_value(t, revs[0].revision, i64(2))
		testing.expect_value(t, revs[1].blob_hash, created.blob_hash)
	}

	// Edits stay sealed.
	_, ok, err = update_skill(&f.svc, auth, "deploy", Skill_Write_Input{title = "plain", has_title = true, expected_revision = 2, has_expected_revision = true})
	testing.expect(t, !ok, "unsealed edit refused")
	expect_detail_code(t, err, .Validation_Failed, domain.SKILL_ERROR_NOT_SEALED)
}

@(test)
test_skill_read_only_sources_and_cross_owner :: proc(t: ^testing.T) {
	f := setup(t)
	defer teardown(f)
	owner := user("owner_plain")
	builtin := contracts.AGENT_SCAFFOLD_SKILLS[0]
	detail, ok, _ := get_skill(&f.svc, owner, builtin.slug)
	testing.expect(t, ok, "built-in detail")
	testing.expect_value(t, detail.content, builtin.content)
	testing.expect_value(t, detail.source, "builtin")

	in_ := Skill_Write_Input{body = "x", has_body = true, expected_revision = 1, has_expected_revision = true}
	err: domain.Domain_Error
	_, ok, err = update_skill(&f.svc, owner, builtin.slug, in_)
	testing.expect(t, !ok, "built-in is read-only")
	expect_detail_code(t, err, .Forbidden, domain.SKILL_ERROR_READ_ONLY)
	_, ok, err = archive_skill(&f.svc, owner, "mem-18eb56a59032c06b")
	testing.expect(t, !ok, "memory skill is read-only")
	expect_detail_code(t, err, .Forbidden, domain.SKILL_ERROR_READ_ONLY)

	_, ok, _ = create_skill(&f.svc, owner, Skill_Write_Input{slug = "mine", body = "x", has_body = true})
	testing.expect(t, ok, "create")
	other := user("owner_intruder")
	_, ok, err = get_skill(&f.svc, other, "mine")
	testing.expect(t, !ok && err.code == .Not_Found, "another owner cannot read it")
	_, ok, err = update_skill(&f.svc, other, "mine", in_)
	testing.expect(t, !ok && err.code == .Not_Found, "another owner cannot edit it")
	_, ok, err = archive_skill(&f.svc, other, "mine")
	testing.expect(t, !ok && err.code == .Not_Found, "another owner cannot archive it")

	agent := contracts.Auth_Context{kind = .Instance_Token, user_id = "owner_plain", agent_instance_id = "inst_x"}
	_, ok, err = create_skill(&f.svc, agent, Skill_Write_Input{slug = "agent-made", body = "x", has_body = true})
	testing.expect(t, !ok && err.code == .Forbidden, "agents cannot create catalog skills")
	_, ok, err = create_skill(&f.svc, contracts.Auth_Context{}, Skill_Write_Input{slug = "anon", body = "x", has_body = true})
	testing.expect(t, !ok && err.code == .Unauthenticated, "unauthenticated refused")
}

@(test)
test_skill_archive_restore_and_merged_list :: proc(t: ^testing.T) {
	f := setup(t)
	defer teardown(f)
	owner := user("owner_plain")
	now := platform.clock_now(&f.clock)
	_, saved, _ := iface.content_save_memory(&f.content, domain.Memory{
		memory_id = "mem_18eb56a59032c06b", owner_user_id = "owner_plain", type = .Skill, status = "active",
		title = "t", description = "d", body = "b", created_at = now, updated_at = now,
	})
	testing.expect(t, saved, "memory skill saved")
	_, saved, _ = iface.content_save_memory(&f.content, domain.Memory{
		memory_id = "mem_pending0000000001", owner_user_id = "owner_plain", type = .Skill, status = "pending",
		title = "t", description = "d", body = "b", created_at = now, updated_at = now,
	})
	for slug in ([]string{"zeta", "alpha"}) {
		_, ok, _ := create_skill(&f.svc, owner, Skill_Write_Input{slug = slug, body = "x", has_body = true})
		testing.expect(t, ok, "create")
	}
	archived, ok, _ := archive_skill(&f.svc, owner, "zeta")
	testing.expect(t, ok && archived.status == "archived", "archived")
	again, again_ok, _ := archive_skill(&f.svc, owner, "zeta")
	testing.expect(t, again_ok && again.status == "archived", "archive is idempotent")

	page, err := list_skills(&f.svc, owner, Skill_List_Input{limit = 500})
	testing.expect_value(t, err.code, domain.Error_Code.None)
	testing.expect_value(t, len(page.rows), len(contracts.AGENT_SCAFFOLD_SKILLS) + 1 + 2)
	for i in 1 ..< len(page.rows) do testing.expect(t, page.rows[i - 1].slug < page.rows[i].slug, "sorted by slug")
	found_memory := false
	for r in page.rows {
		if r.slug == "mem-18eb56a59032c06b" {
			found_memory = true
			testing.expect_value(t, r.source, "memory")
			testing.expect_value(t, r.source_ref, "mem_18eb56a59032c06b")
		}
		testing.expect(t, r.slug != "mem-pending0000000001", "pending memory is not a skill")
	}
	testing.expect(t, found_memory, "memory skill listed")

	only_archived, _ := list_skills(&f.svc, owner, Skill_List_Input{status = "archived"})
	testing.expect(t, len(only_archived.rows) == 1 && only_archived.rows[0].slug == "zeta", "status filter")
	only_user, _ := list_skills(&f.svc, owner, Skill_List_Input{source = "user"})
	testing.expect_value(t, len(only_user.rows), 2)
	only_builtin, _ := list_skills(&f.svc, owner, Skill_List_Input{source = "builtin"})
	testing.expect_value(t, len(only_builtin.rows), len(contracts.AGENT_SCAFFOLD_SKILLS))
	by_query, _ := list_skills(&f.svc, owner, Skill_List_Input{query = "alp"})
	testing.expect(t, len(by_query.rows) == 1 && by_query.rows[0].slug == "alpha", "slug query")
	// No catalog skill is installed yet (installs land in T2b).
	installed, _ := list_skills(&f.svc, owner, Skill_List_Input{installed = true, source = "user"})
	testing.expect_value(t, len(installed.rows), 0)
	_, bad_err := list_skills(&f.svc, owner, Skill_List_Input{source = "plugin"})
	testing.expect_value(t, bad_err.code, domain.Error_Code.Validation_Failed)

	// Keyset paging walks the whole merged list exactly once.
	seen := 0
	cursor := ""
	for {
		p, _ := list_skills(&f.svc, owner, Skill_List_Input{cursor = cursor, limit = 5})
		seen += len(p.rows)
		if !p.has_more do break
		testing.expect(t, p.next_cursor != "", "next cursor")
		cursor = p.next_cursor
	}
	testing.expect_value(t, seen, len(page.rows))

	restored, r_ok, _ := restore_skill(&f.svc, owner, "zeta")
	testing.expect(t, r_ok && restored.status == "active", "restored")
	_, missing, _ := restore_skill(&f.svc, owner, "nope")
	testing.expect(t, !missing, "unknown slug")
}

@(test)
test_skill_cap_per_owner :: proc(t: ^testing.T) {
	f := setup(t)
	defer teardown(f)
	owner := user("owner_cap")
	for i in 0 ..< contracts.SKILL_CATALOG_PER_OWNER_MAX {
		slug := fmt.tprintf("s-%d", i)
		_, ok, err := create_skill(&f.svc, owner, Skill_Write_Input{slug = slug, body = "x", has_body = true})
		if !ok {
			testing.expectf(t, false, "create %d failed: %v", i, err)
			return
		}
	}
	_, ok, err := create_skill(&f.svc, owner, Skill_Write_Input{slug = "one-too-many", body = "x", has_body = true})
	testing.expect(t, !ok, "cap enforced")
	expect_detail_code(t, err, .Conflict, domain.SKILL_ERROR_LIMIT)
	_, ok, _ = create_skill(&f.svc, user("owner_free"), Skill_Write_Input{slug = "one-too-many", body = "x", has_body = true})
	testing.expect(t, ok, "the cap is per owner")
}
