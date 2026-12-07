package card

import "core:fmt"
import "core:encoding/json"
import "core:testing"
import "core:strings"
import "core:time"
import contracts "odin_test:contracts"
import iface "odin_test:hub/repository/iface"
import domain "odin_test:hub/domain"
import platform "odin_test:hub/platform"
import sqlite "odin_test:hub/repository/sqlite"
import content_service "odin_test:hub/service/content"

// Memory proposals in the attention deck (REQ-MEM-1..3): a pending, unexpired
// proposal is a live `memory` card, named for the deck (proposer, chain, scope).

pm_seed_memory_fixtures :: proc(t: ^testing.T, h: ^Projector_Harness) {
	ok := sqlite.exec(&h.conn, fmt.tprintf(`
INSERT INTO agents (agent_id, owner_user_id, name, slug, template_id, state, created_at, updated_at)
  VALUES ('agt_rev', '%s', 'codex-reviewer', 'codex-reviewer', 'tmpl_reviewer', 'active', '2026-10-01T00:00:00Z', '2026-10-01T00:00:00Z');
INSERT INTO agent_instances (agent_instance_id, owner_user_id, agent_id, bridge_id, display_name, runtime_status, kind, chain_id, created_at, updated_at)
  VALUES ('inst_prop', '%s', 'agt_rev', 'brg_x', 'soloist #21', 'running', 'agent', '%s', '2026-10-01T00:00:00Z', '2026-10-01T00:00:00Z');`,
		string(PH_OWNER), string(PH_OWNER), string(PH_CHAIN)))
	testing.expect(t, ok, "seed agent + instance")
}

pm_propose :: proc(t: ^testing.T, h: ^Projector_Harness, title: string, expires_at := "", templates: []string = nil) -> domain.Memory {
	m, ok, err := content_service.create_memory(&h.content_svc, ph_auth(), content_service.Memory_Input{
		type = .Fact, title = title, body = "**Use** the CAS helper.\n\n- one\n- two", status = "pending",
		agent_ids = []string{"agt_rev"}, template_ids = templates, expires_at = expires_at,
		proposed_by_instance_id = "inst_prop", proposed_in_chain_id = string(PH_CHAIN),
	})
	testing.expectf(t, ok, "propose memory: %s", err.message)
	return m
}

@(test)
test_memory_proposal_card_lifecycle :: proc(t: ^testing.T) {
	h: Projector_Harness
	ph_open(t, &h, "att_memory_lifecycle")
	defer ph_close(&h)
	pm_seed_memory_fixtures(t, &h)

	m := pm_propose(t, &h, "vault:v2:mem-title", templates = []string{"tmpl_reviewer"})
	testing.expect_value(t, m.proposed_by_instance_id, "inst_prop")
	testing.expect_value(t, m.proposed_in_chain_id, string(PH_CHAIN))

	// Proposing writes through: a live memory card, the deck's shape.
	cid := attention_memory_card_id(m.memory_id)
	c, found := ph_card(t, &h, cid)
	testing.expect(t, found, "proposal projected to a card")
	testing.expect_value(t, c.status, domain.CARD_STATUS_PENDING)
	testing.expect_value(t, c.kind, domain.CARD_KIND_MEMORY)
	testing.expect_value(t, c.attention_since, m.created_at)
	testing.expect_value(t, attention_first_op(c.operations_json), "memory.approve")

	r, err := list_attention(&h.svc, ph_auth(), "24h", "", true)
	testing.expect_value(t, err.code, domain.Error_Code.None)
	testing.expect_value(t, r.counts.memory, 1)
	testing.expect_value(t, len(r.items), 1)
	if len(r.items) == 1 {
		it := r.items[0]
		testing.expect_value(t, it.reason, ATTENTION_REASON_MEMORY_PROPOSAL)
		testing.expect_value(t, it.primary_op, "memory.approve")
		testing.expect_value(t, it.ctx.agent_name, "soloist #21")
		testing.expect_value(t, it.ctx.chain_title, "vault:v2:chain-title")
		testing.expect(t, it.ctx.has_scope, "memory items carry a named scope")
		// One agent and one role is a simplified scope, not legacy (REQ-AS-4).
		testing.expect(t, !it.ctx.legacy_scope)
		testing.expect_value(t, len(it.ctx.scope_projects), 0) // [] = all projects
		testing.expect_value(t, len(it.ctx.scope_agents), 1)
		if len(it.ctx.scope_agents) == 1 do testing.expect_value(t, it.ctx.scope_agents[0], "codex-reviewer")
		testing.expect_value(t, len(it.ctx.scope_templates), 1)
		if len(it.ctx.scope_templates) == 1 do testing.expect_value(t, it.ctx.scope_templates[0], "reviewer") // built-in, named in code
		testing.expect_value(t, attention_json_field(it.card.details_json, "body"), "**Use** the CAS helper.\n\n- one\n- two")
		testing.expect_value(t, attention_json_field(it.card.details_json, "type"), "fact")
	}
	rk, _ := list_attention(&h.svc, ph_auth(), "24h", domain.CARD_KIND_MEMORY, true)
	testing.expect_value(t, len(rk.items), 1)

	// Approving the memory retires its card.
	_, approved, _ := content_service.approve_memory(&h.content_svc, ph_auth(), m.memory_id)
	testing.expect(t, approved, "approve")
	after, _ := ph_card(t, &h, cid)
	testing.expect_value(t, after.status, domain.CARD_STATUS_RESOLVED)
	r2, _ := list_attention(&h.svc, ph_auth(), "24h", "", true)
	testing.expect_value(t, r2.counts.memory, 0)

	// Rejecting another one through the card (the deck's Reject) works too.
	m2 := pm_propose(t, &h, "second")
	_, rejected, rej_err := reject_card(&h.svc, ph_auth(), attention_memory_card_id(m2.memory_id))
	testing.expectf(t, rejected, "reject card: %s", rej_err.message)
	got, _, _ := content_service.get_memory(&h.content_svc, ph_auth(), m2.memory_id)
	testing.expect_value(t, got.status, "rejected")
}

