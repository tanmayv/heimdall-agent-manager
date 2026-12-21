package iface

import domain "odin_test:hub/domain"

// Skill catalog repository (plan §2.3). Every write to skills and
// skill_revisions bumps bootcache.content_epoch so a cached bootstrap manifest
// is re-rendered (§4.1).

// Inserts the skill and its first revision in one transaction, refusing when the
// owner already holds max_per_owner catalog skills (Plan_Limit-style refusal with
// details code skill_limit_reached) or the slug is taken (slug_taken).
Skill_Create_Proc :: proc(ctx: rawptr, skill: domain.Skill, first: domain.Skill_Revision, max_per_owner: int) -> (domain.Skill, bool, domain.Domain_Error)
Skill_Get_By_Slug_Proc :: proc(ctx: rawptr, owner_user_id: domain.User_ID, slug: string) -> (domain.Skill, bool, domain.Domain_Error)
Skill_List_Proc :: proc(ctx: rawptr, filter: domain.Skill_Filter) -> ([]domain.Skill, domain.Domain_Error)
// Appends a revision when current_revision == expected_revision, and copies its
// title/description to the skills row; otherwise Conflict (revision_conflict).
Skill_Add_Revision_Proc :: proc(ctx: rawptr, write: domain.Skill_Revision_Write) -> (domain.Skill, bool, domain.Domain_Error)
Skill_Set_Status_Proc :: proc(ctx: rawptr, owner_user_id: domain.User_ID, skill_id, status, updated_at: string) -> (domain.Skill, bool, domain.Domain_Error)
Skill_Get_Revision_Proc :: proc(ctx: rawptr, owner_user_id: domain.User_ID, skill_id: string, revision: i64) -> (domain.Skill_Revision, bool, domain.Domain_Error)
Skill_List_Revisions_Proc :: proc(ctx: rawptr, owner_user_id: domain.User_ID, skill_id: string) -> ([]domain.Skill_Revision, domain.Domain_Error)
// The owner's revision whose blob_hash matches, with its skill's slug (§4.1:
// the Hub serves catalog blobs from the database). Not_Found otherwise.
Skill_Revision_By_Blob_Hash_Proc :: proc(ctx: rawptr, owner_user_id: domain.User_ID, blob_hash: string) -> (slug: string, rev: domain.Skill_Revision, found: bool, err: domain.Domain_Error)

// Installs (plan §2.3, §2.4). Every write bumps the content epoch.
// Upsert by (owner, skill_id, scope_kind, scope_id): an existing row keeps its
// install_id and created_at and takes the new enabled/pinned_revision.
// created reports whether a new row was inserted.
Skill_Install_Upsert_Proc :: proc(ctx: rawptr, install: domain.Skill_Install) -> (saved: domain.Skill_Install, created: bool, err: domain.Domain_Error)
Skill_Install_List_Proc :: proc(ctx: rawptr, filter: domain.Skill_Install_Filter) -> ([]domain.Skill_Install, domain.Domain_Error)
// Deletes the owner's install and returns the deleted row; Not_Found otherwise.
Skill_Install_Delete_Proc :: proc(ctx: rawptr, owner_user_id: domain.User_ID, install_id: string) -> (domain.Skill_Install, bool, domain.Domain_Error)
// Every install of an active skill whose scope is global or matches one of the
// set's non-empty ids. Resolution by specificity is the service's job.
Skill_Install_Candidates_Proc :: proc(ctx: rawptr, scopes: domain.Skill_Install_Scope_Set) -> ([]domain.Skill_Install_Candidate, domain.Domain_Error)

Skill_Repository :: struct {
	ctx:                rawptr,
	create:             Skill_Create_Proc,
	get_by_slug:        Skill_Get_By_Slug_Proc,
	list:               Skill_List_Proc,
	add_revision:       Skill_Add_Revision_Proc,
	set_status:         Skill_Set_Status_Proc,
	get_revision:       Skill_Get_Revision_Proc,
	list_revisions:     Skill_List_Revisions_Proc,
	revision_by_blob_hash: Skill_Revision_By_Blob_Hash_Proc,
	install_upsert:    Skill_Install_Upsert_Proc,
	install_list:       Skill_Install_List_Proc,
	install_delete:     Skill_Install_Delete_Proc,
	install_candidates: Skill_Install_Candidates_Proc,
}

