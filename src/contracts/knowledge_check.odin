package contracts

// Bridge pull for the chain knowledge-check queue (REQ-TOPQ-2). Ids, enums and
// timestamps only: the Bridge reads task text from its own sealed index.
Knowledge_Check_Path :: "/api/v1/bridge/knowledge-checks"
Knowledge_Check_Batch :: 16
// shortcut: a chain with more changed tasks than this is checked on its newest
// Knowledge_Check_Max_Tasks; raise it if chains ever grow that large.
Knowledge_Check_Max_Tasks :: 500
Knowledge_Check_Stale_Days :: 7

Knowledge_Check_Source :: struct {
	chain_id, project_id: string,
	generation, queue_seq: i64,
	// Tasks are listed when updated at or after watermark; through is the
	// newest updated_at listed and becomes the next watermark.
	watermark, through: string,
	task_ids: []string,
}

Knowledge_Check_Topic :: struct {
	topic_id: string `json:"topic_id"`,
	task_ids: []string `json:"task_ids"`,
}

Knowledge_Check :: struct {
	// "<chain_id>:<generation>": what `task-chain knowledge-check --check` takes.
	check_id: string `json:"check_id"`,
	state: string `json:"state"`,
	generation: i64 `json:"generation"`,
	outcome: string `json:"outcome,omitempty"`,
	watermark: string `json:"watermark,omitempty"`,
	unchecked_at: string `json:"unchecked_at"`,
	checked_at: string `json:"checked_at,omitempty"`,
	handled_at: string `json:"handled_at,omitempty"`,
	// needs_action for longer than Knowledge_Check_Stale_Days.
	stale: bool `json:"stale,omitempty"`,
	// What the Bridge found, most matched topic first.
	topics: []Knowledge_Check_Topic `json:"topics,omitempty"`,
	note: string `json:"note,omitempty"`, // sealed
}

// Groups "<topic_id>:<task_id>" matches by topic, keeping first-seen order.
knowledge_check_topics :: proc(matches: []string, allocator := context.temp_allocator) -> []Knowledge_Check_Topic {
	topics := make([dynamic]Knowledge_Check_Topic, allocator)
	tasks := make([dynamic][dynamic]string, allocator)
	outer: for match in matches {
		at := -1
		for i := len(match) - 1; i > 0; i -= 1 do if match[i] == ':' { at = i; break }
		if at <= 0 do continue
		topic, task := match[:at], match[at+1:]
		for &t, i in topics do if t.topic_id == topic {
			append(&tasks[i], task)
			continue outer
		}
		append(&topics, Knowledge_Check_Topic{topic_id = topic})
		list := make([dynamic]string, allocator)
		append(&list, task)
		append(&tasks, list)
	}
	for &t, i in topics do t.task_ids = tasks[i][:]
	return topics[:]
}

// Bridge -> Hub result of one check, sent through Bridge_Events_Path with
// idempotency key "<chain_id>:<generation>". Data keys (TOPQ-4b registers them):
//   project_id (id, optional), generation (int), through (id),
//   new_task_count, new_decision_count, new_dead_end_count (int),
//   and for Knowledge_Check_Event_Type only: topic_ids (id list, at most
//   Knowledge_Check_Max_Topics), topic_count, max_task_count (int) and
//   matches (id list of "<topic_id>:<task_id>", at most
//   Knowledge_Check_Max_Topic_Tasks per topic; stored on the check row, not
//   carried in the emitted event).
Knowledge_Check_Event_Type :: "chain.knowledge_check"
Knowledge_Check_Clear_Event_Type :: "chain.knowledge_check_clear"
// The Bridge keeps one topic per 10 done tasks, up to this many (REQ-KCFIX-3).
Knowledge_Check_Max_Topics :: 10
// shortcut: the agent sees at most this many matched tasks per topic; the
// event's counts stay exact.
Knowledge_Check_Max_Topic_Tasks :: 20
