package mcp

import "core:time"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"

// Grant revocation (U3b). Every claude.ai reconnect registers a new OAuth
// client and grant, so superseded grants pile up. Two ways to revoke them:
//   - Settings > AI connections: the user revokes one or several grants.
//   - Consent: the user opts in to revoking their other live grants of the same
//     client family; that runs only after the new grant's first successful
//     token exchange (grant_exchanged), never at consent time.
// Rules: the match is narrow (same owner, and the same registered redirect URI,
// which is what "client family" means: claude.ai web, desktop and workspaces
// share one); every revoked grant writes one audit row; nothing reads or
// changes mode-specific storage, so hosted and device grants are handled the
// same and keep working when hosted storage is removed.

// Upper bound for one revoke request or one consent's opt-in list.
REVOKE_BATCH_MAX :: 64

REVOKE_REASON_USER :: "user"
REVOKE_REASON_SUPERSEDED :: "superseded"

// The registered redirect URI of a grant's OAuth client: its family key.
grant_family_redirect :: proc(tx: iface.MCP_Transaction, g: domain.MCP_Record) -> (string, bool, domain.Domain_Error) {
	client, found, err := tx.get(tx.ctx, "client", g.client)
	if err.code != .None do return "", false, err
	if !found || client.redirect == "" do return "", false, {}
	return client.redirect, true, {}
}

// Live grants of owner whose client shares redirect, except `except`.
same_family_live_grants :: proc(tx: iface.MCP_Transaction, owner, redirect, except: string) -> ([]domain.MCP_Record, domain.Domain_Error) {
	out := make([dynamic]domain.MCP_Record, context.temp_allocator)
	if owner == "" || redirect == "" do return out[:], {}
	grants, err := tx.list(tx.ctx, "grant", owner)
	if err.code != .None do return nil, err
	for g in grants {
		if g.revoked || g.id == except || g.owner != owner do continue
		r, ok, rerr := grant_family_redirect(tx, g)
		if rerr.code != .None do return nil, rerr
		if ok && r == redirect do append(&out, g)
	}
	return out[:], {}
}

// Revokes one grant under the MCP write transaction and writes its audit row.
// Not found, or another owner's grant: Not_Found (no existence oracle). An
// already-revoked grant is left alone and returns false (no second audit row).
grant_revoke_locked :: proc(tx: iface.MCP_Transaction, owner, grant, reason, by_grant: string, now: i64) -> (bool, domain.Domain_Error) {
	g, found, err := tx.get(tx.ctx, "grant", grant)
	if err.code != .None do return false, err
	if !found || g.owner != owner || owner == "" do return false, domain.domain_error(.Not_Found, "connector not found")
	if g.revoked do return false, {}
	g.revoked = true
	g.supersedes = nil // a revoked grant can never act on a pending choice
	if pe := tx.put(tx.ctx, g); pe.code != .None do return false, pe
	if ce := delegation_clear_capsules(tx, owner, "", grant); ce.code != .None do return false, ce
	redirect, _, rerr := grant_family_redirect(tx, g)
	if rerr.code != .None do return false, rerr
	audit := domain.MCP_Record{kind = "revocation", id = g.id, owner = owner, client = g.client, redirect = redirect, resource = g.resource, grant = g.id, family = g.family, mode = g.mode, created_ms = now, reason = reason, by_grant = by_grant}
	if ae := tx.put(tx.ctx, audit); ae.code != .None do return false, ae
	return true, {}
}

Revoke_Operation :: struct {
	owner: string,
	grants: []string,
	now: i64,
	revoked: [dynamic]string,
}
delegation_revoke_transaction :: proc(tx: iface.MCP_Transaction, ctx: rawptr) -> domain.Domain_Error {
	op := (^Revoke_Operation)(ctx)
	for id, i in op.grants {
		for prior in op.grants[:i] do if prior == id do return domain.domain_error(.Validation_Failed, "duplicate connector")
		done, err := grant_revoke_locked(tx, op.owner, id, REVOKE_REASON_USER, "", op.now)
		if err.code != .None do return err // all or nothing
		if done do append(&op.revoked, id)
	}
	return {}
}

