package card

import "core:strings"
import "core:testing"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"

@(test)
test_attention_quality_distinguishes_card_text_from_action_routes :: proc(t: ^testing.T) {
	item := Attention_Item{
		card = domain.Card{kind = domain.CARD_KIND_MESSAGE, card_id = "crd_hidden"},
		type = "answer",
		ask = {
			headline = "Choose a rollout",
			gist = {"Start with the pilot."},
			options = []contracts.User_Ask_Option{{id = "act_hidden", label = "Pilot"}},
			links = []contracts.User_Ask_Link{{label = "Open ticket", ref = "task:task_hidden"}},
		},
	}
	q := attention_quality(item)
	testing.expect(t, !q.internal_reference && !q.requires_typing && !q.over_length_gist,
		"opaque routes and option IDs are not display defects")
	item.ask.gist = {"Check inst_leaked", strings.repeat("é", contracts.USER_ASK_GIST_LINE_MAX + 1, context.temp_allocator)}
	item.ask.options = nil
	q = attention_quality(item)
	testing.expect(t, q.internal_reference && q.requires_typing && q.over_length_gist,
		"legacy display tokens, a typed answer, and a long Unicode line are all counted")
	item.card.kind = domain.CARD_KIND_TASK
	item.ask.options = []contracts.User_Ask_Option{{id = "pilot", label = "Pilot"}}
	testing.expect(t, attention_quality(item).requires_typing, "Release 1 cannot send task options")
}

@(test)
test_attention_legacy_screenshots_are_bounded_opaque_references :: proc(t: ^testing.T) {
	shots := attention_legacy_shots(
		`{"items":[{"kind":"file","path":"/home/worker/image.png"},{"kind":"url","url":"artifact://art_photo"},{"kind":"file","ref":"art_other"},{"kind":"url","url":"artifact://art_photo"}]}`,
		"See artifact://art_extra. Then artifact://art_fourth.",
	)
	if !testing.expect(t, len(shots) == 3, "three unique candidates maximum") do return
	testing.expect_value(t, shots[0], "art_photo")
	testing.expect_value(t, shots[1], "art_other")
	testing.expect_value(t, shots[2], "art_extra")
	testing.expect_value(t, len(attention_legacy_shots("", "vault:opaque artifact://art_hidden")), 0)
}

@(test)
test_attention_related_ticket_routes_match_the_viewer_owner :: proc(t: ^testing.T) {
	h: Projector_Harness
	ph_open(t, &h, "att_named_ticket_routes", in_memory = true)
	defer ph_close(&h)
	ph_save_task(t, &h, ph_task("task_related", .Completed, ph_ago(0)))
	item := Attention_Item{ask = {links = []contracts.User_Ask_Link{{label = "Related ticket", ref = "task:task_related"}}}}
	attention_attach_task_link_routes(&h.svc, "different_owner", &item)
	testing.expect_value(t, len(item.link_task_chains), 0)
	attention_attach_task_link_routes(&h.svc, PH_OWNER, &item)
	testing.expect_value(t, item.link_task_chains["task_related"], string(PH_CHAIN))
}
