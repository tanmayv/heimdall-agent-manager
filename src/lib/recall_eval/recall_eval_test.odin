package recall_eval

import "core:math"
import "core:testing"

@(private = "file")
near :: proc(a, b: f64) -> bool { return math.abs(a - b) < 1e-9 }

@(test)
synthetic_fixture_parses_and_validates :: proc(t: ^testing.T) {
	f, ok := fixture_parse(SYNTHETIC_FIXTURE, context.temp_allocator)
	testing.expect(t, ok, "embedded synthetic fixture must parse and validate")
	testing.expect(t, len(f.questions) >= 25, "REQ-EVAL-1 needs at least 25 questions")
	if !ok do return
	kinds := map[string]bool{}
	defer delete(kinds)
	for d in f.docs do kinds[d.kind] = true
	for k in ([]string{"chain", "task", "decision", "dead_end", "comment", "memory"}) {
		testing.expectf(t, k in kinds, "fixture should cover document kind %q", k)
	}
	categories := map[string]bool{}
	defer delete(categories)
	for q in f.questions do categories[q.category] = true
	for category in ([]string{"chain", "task", "decision", "dead_end", "comment", "memory", "compound", "natural"}) {
		testing.expectf(t, category in categories, "fixture should exercise question category %q", category)
	}
}

@(test)
fixture_validate_rejects_bad_fixtures :: proc(t: ^testing.T) {
	docs := []Doc{{id = "a"}, {id = "b"}}
	testing.expect(t, !fixture_validate(Fixture{version = 1, docs = docs}), "no questions")
	testing.expect(t, !fixture_validate(Fixture{version = 1, docs = docs, questions = []Question{{id = "q", category = "chain", query = "x"}}}), "no expected ids")
	testing.expect(t, !fixture_validate(Fixture{version = 1, docs = docs, questions = []Question{{id = "q", category = "chain", query = "x", expected = []string{"zzz"}}}}), "unknown expected id")
	testing.expect(t, !fixture_validate(Fixture{version = 1, docs = []Doc{{id = "a"}, {id = "a"}}, questions = []Question{{id = "q", category = "chain", query = "x", expected = []string{"a"}}}}), "duplicate doc id")
	testing.expect(t, fixture_validate(Fixture{version = 1, docs = docs, questions = []Question{{id = "q", category = "chain", query = "x", expected = []string{"a"}}}}), "valid fixture")
	q := Question{id = "q", category = "chain", query = "x", expected = []string{"a", "a"}}
	testing.expect(t, !fixture_validate(Fixture{version = 1, docs = docs, questions = []Question{q}}), "duplicate expectations would distort recall")
	q.expected = []string{"a"}
	testing.expect(t, !fixture_validate(Fixture{version = 1, docs = docs, questions = []Question{q, q}}), "duplicate questions would distort the mean")
	_, ok := fixture_parse(`{"version":2,"docs":[],"questions":[]}`, context.temp_allocator)
	testing.expect(t, !ok, "unknown version is rejected")
}

@(test)
score_question_recall_and_reciprocal_rank :: proc(t: ^testing.T) {
	q := Question{id = "q", category = "c", query = "x", expected = []string{"a", "b"}}
	// a at rank 2, b at rank 8. The duplicate a earns no credit at rank 3.
	r := score_question(q, []string{"z", "a", "a", "y", "x", "w", "v", "b"})
	testing.expect(t, near(r.reciprocal_rank, 0.5), "first relevant at rank 2")
	testing.expect(t, near(r.recall_at_5, 0.5), "only a is in the top 5")
	testing.expect(t, near(r.recall_at_10, 1.0), "both within top 10")

	miss := score_question(q, []string{"z", "y"})
	testing.expect(t, near(miss.reciprocal_rank, 0) && near(miss.recall_at_10, 0), "no relevant ids scores zero")
	empty := score_question(q, nil)
	testing.expect(t, near(empty.recall_at_5, 0), "empty result scores zero")
}

@(test)
run_aggregates_overall_and_per_category :: proc(t: ^testing.T) {
	f := Fixture{
		version = 1,
		docs = []Doc{{id = "a"}, {id = "b"}},
		questions = []Question{
			{id = "q1", category = "x", query = "hit", expected = []string{"a"}},
			{id = "q2", category = "y", query = "miss", expected = []string{"b"}},
		},
	}
	retriever :: proc(query: string, k: int, user: rawptr) -> ([]string, bool) {
		if k != 10 do return nil, false
		if query != "hit" do return nil, true
		out := make([]string, 1, context.temp_allocator)
		out[0] = "a"
		return out, true
	}
	rep, ok := run(f, retriever, nil)
	if !testing.expect(t, ok, "successful empty results should not fail the run") do return
	defer report_destroy(rep)
	testing.expect_value(t, rep.count, 2)
	testing.expect(t, near(rep.recall_at_5, 0.5) && near(rep.mrr, 0.5), "overall is the mean")
	testing.expect_value(t, len(rep.categories), 2)
	testing.expect_value(t, rep.categories[0].category, "x")
	testing.expect(t, near(rep.categories[0].mrr, 1.0) && near(rep.categories[1].mrr, 0.0), "per-category means")
	md := report_markdown(rep, "T", context.temp_allocator)
	testing.expect(t, len(md) > 0, "markdown renders")
}

@(test)
score_question_does_not_count_hits_beyond_requested_depth :: proc(t: ^testing.T) {
	q := Question{id = "q", category = "chain", query = "x", expected = []string{"wanted"}}
	r := score_question(q, []string{"a", "b", "c", "d", "e", "f", "g", "h", "i", "j", "wanted"})
	testing.expect(t, r.recall_at_10 == 0 && r.reciprocal_rank == 0, "results past the cutoff cannot improve the score")
}

@(test)
run_does_not_turn_retriever_errors_into_misses :: proc(t: ^testing.T) {
	f := Fixture{version = 1, docs = []Doc{{id = "a"}}, questions = []Question{
		{id = "a", category = "chain", query = "a", expected = []string{"a"}},
	}}
	failing :: proc(query: string, k: int, user: rawptr) -> ([]string, bool) {
		return nil, false
	}
	rep, ok := run(f, failing, nil)
	testing.expect(t, !ok && rep.count == 0, "failed search should invalidate the report")
}

@(test)
score_question_preserves_positions_after_duplicates :: proc(t: ^testing.T) {
	q := Question{expected = []string{"target"}}
	r := score_question(q, []string{"a", "a", "b", "c", "d", "target", "target"})
	testing.expect_value(t, r.recall_at_5, 0.0)
	testing.expect_value(t, r.recall_at_10, 1.0)
	testing.expect(t, near(r.reciprocal_rank, 1.0 / 6.0), "first hit is at returned position six")
}
