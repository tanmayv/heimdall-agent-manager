package content

import "core:strings"
import "core:testing"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"

// REQ-ART-V2/V4 service rules: validation before any write, REQ-ART-1 size
// bound on version payloads, author attribution and the storage check handoff.

@(private = "file")
Version_Store :: struct {
	writes:     int,
	last:       domain.Artifact_Version_Write,
	had_check:  bool,
}

@(private = "file")
fake_save_version :: proc(ctx: rawptr, w: domain.Artifact_Version_Write, check: iface.Storage_Check) -> (domain.Artifact, domain.Artifact_Version, domain.Domain_Error) {
	s := (^Version_Store)(ctx)
	s.writes += 1
	s.last = w
	s.had_check = check.check != nil
	return domain.Artifact{artifact_id = w.artifact_id, current_version = 2, version_count = 2}, domain.Artifact_Version{artifact_id = w.artifact_id, version_no = 2, rollback_of = w.rollback_of}, {}
}

@(private = "file")
version_check :: proc(ctx: rawptr, owner: string, after: int) -> domain.Domain_Error { return {} }

@(test)
test_create_artifact_version_validates_before_writing :: proc(t: ^testing.T) {
	store: Version_Store
	repo := iface.Content_Repository{ctx = &store, save_artifact_version = fake_save_version}
	svc := new_content_service(&repo, nil, nil, nil, nil, nil, nil)
	svc.storage_check = {check = version_check}
	auth := contracts.Auth_Context{user_id = "user_1"}
	author := artifact_author_agent("agt_1", "inst_1")

	_, _, err := create_artifact_version(&svc, auth, "art_1", {content = "x"}, author)
	testing.expect_value(t, err.code, domain.Error_Code.Validation_Failed) // base_version required
	_, _, err = create_artifact_version(&svc, auth, "", {base_version = 1, content = "x"}, author)
	testing.expect_value(t, err.code, domain.Error_Code.Validation_Failed)
	// REQ-ART-1: the 15 MiB decoded bound applies to every version.
	too_big := strings.repeat("a", ARTIFACT_MAX_BYTES + 1, context.temp_allocator)
	_, _, err = create_artifact_version(&svc, auth, "art_1", {base_version = 1, content = too_big}, author)
	testing.expect_value(t, err.code, domain.Error_Code.Validation_Failed)
	_, _, err = create_artifact_version(&svc, auth, "art_1", {base_version = 1, content = "x", change_summary = strings.repeat("s", ARTIFACT_CHANGE_SUMMARY_MAX_BYTES + 1, context.temp_allocator)}, author)
	testing.expect_value(t, err.code, domain.Error_Code.Validation_Failed)
	_, _, err = create_artifact_version(&svc, auth, "art_1", {base_version = 1, content = "x", mime = strings.repeat("m", ARTIFACT_VERSION_FIELD_MAX_BYTES + 1, context.temp_allocator)}, author)
	testing.expect_value(t, err.code, domain.Error_Code.Validation_Failed)
	testing.expect_value(t, store.writes, 0)

	exact := strings.repeat("a", ARTIFACT_MAX_BYTES, context.temp_allocator)
	_, v, ok_err := create_artifact_version(&svc, auth, "art_1", {base_version = 1, content = exact, content_type = "text/markdown", change_summary = "vault:v2:sealed"}, author)
	testing.expect_value(t, ok_err.code, domain.Error_Code.None)
	testing.expect_value(t, v.version_no, 2)
	testing.expect_value(t, store.writes, 1)
	testing.expect_value(t, store.last.owner_user_id, domain.User_ID("user_1"))
	testing.expect_value(t, store.last.base_version, 1)
	testing.expect_value(t, store.last.mime, "text/markdown") // filled from content_type
	testing.expect_value(t, store.last.author_kind, "agent")
	testing.expect_value(t, store.last.author_id, "agt_1")
	testing.expect_value(t, store.last.author_instance_id, "inst_1")
	testing.expect(t, store.had_check, "the storage.artifacts check reaches the repository")

	// Rollback: target required, base optional (0), payload never taken from input.
	_, _, err = rollback_artifact(&svc, auth, "art_1", 0, 0, "", author)
	testing.expect_value(t, err.code, domain.Error_Code.Validation_Failed)
	_, _, err = rollback_artifact(&svc, auth, "art_1", 1, -1, "", author)
	testing.expect_value(t, err.code, domain.Error_Code.Validation_Failed)
	_, v, err = rollback_artifact(&svc, auth, "art_1", 1, 0, "", artifact_author_user(auth))
	testing.expect_value(t, err.code, domain.Error_Code.None)
	testing.expect_value(t, store.last.rollback_of, 1)
	testing.expect_value(t, store.last.content, "")
	testing.expect_value(t, store.last.author_kind, "user")
	testing.expect_value(t, store.last.author_id, "user_1")

	// Reads validate their numbers; a repository without versions says so.
	_, err = get_artifact_version(&svc, auth, "art_1", -1, true)
	testing.expect_value(t, err.code, domain.Error_Code.Validation_Failed)
	_, err = get_artifact_version(&svc, auth, "art_1", 1, true)
	testing.expect_value(t, err.code, domain.Error_Code.Not_Implemented)
	_, err = list_artifact_versions(&svc, auth, "art_1", -1, 10)
	testing.expect_value(t, err.code, domain.Error_Code.Validation_Failed)
	// Unauthenticated callers are refused before anything else.
	_, _, err = create_artifact_version(&svc, {}, "art_1", {base_version = 1, content = "x"}, author)
	testing.expect(t, err.code != .None)
	testing.expect_value(t, store.writes, 2)
}
