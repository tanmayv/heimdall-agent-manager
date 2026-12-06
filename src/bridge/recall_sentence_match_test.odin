package main

import "core:strings"
import "core:testing"
import "core:time"

@(test)
recall_sentence_match_drops_stopwords_and_short_prefixes :: proc(t: ^testing.T) {
	// "to"/"the"/"not" are dropped; 4+ byte words keep prefix expansion,
	// shorter ones match whole so "fix" can't expand to "fixture".
	testing.expect_value(t, recall_sentence_match("Deploy to the riverwood bridge, not today"),
		`"deploy"* OR "riverwood"* OR "bridge"* OR "today"*`)
	testing.expect_value(t, recall_sentence_match("UI fix for recall"), `"ui" OR "fix" OR "recall"*`)
	// Quotes stay literal text, never FTS syntax.
	testing.expect_value(t, recall_sentence_match(`release OR "private"`), `"release"* OR "private"*`)
}

@(test)
recall_sentence_match_keeps_a_stopword_only_query_whole :: proc(t: ^testing.T) {
	// Never empty, never prefix-expanded: "to" must not become "today".
	testing.expect_value(t, recall_sentence_match("to be or not"), `"to" OR "be" OR "or" OR "not"`)
}

@(test)
recall_delivery_match_is_unchanged_by_the_shared_builder :: proc(t: ^testing.T) {
	testing.expect_value(t, recall_delivery_match("Deploy to the riverwood bridge, not today"),
		`"deploy" OR "riverwood" OR "bridge" OR "today"`)
	testing.expect_value(t, recall_delivery_match("to be or not"), "")
}

@(test)
recall_sentence_query_ignores_function_word_prefix_matches :: proc(t: ^testing.T) {
	index, opened := task_chain_search_index_open()
	if !testing.expect(t, opened) do return
	defer task_chain_search_index_close(&index)
	docs := []Task_Chain_Search_Document{
		{kind = "task", id = "deploy", owner_user_id = "owner", project_id = "p1", source_revision = 1,
		 title = "Deploy the riverwood bridge", description = "Roll the riverwood bridge forward with a rollback script"},
		{kind = "task", id = "noise", owner_user_id = "owner", project_id = "p1", source_revision = 2,
		 title = "Plan for today", description = "Noticing android tooling totals today"},
	}
	for d in docs do if !testing.expect(t, task_chain_search_index_upsert(&index, d)) do return
	filter := Task_Chain_Search_Filter{owner = "owner"}
	now := time.unix(1700000000, 0)
	query := "deploy to riverwood and not to android"

	// Search-as-you-type keeps prefixes: "to"* and "not"* reach the noise row.
	typed, typed_ok := recall_hybrid_query(&index, "deploy to riverwood not", filter, 10, {}, now, {})
	defer task_chain_search_hits_destroy(typed)
	if !testing.expect(t, typed_ok) do return
	testing.expect(t, recall_test_has_hit(typed, "noise"), "prefix search still expands function words")

	hits, ok := recall_hybrid_query(&index, query, filter, 10, {}, now, {}, sentence = true)
	defer task_chain_search_hits_destroy(hits)
	if !testing.expect(t, ok && len(hits) >= 1) do return
	testing.expect_value(t, hits[0].id, "deploy")
	for hit in hits {
		if hit.id == "noise" {
			// Only its real content word may match, never a function-word prefix.
			testing.expect(t, strings.contains(hit.description_snippet, "[android]"), hit.description_snippet)
		}
		for marker in ([]string{"[today]", "[Noticing]", "[totals]", "[tooling]"}) {
			testing.expectf(t, !strings.contains(hit.description_snippet, marker) && !strings.contains(hit.title, marker),
				"%s highlighted %s", hit.id, marker)
		}
	}
}

@(private="file")
recall_test_has_hit :: proc(hits: []Task_Chain_Search_Hit, id: string) -> bool {
	for hit in hits do if hit.id == id do return true
	return false
}
