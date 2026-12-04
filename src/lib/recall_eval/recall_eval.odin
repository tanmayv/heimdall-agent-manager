// Package recall_eval measures how well a retriever finds what an agent needs
// (REQ-EVAL-1). It is deliberately retriever-agnostic: a fixture of documents
// and questions goes in, a ranked id list per question comes back from the
// retriever under test, and the metrics below come out. The same fixture scores
// today's bridge chain index (baseline) and the recall index that replaces it,
// so a ranking change is judged on numbers, not on impressions.
//
// Metrics, per question, averaged over questions:
//   - Recall@k: share of the question's expected ids found in the top k.
//   - MRR: 1 / rank of the first expected id in the returned top 10.
// A retriever that returns ids outside the fixture is not penalised beyond the
// rank they take up; duplicate ids count once, at their first rank.
package recall_eval

import "core:encoding/json"
import "core:fmt"
import "core:slice"
import "core:strings"

// The synthetic fixture is embedded so the evaluation is hermetic: no Hub, no
// vault, no network. It holds invented content only.
SYNTHETIC_FIXTURE :: #load("testdata/synthetic.json", string)

Doc :: struct {
	id:         string,
	kind:       string, // chain | task | decision | dead_end | comment | memory
	chain_id:   string,
	project_id: string,
	updated_at: string,
	title:      string,
	body:       string,
}

Question :: struct {
	id:       string,
	category: string,
	query:    string,
	expected: []string,
}

Fixture :: struct {
	version:   int,
	now:       string,
	docs:      []Doc,
	questions: []Question,
}

// Retriever returns ranked ids for a query, best first, at most k of them. The
// returned slice may be allocated with context.temp_allocator.
Retriever :: #type proc(query: string, k: int, user: rawptr) -> (ranked: []string, ok: bool)

Question_Result :: struct {
	question_id: string,
	category:    string,
	recall_at_5: f64,
	recall_at_10: f64,
	reciprocal_rank: f64,
}

Category_Score :: struct {
	category:     string,
	count:        int,
	recall_at_5:  f64,
	recall_at_10: f64,
	mrr:          f64,
}

Report :: struct {
	count:        int,
	recall_at_5:  f64,
	recall_at_10: f64,
	mrr:          f64,
	questions:    []Question_Result,
	categories:   []Category_Score,
}

// fixture_parse decodes a fixture. Strings are allocated with `allocator`;
// free the whole fixture by freeing that allocator (use an arena or temp).
fixture_parse :: proc(raw: string, allocator := context.allocator) -> (Fixture, bool) {
	f: Fixture
	if err := json.unmarshal_string(raw, &f, allocator = allocator); err != nil do return {}, false
	if !fixture_validate(f) do return {}, false
	return f, true
}

// fixture_validate rejects fixtures that would make metrics meaningless: an
// empty question set, questions without expectations, unknown expected ids, or
// duplicate document ids.
fixture_validate :: proc(f: Fixture) -> bool {
	if f.version != 1 || len(f.questions) == 0 do return false
	ids := make(map[string]bool, len(f.docs))
	defer delete(ids)
	questions := make(map[string]bool, len(f.questions))
	defer delete(questions)
	for d in f.docs {
		if d.id == "" || d.id in ids do return false
		ids[d.id] = true
	}
	for q in f.questions {
		if q.id == "" || q.id in questions || strings.trim_space(q.category) == "" ||
		   strings.trim_space(q.query) == "" || len(q.expected) == 0 {
			return false
		}
		questions[q.id] = true
		for e, i in q.expected {
			if !(e in ids) || slice.contains(q.expected[:i], e) do return false
		}
	}
	return true
}

// score_question computes the per-question metrics for one ranked id list.
score_question :: proc(q: Question, ranked: []string) -> Question_Result {
	r := Question_Result{question_id = q.id, category = q.category}
	if len(q.expected) == 0 do return r
	found5, found10 := 0, 0
	rank := 0
	for id, i in ranked[:min(len(ranked), 10)] {
		if slice.contains(ranked[:i], id) do continue
		rank += 1
		if !slice.contains(q.expected, id) do continue
		if r.reciprocal_rank == 0 do r.reciprocal_rank = 1.0 / f64(rank)
		if rank <= 5 do found5 += 1
		if rank <= 10 do found10 += 1
	}
	r.recall_at_5 = f64(found5) / f64(len(q.expected))
	r.recall_at_10 = f64(found10) / f64(len(q.expected))
	return r
}

// run scores each question at a retrieval depth of ten. A failed retrieval is
// not a miss: fail the run rather than report misleading baseline numbers.
run :: proc(f: Fixture, retriever: Retriever, user: rawptr, allocator := context.allocator) -> (Report, bool) {
	results := make([]Question_Result, len(f.questions), allocator)
	for q, i in f.questions {
		ranked, ok := retriever(q.query, 10, user)
		if !ok {
			delete(results, allocator)
			return {}, false
		}
		results[i] = score_question(q, ranked)
	}
	return summarize(results, allocator), true
}

// summarize aggregates per-question results overall and per category, in the
// order categories first appear.
@(private = "file")
summarize :: proc(results: []Question_Result, allocator := context.allocator) -> Report {
	rep := Report{questions = results, count = len(results)}
	cats := make([dynamic]Category_Score, 0, 8, allocator)
	for r in results {
		rep.recall_at_5 += r.recall_at_5
		rep.recall_at_10 += r.recall_at_10
		rep.mrr += r.reciprocal_rank
		idx := -1
		for c, i in cats do if c.category == r.category { idx = i; break }
		if idx < 0 {
			append(&cats, Category_Score{category = r.category})
			idx = len(cats) - 1
		}
		c := &cats[idx]
		c.count += 1
		c.recall_at_5 += r.recall_at_5
		c.recall_at_10 += r.recall_at_10
		c.mrr += r.reciprocal_rank
	}
	if rep.count > 0 {
		n := f64(rep.count)
		rep.recall_at_5 /= n
		rep.recall_at_10 /= n
		rep.mrr /= n
	}
	for &c in cats {
		n := f64(c.count)
		c.recall_at_5 /= n
		c.recall_at_10 /= n
		c.mrr /= n
	}
	rep.categories = cats[:]
	return rep
}

report_destroy :: proc(rep: Report, allocator := context.allocator) {
	delete(rep.questions, allocator)
	delete(rep.categories, allocator)
}

// report_markdown renders the report as a Markdown table (overall row first),
// suitable for test logs and docs/recall.md.
report_markdown :: proc(rep: Report, title: string, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	fmt.sbprintf(&b, "%s\n\n| Category | n | Recall@5 | Recall@10 | MRR |\n|---|---|---|---|---|\n", title)
	fmt.sbprintf(&b, "| **overall** | %d | %.3f | %.3f | %.3f |\n", rep.count, rep.recall_at_5, rep.recall_at_10, rep.mrr)
	for c in rep.categories {
		fmt.sbprintf(&b, "| %s | %d | %.3f | %.3f | %.3f |\n", c.category, c.count, c.recall_at_5, c.recall_at_10, c.mrr)
	}
	return strings.to_string(b)
}
