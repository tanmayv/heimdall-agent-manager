package mcp

import "core:testing"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import platform "odin_test:hub/platform"
import vd "odin_test:hub/service/vault_directory"
import sqlite "odin_test:hub/repository/sqlite"

U3B_CLAUDE :: "https://claude.ai/api/mcp/auth_callback"
U3B_OTHER :: "https://chatgpt.com/connector_platform_oauth_redirect"

U3b_Seed :: struct {rows: []domain.MCP_Record}
u3b_seed :: proc(tx: iface.MCP_Transaction, ctx: rawptr) -> domain.Domain_Error {
	for row in (^U3b_Seed)(ctx).rows do if err := tx.put(tx.ctx, row); err.code != .None do return err
	return {}
}
// A live grant of owner through client (whose redirect is set separately).
u3b_grant :: proc(id, owner, client, mode: string) -> domain.MCP_Record {
	return {kind = "grant", id = id, owner = owner, client = client, mode = mode, grant = id, family = id, resource = "https://hub/api/v1/mcp", scope = DELEGATION_SCOPE, revision = 1, created_ms = 100}
}
u3b_client :: proc(id, redirect: string) -> domain.MCP_Record {return {kind = "client", id = id, redirect = redirect}}
u3b_seed_rows :: proc(t: ^testing.T, f: ^Delegation_Fixture, rows: ..domain.MCP_Record) {
	seed := U3b_Seed{rows}
	testing.expect(t, iface.mcp_transaction(&f.repo, u3b_seed, &seed).code == .None)
}
u3b_live :: proc(t: ^testing.T, f: ^Delegation_Fixture, id: string) -> bool {
	g, found, err := delegation_read(&f.service, "grant", id)
	testing.expect(t, err.code == .None && found)
	return found && !g.revoked
}

@(test)
test_u3b_settings_revokes_one_or_several_with_one_audit_row_each :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	f: Delegation_Fixture
	if !delegation_fixture(t, &f) do return
	defer sqlite.close(&f.impl.conn)
	u3b_seed_rows(t, &f,
		u3b_client("c1", U3B_CLAUDE), u3b_client("c2", U3B_CLAUDE), u3b_client("c3", U3B_OTHER),
		u3b_grant("g1", "alice", "c1", "device"), u3b_grant("g2", "alice", "c2", "hosted"), u3b_grant("g3", "alice", "c3", "device"),
		u3b_grant("gb", "bob", "c1", "device"))

	views, verr := delegation_connections(&f.service, "alice")
	testing.expect(t, verr.code == .None && len(views) == 3, "Settings lists only the owner's grants")
	for v in views do testing.expect(t, v.redirect == (U3B_OTHER if v.record.id == "g3" else U3B_CLAUDE), "each row carries its client's redirect")

	// Several at once, hosted and device alike.
	revoked, err := delegation_revoke_many(&f.service, "alice", []string{"g1", "g2"}, 5000)
	testing.expect(t, err.code == .None && len(revoked) == 2)
	testing.expect(t, !u3b_live(t, &f, "g1") && !u3b_live(t, &f, "g2") && u3b_live(t, &f, "g3") && u3b_live(t, &f, "gb"))
	audit, aerr := delegation_revocations(&f.service, "alice")
	testing.expect(t, aerr.code == .None && len(audit) == 2, "one audit row per revoked grant")
	modes := 0
	for a in audit {
		testing.expect(t, a.reason == REVOKE_REASON_USER && a.by_grant == "" && a.created_ms == 5000 && a.redirect == U3B_CLAUDE && a.owner == "alice")
		if a.grant == "g1" && a.mode == "device" do modes += 1
		if a.grant == "g2" && a.mode == "hosted" do modes += 1
	}
	testing.expect_value(t, modes, 2)

	// Revoking again is a no-op: no second audit row.
	again, aerr2 := delegation_revoke_many(&f.service, "alice", []string{"g1"}, 6000)
	testing.expect(t, aerr2.code == .None && len(again) == 0)
	audit, _ = delegation_revocations(&f.service, "alice")
	testing.expect_value(t, len(audit), 2)

	// All or nothing: one foreign or unknown id keeps every grant live.
	_, not_mine := delegation_revoke_many(&f.service, "alice", []string{"g3", "gb"}, 7000)
	testing.expect(t, not_mine.code == .Not_Found && u3b_live(t, &f, "g3") && u3b_live(t, &f, "gb"))
	_, unknown := delegation_revoke_many(&f.service, "alice", []string{"g3", "nope"}, 7000)
	testing.expect(t, unknown.code == .Not_Found && u3b_live(t, &f, "g3"))
	_, dup := delegation_revoke_many(&f.service, "alice", []string{"g3", "g3"}, 7000)
	testing.expect(t, dup.code == .Validation_Failed && u3b_live(t, &f, "g3"))
	_, none := delegation_revoke_many(&f.service, "alice", nil, 7000)
	testing.expect(t, none.code == .Validation_Failed)
	bob_audit, _ := delegation_revocations(&f.service, "bob")
	testing.expect_value(t, len(bob_audit), 0)
}

