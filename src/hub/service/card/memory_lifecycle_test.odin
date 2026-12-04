package card

import "core:strings"
import "core:testing"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import content "odin_test:hub/service/content"

@(test)
test_memory_replacement_retires_exactly_one_and_emits_tombstone :: proc(t: ^testing.T) {
	h: Projector_Harness
	ph_open(t, &h, "memory_replacement", in_memory = true)
	defer ph_close(&h)
	h.svc.uow_factory = &h.factory
	auth := ph_auth()
	make_memory :: proc(t: ^testing.T, h: ^Projector_Harness, supersedes := "", status := "active") -> domain.Memory {
		m, ok, err := content.create_memory(&h.content_svc, ph_auth(), {type=.Fact, title="", body="test memory", status=status, supersedes=supersedes})
		testing.expectf(t, ok, "create memory: %s", err.message)
		return m
	}
	older := make_memory(t, &h)
	// Simulate an older link on an active row (e.g. a legacy import) to
	// demonstrate retirement has no side effect on related active rows.
	named, seeded, _ := iface.content_save_memory(&h.content, {
		memory_id="mem_named", owner_user_id=PH_OWNER, type=.Fact, status="active", body="test memory", supersedes=older.memory_id,
	})
	if !testing.expect(t, seeded) do return
	proposal := make_memory(t, &h, named.memory_id, "pending")
	competing := make_memory(t, &h, named.memory_id, "pending")
	cid := attention_memory_card_id(proposal.memory_id)
	card, found := ph_card(t, &h, cid)
	testing.expect(t, found && strings.contains(card.operations_json, named.memory_id), "the approval card identifies the exact target")
	before, _ := iface.taskchain_recall_feed_page(&h.tasks, PH_OWNER, 0, 256)
	other_owner := contracts.Auth_Context{kind=.Session, user_id="usr_other"}
	_, foreign_ok, _ := content.create_memory(&h.content_svc, other_owner, {type=.Fact, body="other_owner", supersedes=named.memory_id})
	testing.expect(t, !foreign_ok, "another owner cannot name this row")
	agent := contracts.Auth_Context{kind=.Instance_Token, user_id=string(PH_OWNER)}
	_, agent_approved, _ := accept_card(&h.svc, agent, cid)
	testing.expect(t, !agent_approved, "agent cannot approve a proposal card")
	_, approved, err := accept_card(&h.svc, auth, cid)
	if !testing.expectf(t, approved, "approve card: %s", err.message) do return
	m, _, _ := iface.content_get_memory(&h.content, named.memory_id)
	testing.expect(t, m.status == "superseded" && m.superseded_by == proposal.memory_id && m.body == named.body)
	_, rejected, _ := content.reject_memory(&h.content_svc, auth, named.memory_id)
	testing.expect(t, !rejected, "rejection must not make a superseded memory re-approvable")
	old, _, _ := iface.content_get_memory(&h.content, older.memory_id)
	testing.expect_value(t, old.status, "active")
	current, _, _ := iface.content_get_memory(&h.content, proposal.memory_id)
	testing.expect(t, current.status == "active" && current.supersedes == named.memory_id)
	_, stale, _ := content.approve_memory(&h.content_svc, auth, competing.memory_id)
	failed, _, _ := iface.content_get_memory(&h.content, competing.memory_id)
	testing.expect(t, !stale && failed.status == "pending")
	delta, feed_err := iface.taskchain_recall_feed_page(&h.tasks, PH_OWNER, before.next_revision, 256)
	testing.expect_value(t, feed_err.code, domain.Error_Code.None)
	deleted := false
	for d in delta.documents {
		if d.id == named.memory_id {
			testing.expect(t, d.operation == "delete" && d.body == "" && d.title == "")
			deleted = true
		}
		testing.expect(t, d.id != older.memory_id)
	}
	testing.expect(t, deleted, "existing indexes see a retirement even with unchanged content")
}

