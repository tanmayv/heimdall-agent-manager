package card

import "core:unicode/utf8"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import metrics "odin_test:lib/metrics"

Attention_Quality :: struct {
	internal_reference, requires_typing, over_length_gist: bool,
}

attention_quality_samples: ^metrics.Family

attention_quality_metrics_init :: proc(reg: ^metrics.Registry) {
	if reg == nil do return
	attention_quality_samples = metrics.new_counter(reg, "heimdall_attention_quality_card_samples_total",
		"Cards served in light attention pages, counted by quality check. Repeat presentations are counted.",
		{"check"})
	for check in ([]string{"served", "questions", "internal_reference", "requires_typing", "over_length_gist"}) {
		metrics.with(attention_quality_samples, check)
	}
}

attention_quality :: proc(item: Attention_Item) -> (q: Attention_Quality) {
	ask := item.ask
	q.internal_reference = contracts.user_ask_has_internal_reference(ask.headline)
	q.over_length_gist = len(ask.gist) > contracts.USER_ASK_GIST_MAX
	for line in ask.gist {
		q.internal_reference = q.internal_reference || contracts.user_ask_has_internal_reference(line)
		q.over_length_gist = q.over_length_gist || utf8.rune_count_in_string(line) > contracts.USER_ASK_GIST_LINE_MAX
	}
	for opt in ask.options {
		q.internal_reference = q.internal_reference || contracts.user_ask_has_internal_reference(opt.label) || contracts.user_ask_has_internal_reference(opt.hint)
	}
	for link in ask.links do q.internal_reference = q.internal_reference || contracts.user_ask_has_internal_reference(link.label)
	for plan in item.plan_refs do q.internal_reference = q.internal_reference || contracts.user_ask_has_internal_reference(plan.label)
	// Release 1 offers canonical message choices, but blocked-ticket choices
	// are not executable until Release 2. Treat absent or unusable labels as
	// requiring typing in the light projection. The client verifies freshness.
	q.requires_typing = item.type == "answer" && (item.card.kind != domain.CARD_KIND_MESSAGE || len(ask.options) == 0)
	return
}

attention_quality_observe :: proc(items: []Attention_Item) {
	if attention_quality_samples == nil || len(items) == 0 do return
	questions, internal, typing, long: u64
	for item in items {
		q := attention_quality(item)
		if item.type == "answer" do questions += 1
		if q.internal_reference do internal += 1
		if q.requires_typing do typing += 1
		if q.over_length_gist do long += 1
	}
	metrics.counter_add(metrics.with(attention_quality_samples, "served"), u64(len(items)))
	metrics.counter_add(metrics.with(attention_quality_samples, "questions"), questions)
	metrics.counter_add(metrics.with(attention_quality_samples, "internal_reference"), internal)
	metrics.counter_add(metrics.with(attention_quality_samples, "requires_typing"), typing)
	metrics.counter_add(metrics.with(attention_quality_samples, "over_length_gist"), long)
}