@(test)
test_memory_proposal_expiry_and_reconcile :: proc(t: ^testing.T) {
	h: Projector_Harness
	ph_open(t, &h, "att_memory_expiry")
	defer ph_close(&h)
	pm_seed_memory_fixtures(t, &h)
	now := time.now()

	// Already expired: never a card.
	gone := pm_propose(t, &h, "expired", expires_at = platform.format_rfc3339_utc(time.time_add(now, -time.Minute)))
	_, found := ph_card(t, &h, attention_memory_card_id(gone.memory_id))
	testing.expect(t, !found, "an expired proposal is not projected")

	// Expiring within 6h: warn urgency.
	soon := pm_propose(t, &h, "soon", expires_at = platform.format_rfc3339_utc(time.time_add(now, 2 * time.Hour)))
	r, _ := list_attention(&h.svc, ph_auth(), "24h", domain.CARD_KIND_MEMORY, true)
	testing.expect_value(t, len(r.items), 1)
	if len(r.items) == 1 do testing.expect_value(t, r.items[0].urgency, ATTENTION_URGENCY_WARN)

	// The expiry itself writes nothing; reconciliation retires the card.
	ok := sqlite.exec(&h.conn, fmt.tprintf("UPDATE memories SET expires_at = '2000-01-01T00:00:00Z' WHERE memory_id = '%s';", soon.memory_id))
	testing.expect(t, ok, "expire in place")
	// A proposal written behind the projector's back is picked up too.
	ok = sqlite.exec(&h.conn, fmt.tprintf(`INSERT INTO memories (memory_id, owner_user_id, agent_ids, project_ids, template_ids, bridge_ids, type, status, title, description, body, evidence, expires_at, created_at, updated_at)
  VALUES ('mem_raw', '%s', '[]', '[]', '[]', '[]', 'habit', 'pending', 'raw', '', 'raw body', '', '', '%s', '%s');`, string(PH_OWNER), platform.format_rfc3339_utc(now), platform.format_rfc3339_utc(now)))
	testing.expect(t, ok, "raw proposal")
	stats := reconcile_attention(&h.svc)
	testing.expect_value(t, stats.failed, 0)
	expired_card, _ := ph_card(t, &h, attention_memory_card_id(soon.memory_id))
	testing.expect_value(t, expired_card.status, domain.CARD_STATUS_RESOLVED)
	raw_card, raw_found := ph_card(t, &h, attention_memory_card_id("mem_raw"))
	testing.expect(t, raw_found, "reconcile projects an unseen proposal")
	testing.expect_value(t, raw_card.status, domain.CARD_STATUS_PENDING)

	// A proposal with no proposer (user-made or pre-migration) still lists, with
	// no agent name and an all-scope.
	ra, _ := list_attention(&h.svc, ph_auth(), "24h", domain.CARD_KIND_MEMORY, true)
	testing.expect_value(t, len(ra.items), 1)
	if len(ra.items) == 1 {
		testing.expect_value(t, ra.items[0].ctx.agent_name, "")
		testing.expect(t, !ra.items[0].ctx.legacy_scope)
	}
}

