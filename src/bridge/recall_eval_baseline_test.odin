package main

import "core:log"
import "core:math"
import "core:testing"
import recall_eval "odin_test:lib/recall_eval"

@(test)
recall_eval_baseline_chain_index :: proc(t: ^testing.T) {
	fixture, ok := recall_eval.fixture_parse(recall_eval.SYNTHETIC_FIXTURE, context.temp_allocator)
	if !testing.expect(t, ok, "synthetic fixture should parse") do return

	rep, scored := recall_eval_chain_baseline(fixture)
	if !testing.expect(t, scored, "all queries should run successfully") do return
	defer recall_eval.report_destroy(rep)

	log.info(recall_eval.report_markdown(rep, "Baseline: Bridge chain index (synthetic fixture)", context.temp_allocator))
	// The current index hits three chain questions, but cannot find child records.
	expected :: 3.0 / 25.0
	for score in ([3]f64{rep.recall_at_5, rep.recall_at_10, rep.mrr}) {
		testing.expectf(t, math.abs(score - expected) < 1e-9,
			"expected the recorded chain-only baseline, got %.3f", score)
	}
}

@(test)
recall_eval_lexical_synthetic_floor :: proc(t: ^testing.T) {
	fixture, ok := recall_eval.fixture_parse(recall_eval.SYNTHETIC_FIXTURE, context.temp_allocator)
	if !testing.expect(t, ok) do return
	rep, scored := recall_eval_lexical(fixture)
	if !testing.expect(t, scored) do return
	defer recall_eval.report_destroy(rep)
	log.info(recall_eval.report_markdown(rep, "Bridge lexical index (synthetic fixture)", context.temp_allocator))
	testing.expectf(t, rep.recall_at_10 >= 0.70, "Recall@10 %.3f is below 0.70", rep.recall_at_10)
}

@(test)
recall_eval_baseline_refuses_envelopes_in_documents_and_queries :: proc(t: ^testing.T) {
	docs := []recall_eval.Doc{{id = "chain", kind = "chain", title = "launch checklist"}}
	questions := []recall_eval.Question{{
		id = "q1", category = "chain", query = "launch checklist", expected = []string{"chain"},
	}}
	fixture := recall_eval.Fixture{version = 1, docs = docs, questions = questions}
	token :: "vault:v2:0011223344556677:e1:opaque"
	docs[0].title = token
	rep, ok := recall_eval_chain_baseline(fixture)
	defer recall_eval.report_destroy(rep)
	testing.expect(t, !ok, "encrypted titles must not reach FTS")

	docs[0].title = "launch checklist"
	docs[0].body = "partial plaintext " + token
	rep2, ok2 := recall_eval_chain_baseline(fixture)
	defer recall_eval.report_destroy(rep2)
	testing.expect(t, !ok2, "embedded envelopes must not reach FTS")

	docs[0].body = ""
	questions[0].query = token
	rep3, ok3 := recall_eval_chain_baseline(fixture)
	defer recall_eval.report_destroy(rep3)
	testing.expect(t, !ok3, "encrypted queries must not reach FTS")
}
