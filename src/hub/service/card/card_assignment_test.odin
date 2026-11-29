package card

import "core:testing"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"

@(test)
test_attention_assignment_moves_deck_count_and_returns_same_card :: proc(t: ^testing.T) {
	h: Projector_Harness
	ph_open(t, &h, "assignment_feed", in_memory=true)
	defer ph_close(&h)
	auth := contracts.Auth_Context{kind=.Session, user_id=string(PH_OWNER)}
	c, ok, e := iface.card_create(&h.cards, {
		card_id="crd_mem_fixture", owner_user_id=PH_OWNER, title="Check a proposed memory", status="pending",
		provider=domain.CARD_PROVIDER_MEMORY_PROPOSAL, kind=domain.CARD_KIND_MEMORY,
		attention_since="2026-10-16T00:00:00Z", created_at="2026-10-16T00:00:00Z", updated_at="2026-10-16T00:00:00Z",
		source_marker="proposal-revision", operations_json="[]", details_json="{}",
		action_refs_json=`{"chain_id":"chain_att","memory_id":"fixture"}`,
	})
	if !testing.expect(t, ok, e.message) do return
	a := domain.Attention_Assignment{
		owner=PH_OWNER, card_id=c.card_id, chain_id=PH_CHAIN, request_id="same", source_marker=c.source_marker,
		work_task_id="task_recommend", agent_id="agt_recommend", agent_name="Reviewer", status="assigned",
	}
	e = h.tasks.assignments.insert(h.tasks.ctx, a)
	if !testing.expect(t, e.code == .None, e.message) do return
	deck, d_err := list_attention(&h.svc, auth, "all", "", true)
	defer delete(deck.items)
	testing.expect(t, d_err.code == .None && len(deck.items) == 0 && deck.counts.assigned == 1 && deck.counts.memory == 0, "assignment is not actionable in the regular deck")
	assigned, a_err := list_attention(&h.svc, auth, "all", "assigned", true, {chain_id=string(PH_CHAIN)})
	defer delete(assigned.items)
	if !testing.expect(t, a_err.code == .None && len(assigned.items) == 1, a_err.message) do return
	testing.expect_value(t, string(assigned.items[0].card.card_id), string(c.card_id))
	testing.expect_value(t, assigned.items[0].assignment.request_id, a.request_id)

	a.status = "taken_back"
	e = h.tasks.assignments.update(h.tasks.ctx, a)
	if !testing.expect(t, e.code == .None, e.message) do return
	back, b_err := list_attention(&h.svc, auth, "all", "", true)
	defer delete(back.items)
	if !testing.expect(t, b_err.code == .None && len(back.items) == 1, b_err.message) do return
	testing.expect(t, back.counts.assigned == 0 && back.counts.memory == 1, "return restores only the memory count")
	testing.expect_value(t, string(back.items[0].card.card_id), string(c.card_id))
	testing.expect_value(t, back.items[0].assignment.status, "")
}