// Revokes the owner's grants in one transaction (all or nothing) and returns
// those that were live. now = 0 uses the wall clock.
delegation_revoke_many :: proc(s: ^Delegation_Service, owner: string, grants: []string, now: i64 = 0) -> ([]string, domain.Domain_Error) {
	if len(grants) == 0 || len(grants) > REVOKE_BATCH_MAX do return nil, domain.domain_error(.Validation_Failed, "choose 1 to 64 connectors")
	for id in grants do if id == "" || len(id) > 256 do return nil, domain.domain_error(.Validation_Failed, "invalid connector")
	op := Revoke_Operation{owner = owner, grants = grants, now = now if now > 0 else time.to_unix_nanoseconds(time.now()) / 1_000_000, revoked = make([dynamic]string, context.temp_allocator)}
	err := iface.mcp_transaction(s.repo, delegation_revoke_transaction, &op)
	if err.code != .None do return nil, err
	return op.revoked[:], {}
}
delegation_revoke :: proc(s: ^Delegation_Service, owner, grant: string, now: i64 = 0) -> domain.Domain_Error {
	_, err := delegation_revoke_many(s, owner, []string{grant}, now)
	return err
}

// After a successful code or refresh exchange of grant (same transaction):
// record last use and, on the first (code) exchange, act on the consent's
// opt-in. Each listed grant is re-checked here: still live, same owner, same
// family as this grant, not this grant. Anything else is skipped.
grant_exchanged :: proc(tx: iface.MCP_Transaction, owner, grant: string, first: bool, now: i64) -> ([]string, domain.Domain_Error) {
	g, found, err := tx.get(tx.ctx, "grant", grant)
	if err.code != .None do return nil, err
	if !found || g.owner != owner do return nil, {}
	revoked := make([dynamic]string, context.temp_allocator)
	pending := g.supersedes
	g.used_ms = now
	g.supersedes = nil
	if pe := tx.put(tx.ctx, g); pe.code != .None do return nil, pe
	if !first || len(pending) == 0 do return revoked[:], {}
	redirect, ok, rerr := grant_family_redirect(tx, g)
	if rerr.code != .None do return nil, rerr
	if !ok do return revoked[:], {}
	family, ferr := same_family_live_grants(tx, owner, redirect, g.id)
	if ferr.code != .None do return nil, ferr
	for id in pending {
		match := false
		for other in family do if other.id == id do match = true
		if !match do continue
		done, re := grant_revoke_locked(tx, owner, id, REVOKE_REASON_SUPERSEDED, g.id, now)
		if re.code != .None do return nil, re
		if done do append(&revoked, id)
	}
	return revoked[:], {}
}

// Settings view of a grant: the record plus its client's redirect URI.
Grant_View :: struct {
	record: domain.MCP_Record,
	redirect: string,
}
Grant_View_Operation :: struct {
	owner, redirect, except: string,
	rows: []Grant_View,
}
grant_views_transaction :: proc(tx: iface.MCP_Transaction, ctx: rawptr) -> domain.Domain_Error {
	op := (^Grant_View_Operation)(ctx)
	grants: []domain.MCP_Record
	err: domain.Domain_Error
	if op.redirect != "" {
		grants, err = same_family_live_grants(tx, op.owner, op.redirect, op.except)
	} else {
		grants, err = tx.list(tx.ctx, "grant", op.owner)
	}
	if err.code != .None do return err
	out := make([]Grant_View, len(grants), context.temp_allocator)
	for g, i in grants {
		redirect, _, rerr := grant_family_redirect(tx, g)
		if rerr.code != .None do return rerr
		out[i] = {g, redirect}
	}
	op.rows = out
	return {}
}

// Every grant of owner (live and revoked) with its client's redirect.
delegation_connections :: proc(s: ^Delegation_Service, owner: string) -> ([]Grant_View, domain.Domain_Error) {
	op := Grant_View_Operation{owner = owner}
	err := iface.mcp_transaction(s.repo, grant_views_transaction, &op)
	return op.rows, err
}

// The owner's live grants in the family of redirect, other than the pending
// grant `except`: what the consent page offers to revoke.
delegation_family_grants :: proc(s: ^Delegation_Service, owner, redirect, except: string) -> ([]Grant_View, domain.Domain_Error) {
	if redirect == "" do return nil, {}
	op := Grant_View_Operation{owner = owner, redirect = redirect, except = except}
	err := iface.mcp_transaction(s.repo, grant_views_transaction, &op)
	return op.rows, err
}

// The owner's revocation audit rows.
delegation_revocations :: proc(s: ^Delegation_Service, owner: string) -> ([]domain.MCP_Record, domain.Domain_Error) {
	op := Public_Operation{action = "list", kind = "revocation", owner = owner}
	err := iface.mcp_transaction(s.repo, public_transaction, &op)
	return op.rows, err
}