U3b_Consent :: struct {
	f: Delegation_Fixture,
	v: Consent_Vector,
	repo: iface.Vault_Directory_Repository,
	clock: platform.Clock,
	directory: vd.Service,
}
// A pending consent from the browser vector, plus the owner's older grants:
// old_device and old_hosted share the vector's redirect (same family);
// elsewhere has another redirect; bob_old is another user's on the same one.
u3b_consent_setup :: proc(t: ^testing.T, s: ^U3b_Consent) -> bool {
	if !delegation_fixture(t, &s.f) do return false
	s.v = consent_vector(t)
	s.f.service.issuer = "https://hub.example"; s.f.service.resource = s.v.request.resource
	s.repo = {ctx = &s.v, get_directory = consent_test_directory, list_devices = consent_test_devices, list_log = consent_test_log}
	s.clock = {now = consent_test_now}
	s.directory = {repo = &s.repo, clock = &s.clock}
	seed := Consent_Seed{&s.v}
	testing.expect(t, iface.mcp_transaction(&s.f.repo, seed_consent_request, &seed).code == .None)
	owner := s.v.request.owner
	u3b_seed_rows(t, &s.f,
		u3b_client("old-client-1", s.v.request.redirect), u3b_client("old-client-2", s.v.request.redirect), u3b_client("other-client", U3B_OTHER),
		u3b_grant("old_device", owner, "old-client-1", "device"), u3b_grant("old_hosted", owner, "old-client-2", "hosted"),
		u3b_grant("elsewhere", owner, "other-client", "device"), u3b_grant("bob_old", "bob", "old-client-1", "device"))
	return true
}
U3B_VERIFIER :: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"

@(test)
test_u3b_consent_lists_only_same_user_same_family_grants :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	s: U3b_Consent
	if !u3b_consent_setup(t, &s) do return
	defer sqlite.close(&s.f.impl.conn)
	others, err := delegation_family_grants(&s.f.service, s.v.request.owner, s.v.request.redirect, s.v.request.grant)
	testing.expect(t, err.code == .None && len(others) == 2)
	for o in others do testing.expect(t, o.record.id == "old_device" || o.record.id == "old_hosted")
	_ = delegation_revoke(&s.f.service, s.v.request.owner, "old_device", 1)
	others, _ = delegation_family_grants(&s.f.service, s.v.request.owner, s.v.request.redirect, s.v.request.grant)
	testing.expect(t, len(others) == 1 && others[0].record.id == "old_hosted", "revoked grants are not offered")
}

