package iface

import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"

// Provider Group storage (REQ-PG-1, REQ-PG-4). Every group read and write is
// owner-scoped; usage rows are keyed by group id and are only reached after
// the service has loaded the group for its owner. Returned records and their
// strings belong to the caller (context.allocator).
Provider_Group_Create_Proc :: proc(ctx: rawptr, group: domain.Provider_Group) -> domain.Domain_Error
Provider_Group_Get_Proc :: proc(ctx: rawptr, owner_user_id, provider_group_id: string) -> (domain.Provider_Group, bool, domain.Domain_Error)
Provider_Group_List_Proc :: proc(ctx: rawptr, owner_user_id: string) -> ([dynamic]domain.Provider_Group, domain.Domain_Error)
// update replaces name, description, strategy and the whole entry list when the
// stored revision equals expected_revision, and returns the new revision.
// Conflict (cause provider_group_revision_conflict) on a stale revision,
// Not_Found when the owner has no such group.
Provider_Group_Update_Proc :: proc(ctx: rawptr, group: domain.Provider_Group, expected_revision: i64) -> (i64, domain.Domain_Error)
// delete removes the group, its entries and usage; expected_revision 0 skips the check.
Provider_Group_Delete_Proc :: proc(ctx: rawptr, owner_user_id, provider_group_id: string, expected_revision: i64) -> (bool, domain.Domain_Error)
Provider_Group_Usage_List_Proc :: proc(ctx: rawptr, provider_group_id, bridge_id: string) -> ([dynamic]domain.Provider_Group_Usage, domain.Domain_Error)
// usage_record marks entry used on bridge_id at used_at: use_count + 1 and the
// next per-(group, bridge) rr_seq.
Provider_Group_Usage_Record_Proc :: proc(ctx: rawptr, provider_group_id, bridge_id: string, entry: contracts.Provider_Group_Entry, used_at: string) -> domain.Domain_Error

Provider_Group_Repository :: struct {
	ctx:          rawptr,
	create:       Provider_Group_Create_Proc,
	get:          Provider_Group_Get_Proc,
	list:         Provider_Group_List_Proc,
	update:       Provider_Group_Update_Proc,
	delete:       Provider_Group_Delete_Proc,
	usage_list:   Provider_Group_Usage_List_Proc,
	usage_record: Provider_Group_Usage_Record_Proc,
}

@(private = "file")
provider_group_repo_missing :: proc() -> domain.Domain_Error {
	return domain.domain_error(.Internal_Error, "provider group repository is not configured")
}

provider_group_create :: proc(repo: ^Provider_Group_Repository, group: domain.Provider_Group) -> domain.Domain_Error {
	if repo == nil || repo.create == nil do return provider_group_repo_missing()
	return repo.create(repo.ctx, group)
}

provider_group_get :: proc(repo: ^Provider_Group_Repository, owner_user_id, provider_group_id: string) -> (domain.Provider_Group, bool, domain.Domain_Error) {
	if repo == nil || repo.get == nil do return {}, false, provider_group_repo_missing()
	return repo.get(repo.ctx, owner_user_id, provider_group_id)
}

provider_group_list :: proc(repo: ^Provider_Group_Repository, owner_user_id: string) -> ([dynamic]domain.Provider_Group, domain.Domain_Error) {
	if repo == nil || repo.list == nil do return nil, provider_group_repo_missing()
	return repo.list(repo.ctx, owner_user_id)
}

provider_group_update :: proc(repo: ^Provider_Group_Repository, group: domain.Provider_Group, expected_revision: i64) -> (i64, domain.Domain_Error) {
	if repo == nil || repo.update == nil do return 0, provider_group_repo_missing()
	return repo.update(repo.ctx, group, expected_revision)
}

provider_group_delete :: proc(repo: ^Provider_Group_Repository, owner_user_id, provider_group_id: string, expected_revision: i64 = 0) -> (bool, domain.Domain_Error) {
	if repo == nil || repo.delete == nil do return false, provider_group_repo_missing()
	return repo.delete(repo.ctx, owner_user_id, provider_group_id, expected_revision)
}

provider_group_usage_list :: proc(repo: ^Provider_Group_Repository, provider_group_id, bridge_id: string) -> ([dynamic]domain.Provider_Group_Usage, domain.Domain_Error) {
	if repo == nil || repo.usage_list == nil do return nil, provider_group_repo_missing()
	return repo.usage_list(repo.ctx, provider_group_id, bridge_id)
}

provider_group_usage_record :: proc(repo: ^Provider_Group_Repository, provider_group_id, bridge_id: string, entry: contracts.Provider_Group_Entry, used_at: string) -> domain.Domain_Error {
	if repo == nil || repo.usage_record == nil do return provider_group_repo_missing()
	return repo.usage_record(repo.ctx, provider_group_id, bridge_id, entry, used_at)
}
