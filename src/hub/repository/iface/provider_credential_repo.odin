package iface

import domain "odin_test:hub/domain"

// Sealed provider credentials (migration 398). Ciphertext only; every write is audited
// in the same statement or savepoint. Returned strings are context.allocator.

Provider_Credential_Get_Proc :: proc(ctx: rawptr, owner: domain.User_ID, provider: string) -> (domain.Provider_Credential, bool, domain.Domain_Error)
// put stores or replaces the owner's credential for provider in one statement; the
// stored version is the previous one plus one (1 for the first). Returns the stored row.
Provider_Credential_Put_Proc :: proc(ctx: rawptr, cred: domain.Provider_Credential) -> (domain.Provider_Credential, domain.Domain_Error)
// delete removes it (false when there was none) and audits it with actor and at (the
// one who deleted, not the last writer). C6's DELETE route uses it.
Provider_Credential_Delete_Proc :: proc(ctx: rawptr, owner: domain.User_ID, provider, actor, at: string) -> (bool, domain.Domain_Error)
Provider_Credential_List_Writes_Proc :: proc(ctx: rawptr, owner: domain.User_ID, limit: int) -> ([]domain.Provider_Credential_Write, domain.Domain_Error)

Provider_Credential_Repository :: struct {
	ctx:         rawptr,
	get:         Provider_Credential_Get_Proc,
	put:         Provider_Credential_Put_Proc,
	delete:      Provider_Credential_Delete_Proc,
	list_writes: Provider_Credential_List_Writes_Proc,
}

@(private = "file")
provider_credential_unconfigured :: proc() -> domain.Domain_Error {
	return domain.domain_error(.Internal_Error, "provider credential repository is not configured")
}

provider_credential_get :: proc(repo: ^Provider_Credential_Repository, owner: domain.User_ID, provider: string) -> (domain.Provider_Credential, bool, domain.Domain_Error) {
	if repo == nil || repo.get == nil do return {}, false, provider_credential_unconfigured()
	return repo.get(repo.ctx, owner, provider)
}

provider_credential_put :: proc(repo: ^Provider_Credential_Repository, cred: domain.Provider_Credential) -> (domain.Provider_Credential, domain.Domain_Error) {
	if repo == nil || repo.put == nil do return {}, provider_credential_unconfigured()
	return repo.put(repo.ctx, cred)
}

provider_credential_delete :: proc(repo: ^Provider_Credential_Repository, owner: domain.User_ID, provider, actor, at: string) -> (bool, domain.Domain_Error) {
	if repo == nil || repo.delete == nil do return false, provider_credential_unconfigured()
	return repo.delete(repo.ctx, owner, provider, actor, at)
}

provider_credential_list_writes :: proc(repo: ^Provider_Credential_Repository, owner: domain.User_ID, limit: int) -> ([]domain.Provider_Credential_Write, domain.Domain_Error) {
	if repo == nil || repo.list_writes == nil do return nil, provider_credential_unconfigured()
	return repo.list_writes(repo.ctx, owner, limit)
}