// Opt-in revocation runs only after the first successful token exchange, for
// hosted and device consents alike, and only on the narrow match.
@(test)
test_u3b_opt_in_revokes_same_family_only_after_first_token_exchange :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	for hosted in ([]bool{false, true}) {
		s: U3b_Consent
		if !u3b_consent_setup(t, &s) do return
		defer sqlite.close(&s.f.impl.conn)
		v := &s.v
		input := v.hosted if hosted else v.device
		input.revoke_others = []string{"old_device", "old_hosted", "elsewhere", "bob_old", "missing", "old_device"}
		code, _, _, err := delegation_consent(&s.f.service, &s.directory, v.request.owner, v.directory.root_device_id, input, v.now_ms)
		testing.expectf(t, err.code == .None, "consent (hosted=%v): %s", hosted, err.message)
		if err.code != .None do return
		g, _, _ := delegation_read(&s.f.service, "grant", v.request.grant)
		testing.expect(t, len(g.supersedes) == 2 && g.supersedes[0] == "old_device" && g.supersedes[1] == "old_hosted", "the choice keeps only the narrow match, once each")
		fam, _, _ := delegation_read(&s.f.service, "family", v.request.family)
		testing.expect(t, len(fam.supersedes) == 0)
		// Nothing is revoked at consent time.
		testing.expect(t, u3b_live(t, &s.f, "old_device") && u3b_live(t, &s.f, "old_hosted"))
		audit, _ := delegation_revocations(&s.f.service, v.request.owner)
		testing.expect_value(t, len(audit), 0)

		// A failed exchange (wrong verifier) keeps the old grants and the choice.
		bad := delegation_redeem(&s.f.service, code, "code", v.request.client, v.request.redirect, "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb", v.now_ms)
		testing.expect(t, bad.error == "invalid_grant" && len(bad.revoked) == 0)
		testing.expect(t, u3b_live(t, &s.f, "old_device") && u3b_live(t, &s.f, "old_hosted"))

		first := delegation_redeem(&s.f.service, code, "code", v.request.client, v.request.redirect, U3B_VERIFIER, v.now_ms+10)
		testing.expectf(t, first.error == "", "first exchange: %s", first.error)
		testing.expect(t, len(first.revoked) == 2 && first.revoked_owner == v.request.owner)
		tokens := delegation_test_tokens(t, first)
		testing.expect(t, !u3b_live(t, &s.f, "old_device") && !u3b_live(t, &s.f, "old_hosted"), "superseded grants are revoked")
		testing.expect(t, u3b_live(t, &s.f, "elsewhere") && u3b_live(t, &s.f, "bob_old") && u3b_live(t, &s.f, v.request.grant), "other families, other users and the new grant are untouched")
		audit, _ = delegation_revocations(&s.f.service, v.request.owner)
		testing.expect_value(t, len(audit), 2)
		for a in audit do testing.expect(t, a.reason == REVOKE_REASON_SUPERSEDED && a.by_grant == v.request.grant && a.created_ms == v.now_ms+10 && (a.mode == "device" if a.grant == "old_device" else a.mode == "hosted"))
		bob_audit, _ := delegation_revocations(&s.f.service, "bob")
		testing.expect_value(t, len(bob_audit), 0)
		g, _, _ = delegation_read(&s.f.service, "grant", v.request.grant)
		testing.expect(t, len(g.supersedes) == 0 && g.used_ms == v.now_ms+10, "the choice is spent; last use is recorded")

		// Later exchanges only record use.
		rotated := delegation_redeem(&s.f.service, tokens.refresh_token, "refresh", v.request.client, "", "", v.now_ms+2000)
		testing.expect(t, rotated.error == "" && len(rotated.revoked) == 0)
		g, _, _ = delegation_read(&s.f.service, "grant", v.request.grant)
		testing.expect_value(t, g.used_ms, v.now_ms+2000)
	}
}

// Default off: a consent without the choice never revokes anything; and a
// reconnect whose code is never exchanged (expired) keeps the old grants.
@(test)
test_u3b_default_off_and_unfinished_reconnect_keep_old_grants :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	{
		s: U3b_Consent
		if !u3b_consent_setup(t, &s) do return
		defer sqlite.close(&s.f.impl.conn)
		code, _, _, err := delegation_consent(&s.f.service, &s.directory, s.v.request.owner, s.v.directory.root_device_id, s.v.device, s.v.now_ms)
		testing.expect(t, err.code == .None)
		r := delegation_redeem(&s.f.service, code, "code", s.v.request.client, s.v.request.redirect, U3B_VERIFIER, s.v.now_ms)
		testing.expect(t, r.error == "" && len(r.revoked) == 0)
		testing.expect(t, u3b_live(t, &s.f, "old_device") && u3b_live(t, &s.f, "old_hosted"))
	}
	{
		s: U3b_Consent
		if !u3b_consent_setup(t, &s) do return
		defer sqlite.close(&s.f.impl.conn)
		input := s.v.device
		input.revoke_others = []string{"old_device", "old_hosted"}
		code, _, _, err := delegation_consent(&s.f.service, &s.directory, s.v.request.owner, s.v.directory.root_device_id, input, s.v.now_ms)
		testing.expect(t, err.code == .None)
		late := delegation_redeem(&s.f.service, code, "code", s.v.request.client, s.v.request.redirect, U3B_VERIFIER, s.v.now_ms+CODE_TTL+1)
		testing.expect(t, late.error == "invalid_grant")
		testing.expect(t, u3b_live(t, &s.f, "old_device") && u3b_live(t, &s.f, "old_hosted"), "an expired reconnect revokes nothing")
	}
	{
		s: U3b_Consent
		if !u3b_consent_setup(t, &s) do return
		defer sqlite.close(&s.f.impl.conn)
		too_many := s.v.device
		too_many.revoke_others = make([]string, REVOKE_BATCH_MAX+1)
		_, _, _, big := delegation_consent(&s.f.service, &s.directory, s.v.request.owner, s.v.directory.root_device_id, too_many, s.v.now_ms)
		testing.expect(t, big.code == .Validation_Failed, "the opt-in list is bounded")
		// The refused consent left the request usable.
		_, _, _, ok := delegation_consent(&s.f.service, &s.directory, s.v.request.owner, s.v.directory.root_device_id, s.v.device, s.v.now_ms)
		testing.expect(t, ok.code == .None)
	}
}