@(test)
test_legacy_memory_scope_card_needs_owner_approval_and_keeps_sealed_text :: proc(t: ^testing.T) {
	h: Projector_Harness
	ph_open(t, &h, "att_memory_scope")
	defer ph_close(&h)
	pm_seed_memory_fixtures(t, &h)
	legacy := pm_propose(t, &h, "vault:v2:scope-fixture", templates = []string{"tmpl_reviewer"})
	// Seed the retired bridge dimension directly, as a pre-existing row.
	seed_bridge := fmt.aprintf(`UPDATE memories SET bridge_ids = '["brg_legacy"]' WHERE memory_id = '%s'`, legacy.memory_id)
	defer delete(seed_bridge)
	if !testing.expect(t, sqlite.exec(&h.conn, seed_bridge)) do return
	auth := ph_auth()
	ops, encode_err := json.marshal([]struct {op, label, memory_id, scope, template_id, expected_updated_at: string}{
		{"memory.rescope", "Apply globally to reviewer role", legacy.memory_id, "global", "tmpl_reviewer", legacy.updated_at},
	}, allocator=context.temp_allocator)
	if !testing.expect(t, encode_err == nil) do return
	card, saved, err := create_card(&h.svc, auth, {
		title="Migrate memory scope", scope=domain.CARD_SCOPE_MEMORY, provider="memory_scope_migration",
		operations_json=string(ops),
	})
	if !testing.expectf(t, saved, "%s: %s", err.message, string(ops)) do return
	current, _, _ := iface.content_get_memory(h.content_svc.content, legacy.memory_id)
	testing.expect(t, len(current.agent_ids) == 1 && current.agent_ids[0] == "agt_rev" && len(current.bridge_ids) == 1)
	_, bypassed, denied := accept_card(&h.svc, contracts.Auth_Context{kind=.Instance_Token, user_id=string(PH_OWNER), agent_instance_id="inst_prop"}, card.card_id)
	testing.expect(t, !bypassed && denied.code == .Forbidden)
	_, crossed, _ := accept_card(&h.svc, contracts.Auth_Context{kind=.Session, user_id="another-owner"}, card.card_id)
	testing.expect(t, !crossed)
	_, approved, approval_err := accept_card(&h.svc, auth, card.card_id)
	if !testing.expectf(t, approved, "%s", approval_err.message) do return
	current, _, _ = iface.content_get_memory(h.content_svc.content, legacy.memory_id)
	testing.expect(t, len(current.agent_ids) == 0 && len(current.bridge_ids) == 0 && len(current.project_ids) == 0)
	testing.expect(t, len(current.template_ids) == 1 && current.template_ids[0] == "tmpl_reviewer")
	testing.expect(t, current.title == legacy.title && current.body == legacy.body && current.status == "pending")
}

@(test)
test_memory_create_card_requires_project_or_global :: proc(t: ^testing.T) {
	unknown :: `[{"op":"memory.create","label":"Create memory","title":"fixture","body":"fixture"}]`
	_, missing_message := validate_card_operations(unknown)
	testing.expect(t, strings.contains(missing_message, "No current project"))
	ok, _ := validate_card_operations(unknown, "proj_current")
	testing.expect(t, ok)
	global :: `[{"op":"memory.create","label":"Create global memory","title":"fixture","body":"fixture","scope":"global"}]`
	ok, _ = validate_card_operations(global)
	testing.expect(t, ok)
}

