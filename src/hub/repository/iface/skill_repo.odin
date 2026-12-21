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

Skill_Repository :: struct {
	ctx:            rawptr,
	create:         Skill_Create_Proc,
	get_by_slug:    Skill_Get_By_Slug_Proc,
	list:           Skill_List_Proc,
	add_revision:   Skill_Add_Revision_Proc,
	set_status:     Skill_Set_Status_Proc,
	get_revision:   Skill_Get_Revision_Proc,
	list_revisions: Skill_List_Revisions_Proc,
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

skill_list_revisions :: proc(repo: ^Skill_Repository, owner_user_id: domain.User_ID, skill_id: string) -> ([]domain.Skill_Revision, domain.Domain_Error) {
	if repo == nil || repo.list_revisions == nil do return nil, skill_repo_missing()
	return repo.list_revisions(repo.ctx, owner_user_id, skill_id)
}