skill_install_upsert :: proc(repo: ^Skill_Repository, install: domain.Skill_Install) -> (domain.Skill_Install, bool, domain.Domain_Error) {
	if repo == nil || repo.install_upsert == nil do return {}, false, skill_repo_missing()
	return repo.install_upsert(repo.ctx, install)
}

skill_install_list :: proc(repo: ^Skill_Repository, filter: domain.Skill_Install_Filter) -> ([]domain.Skill_Install, domain.Domain_Error) {
	if repo == nil || repo.install_list == nil do return nil, skill_repo_missing()
	return repo.install_list(repo.ctx, filter)
}

skill_install_delete :: proc(repo: ^Skill_Repository, owner_user_id: domain.User_ID, install_id: string) -> (domain.Skill_Install, bool, domain.Domain_Error) {
	if repo == nil || repo.install_delete == nil do return {}, false, skill_repo_missing()
	return repo.install_delete(repo.ctx, owner_user_id, install_id)
}

skill_install_candidates :: proc(repo: ^Skill_Repository, scopes: domain.Skill_Install_Scope_Set) -> ([]domain.Skill_Install_Candidate, domain.Domain_Error) {
	if repo == nil || repo.install_candidates == nil do return nil, skill_repo_missing()
	return repo.install_candidates(repo.ctx, scopes)
}

@(private = "file")
skill_repo_missing :: proc() -> domain.Domain_Error {
	return domain.domain_error(.Internal_Error, "skill repository is not configured")
}

skill_create :: proc(repo: ^Skill_Repository, skill: domain.Skill, first: domain.Skill_Revision, max_per_owner: int) -> (domain.Skill, bool, domain.Domain_Error) {
	if repo == nil || repo.create == nil do return {}, false, skill_repo_missing()
	return repo.create(repo.ctx, skill, first, max_per_owner)
}

skill_get_by_slug :: proc(repo: ^Skill_Repository, owner_user_id: domain.User_ID, slug: string) -> (domain.Skill, bool, domain.Domain_Error) {
	if repo == nil || repo.get_by_slug == nil do return {}, false, skill_repo_missing()
	return repo.get_by_slug(repo.ctx, owner_user_id, slug)
}

skill_list :: proc(repo: ^Skill_Repository, filter: domain.Skill_Filter) -> ([]domain.Skill, domain.Domain_Error) {
	if repo == nil || repo.list == nil do return nil, skill_repo_missing()
	return repo.list(repo.ctx, filter)
}

skill_add_revision :: proc(repo: ^Skill_Repository, write: domain.Skill_Revision_Write) -> (domain.Skill, bool, domain.Domain_Error) {
	if repo == nil || repo.add_revision == nil do return {}, false, skill_repo_missing()
	return repo.add_revision(repo.ctx, write)
}

skill_set_status :: proc(repo: ^Skill_Repository, owner_user_id: domain.User_ID, skill_id, status, updated_at: string) -> (domain.Skill, bool, domain.Domain_Error) {
	if repo == nil || repo.set_status == nil do return {}, false, skill_repo_missing()
	return repo.set_status(repo.ctx, owner_user_id, skill_id, status, updated_at)
}

skill_get_revision :: proc(repo: ^Skill_Repository, owner_user_id: domain.User_ID, skill_id: string, revision: i64) -> (domain.Skill_Revision, bool, domain.Domain_Error) {
	if repo == nil || repo.get_revision == nil do return {}, false, skill_repo_missing()
	return repo.get_revision(repo.ctx, owner_user_id, skill_id, revision)
}

skill_revision_by_blob_hash :: proc(repo: ^Skill_Repository, owner_user_id: domain.User_ID, blob_hash: string) -> (string, domain.Skill_Revision, bool, domain.Domain_Error) {
	if repo == nil || repo.revision_by_blob_hash == nil do return "", {}, false, skill_repo_missing()
	return repo.revision_by_blob_hash(repo.ctx, owner_user_id, blob_hash)
}

skill_list_revisions :: proc(repo: ^Skill_Repository, owner_user_id: domain.User_ID, skill_id: string) -> ([]domain.Skill_Revision, domain.Domain_Error) {
	if repo == nil || repo.list_revisions == nil do return nil, skill_repo_missing()
	return repo.list_revisions(repo.ctx, owner_user_id, skill_id)
}