// REQ-AS-3: agent_id is part of the simplified scope on every memory card op;
// the plural list and bridge keys stay legacy.
@(test)
test_memory_card_ops_accept_agent_id_and_reject_plural_lists :: proc(t: ^testing.T) {
	ok, message := validate_card_operations(`[{"op":"memory.create","label":"Create","title":"fixture","body":"fixture","scope":"global","agent_id":"agt_rev"}]`)
	testing.expectf(t, ok, "memory.create with agent_id: %s", message)
	ok, message = validate_card_operations(`[{"op":"memory.update","label":"Update","memory_id":"mem_1","project_id":"proj_1","template_id":"tmpl_reviewer","agent_id":"agt_rev"}]`)
	testing.expectf(t, ok, "memory.update with agent_id: %s", message)
	ok, message = validate_card_operations(`[{"op":"memory.rescope","label":"Move","memory_id":"mem_1","expected_updated_at":"2026-12-01T00:00:00Z","scope":"global","agent_id":"agt_rev"}]`)
	testing.expectf(t, ok, "memory.rescope with agent_id: %s", message)
	for key in ([]string{"agent_ids", "bridge_id", "bridge_ids"}) {
		ops := fmt.tprintf(`[{{"op":"memory.create","label":"Create","title":"fixture","body":"fixture","scope":"global","%s":["x"]}}]`, key)
		if key == "bridge_id" do ops = `[{"op":"memory.create","label":"Create","title":"fixture","body":"fixture","scope":"global","bridge_id":"brg_x"}]`
		ok, message = validate_card_operations(ops)
		testing.expectf(t, !ok && strings.contains(message, "legacy scope fields"), "%s must stay legacy: %v %s", key, ok, message)
	}
}

@(test)
test_memory_rescope_card_moves_legacy_memory_to_agent_scope :: proc(t: ^testing.T) {
	h: Projector_Harness
	ph_open(t, &h, "att_memory_rescope_agent")
	defer ph_close(&h)
	pm_seed_memory_fixtures(t, &h)
	legacy := pm_propose(t, &h, "vault:v2:agent-scope-fixture")
	seed_bridge := fmt.aprintf(`UPDATE memories SET bridge_ids = '["brg_legacy"]' WHERE memory_id = '%s'`, legacy.memory_id)
	defer delete(seed_bridge)
	if !testing.expect(t, sqlite.exec(&h.conn, seed_bridge)) do return
	current, _, _ := iface.content_get_memory(h.content_svc.content, legacy.memory_id)
	testing.expect(t, content_service.memory_scope_is_legacy(current), "a bridge keeps the memory legacy")
	auth := ph_auth()

	// An agent the owner does not have cannot be the migration target.
	foreign_card, foreign_saved, foreign_create_err := create_card(&h.svc, auth, {
		title="Migrate memory scope", scope=domain.CARD_SCOPE_MEMORY, provider="memory_scope_migration",
		operations_json=fmt.tprintf(`[{{"op":"memory.rescope","label":"Move","memory_id":"%s","scope":"global","agent_id":"agt_missing","expected_updated_at":"%s"}}]`, legacy.memory_id, current.updated_at),
	})
	if !testing.expectf(t, foreign_saved, "%s", foreign_create_err.message) do return
	_, foreign_ok, foreign_err := accept_card(&h.svc, auth, foreign_card.card_id)
	testing.expect(t, !foreign_ok)
	testing.expect_value(t, foreign_err.code, domain.Error_Code.Not_Found)

	card, saved, err := create_card(&h.svc, auth, {
		title="Migrate memory scope", scope=domain.CARD_SCOPE_MEMORY, provider="memory_scope_migration",
		operations_json=fmt.tprintf(`[{{"op":"memory.rescope","label":"Move","memory_id":"%s","scope":"global","template_id":"tmpl_reviewer","agent_id":"agt_rev","expected_updated_at":"%s"}}]`, legacy.memory_id, current.updated_at),
	})
	if !testing.expectf(t, saved, "%s", err.message) do return
	_, approved, approval_err := accept_card(&h.svc, auth, card.card_id)
	if !testing.expectf(t, approved, "%s", approval_err.message) do return
	current, _, _ = iface.content_get_memory(h.content_svc.content, legacy.memory_id)
	testing.expect(t, len(current.agent_ids) == 1 && current.agent_ids[0] == "agt_rev")
	testing.expect(t, len(current.bridge_ids) == 0 && len(current.project_ids) == 0)
	testing.expect(t, len(current.template_ids) == 1 && current.template_ids[0] == "tmpl_reviewer")
	testing.expect(t, !content_service.memory_scope_is_legacy(current))
}