@(test)
test_memory_usage_and_archive_cards_preserve_owner_and_consent :: proc(t: ^testing.T) {
	h: Projector_Harness
	ph_open(t, &h, "memory_archive_card", in_memory = true)
	defer ph_close(&h)
	h.svc.uow_factory = &h.factory
	auth := ph_auth()
	bridge := contracts.Auth_Context{kind=.Bridge_Token, user_id=string(PH_OWNER)}
	save :: proc(t: ^testing.T, h: ^Projector_Harness, id, status: string, owner: domain.User_ID) -> domain.Memory {
		m, ok, e := iface.content_save_memory(&h.content, {
			memory_id=id, owner_user_id=owner, status=status, type=.Fact, body="test memory",
			created_at="2025-01-01T00:00:00Z", updated_at="2025-01-01T00:00:00Z",
		})
		testing.expectf(t, ok, "seed memory: %s", e.message)
		return m
	}
	active := save(t, &h, "mem_active", "active", PH_OWNER)
	retired := save(t, &h, "mem_retired", "superseded", PH_OWNER)
	other_owner := save(t, &h, "mem_foreign", "active", "usr_other")
	err := content.record_memory_usage(&h.content_svc, bridge, {deltas = {
		{memory_id=active.memory_id, delivered=2}, {memory_id=other_owner.memory_id, delivered=1},
	}})
	testing.expect_value(t, err.code, domain.Error_Code.None)
	got, _, _ := iface.content_get_memory(&h.content, active.memory_id)
	other, _, _ := iface.content_get_memory(&h.content, other_owner.memory_id)
	testing.expect(t, got.delivered == 2 && got.last_used_at != "" && got.updated_at == active.updated_at)
	testing.expect(t, other.delivered == 0 && other.last_used_at == "")
	page, page_err := h.content.list_memory_archive(h.content.ctx, PH_OWNER, "")
	testing.expect_value(t, page_err.code, domain.Error_Code.None)
	for row in page.memories do testing.expect(t, row.memory_id != other_owner.memory_id)
	for m in ([]domain.Memory{active, retired, other_owner, retired}) {
		testing.expect_value(t, suggest_memory_archive(&h.svc, bridge, {memory_id=m.memory_id, status=m.status, updated_at=m.updated_at}).code, domain.Error_Code.None)
	}
	cards, _ := list_cards(&h.svc, auth, {provider=MEMORY_ARCHIVE_PROVIDER})
	if !testing.expect_value(t, len(cards), 2) do return
	got, _, _ = iface.content_get_memory(&h.content, active.memory_id)
	testing.expect_value(t, got.status, "active")
	archive, obsolete: domain.Card
	for c in cards {
		if strings.contains(c.source_refs_json, retired.memory_id) { archive = c } else { obsolete = c }
	}
	agent := contracts.Auth_Context{kind=.Instance_Token, user_id=string(PH_OWNER)}
	_, agent_ok, _ := accept_card(&h.svc, agent, archive.card_id)
	testing.expect(t, !agent_ok, "owner agent cannot act as the user")
	_, accepted, accept_err := accept_card(&h.svc, auth, archive.card_id)
	testing.expectf(t, accepted, "accept archive: %s", accept_err.message)
	saved, _, _ := iface.content_get_memory(&h.content, retired.memory_id)
	testing.expect_value(t, saved.status, "archived")
	restored, restored_ok, _ := content.restore_memory(&h.content_svc, auth, retired.memory_id)
	testing.expect(t, restored_ok && restored.status == "superseded")
	err = content.record_memory_usage(&h.content_svc, bridge, {deltas = {{memory_id=active.memory_id, retrieved=1, cited=3}}})
	testing.expect_value(t, err.code, domain.Error_Code.None)
	got, _, _ = iface.content_get_memory(&h.content, active.memory_id)
	testing.expect(t, got.delivered == 2 && got.retrieved == 1 && got.cited == 3)
	_, obsolete_ok, _ := accept_card(&h.svc, auth, obsolete.card_id)
	testing.expect(t, !obsolete_ok, "a memory used since suggestion cannot be archived through the stale card")
}
