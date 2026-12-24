package iface

import domain "odin_test:hub/domain"

// Forge_Repository keeps a user's GitHub connection (contracts/forge_wire.odin).
Forge_Repository :: struct {
	ctx: rawptr,
	list_github:      proc(ctx: rawptr, owner: string) -> ([]domain.Forge_GitHub_Installation, domain.Domain_Error),
	// Links (or refreshes) an installation for its owner.
	link_github:      proc(ctx: rawptr, inst: domain.Forge_GitHub_Installation) -> domain.Domain_Error,
	unlink_github:    proc(ctx: rawptr, owner: string, installation_id: i64) -> (bool, domain.Domain_Error),
	// The users who linked an installation; a webhook touches only their repos.
	github_owners:    proc(ctx: rawptr, installation_id: i64) -> ([]string, domain.Domain_Error),
	// The app was uninstalled on GitHub: every user's link to it goes.
	drop_github:      proc(ctx: rawptr, installation_id: i64) -> domain.Domain_Error,
	// One-time connect states (stored hashed). take_state deletes the state
	// and answers its owner only while it has not expired.
	put_state:        proc(ctx: rawptr, state_hash, owner, forge: string, expires_at: i64) -> domain.Domain_Error,
	take_state:       proc(ctx: rawptr, state_hash, forge: string, now: i64) -> (owner: string, ok: bool, err: domain.Domain_Error),
	// first=false when the delivery was already applied.
	note_delivery:    proc(ctx: rawptr, delivery_id: string, at: i64) -> (first: bool, err: domain.Domain_Error),
	// Undo note_delivery when applying failed, so a redelivery is applied.
	forget_delivery:  proc(ctx: rawptr, delivery_id: string) -> domain.Domain_Error,
	// C12: the owner's GitHub login (stored at connect) and the token-mint audit.
	set_github_user:  proc(ctx: rawptr, owner: string, github_user_id: i64, login: string, at: i64) -> domain.Domain_Error,
	github_user:      proc(ctx: rawptr, owner: string) -> (login: string, github_user_id: i64, found: bool, err: domain.Domain_Error),
	// Forget the stored identity (a reconnect whose identity could not be read).
	clear_github_user: proc(ctx: rawptr, owner: string) -> domain.Domain_Error,
	record_token_mint: proc(ctx: rawptr, row: Forge_Token_Mint) -> domain.Domain_Error,
	list_token_mints: proc(ctx: rawptr, owner: string, limit: int) -> ([]Forge_Token_Mint, domain.Domain_Error),
	// C12.2, the authorised set (plan §3.2): the repo is the repo_id of a task of this
	// owner that (a) holds an ACTIVE work or review lease on this bridge, or (b) is Done
	// with its merge pending and its last work lease was on this bridge (the merge
	// requeued on this bridge's hello pushes from there).
	git_token_scope: proc(ctx: rawptr, owner, bridge_id, repo_id: string) -> (bool, domain.Domain_Error),
}

// Forge_Token_Mint is one audited repo-token request. It never holds the token.
Forge_Token_Mint :: struct {
	owner_user_id, bridge_id, repo_id: string,
	installation_id: i64,
	outcome:         string, // minted | refused
	reason:          string,
	created_at:      i64,
}
