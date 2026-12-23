package contracts

// Wire shapes for task-level token usage (chain "Task-level token usage",
// REQ-TTU-1; plan section 6). Mirrored in src/ui/api/taskTokenUsage.ts. The
// hub fills them from hub/domain/task_token_usage.odin in REQ-TTU-3:
//   GET /api/v1/tasks/{task_id}/token-usage          -> Task_Token_Usage_Wire
//   GET /api/v1/task-chains/{id}/token-usage?include=tasks
//                                                    -> additive member by_task: Chain_Task_Token_Usage_Wire
// Work and review are always separate objects (both present, zero figures when
// empty); the task total is derived as work + review. There is no waiting
// figure: usage while a claim waits counts to the task. Usage on no task is the
// one derived Chain (no task) figure (no_task), never spread across tasks.

// Task_Token_Consumed_Wire: the consumption channels; reasoning is a subset of
// output. Same members as Figures.consumed of the chain endpoint.
Task_Token_Consumed_Wire :: struct {
	input:       i64 `json:"input"`, // uncached input
	cache_read:  i64 `json:"cache_read"`,
	cache_write: i64 `json:"cache_write"`,
	output:      i64 `json:"output"`,
	reasoning:   i64 `json:"reasoning"`,
}

// Task_Token_Figures_Wire is the chain endpoint's Figures without the members
// that cannot be split per bucket (runs, consumption_runs, legacy_runs,
// context_tokens, and the old-meaning est_tool_tokens / output_tokens), plus
// cache_share. total_tokens = consumed input + cache_read + cache_write +
// output, plus the legacy figure of runs without consumption (partial = true).
// cost_usd is decimal USD; writers emit it with exactly six decimals
// (agent_token_cost_usd_string), never through a float.
Task_Token_Figures_Wire :: struct {
	total_tokens: i64                      `json:"total_tokens"`,
	tool_calls:   i64                      `json:"tool_calls"`,
	consumed:     Task_Token_Consumed_Wire `json:"consumed"`,
	cost_usd:     f64                      `json:"cost_usd"`,
	cost_source:  string                   `json:"cost_source"`, // none | estimate | reported | mixed
	priced_all:   bool                     `json:"priced_all"`,
	partial:      bool                     `json:"partial"`,
	cache_share:  f64                      `json:"cache_share"`, // cache_read / total_tokens, 0..1
}

// Task_Token_Holder_Wire is one agent instance's usage on one (attempt, role).
Task_Token_Holder_Wire :: struct {
	agent_instance_id: string                  `json:"agent_instance_id"`,
	display_name:      string                  `json:"display_name"`,
	figures:           Task_Token_Figures_Wire `json:"figures"`,
	first_at:          string                  `json:"first_at"`,
	last_at:           string                  `json:"last_at"`,
	live:              bool                    `json:"live"`,
}

// Task_Token_Round_Wire is one reviewer's usage on one attempt (a review round).
Task_Token_Round_Wire :: struct {
	attempt_no: int                     `json:"attempt_no"`,
	figures:    Task_Token_Figures_Wire `json:"figures"`,
}

// Task_Token_Reviewer_Wire is one reviewing agent (durable agent_id) over the
// whole task, with its per-attempt rounds.
Task_Token_Reviewer_Wire :: struct {
	agent_id:   string                  `json:"agent_id"`,
	agent_name: string                  `json:"agent_name"`,
	figures:    Task_Token_Figures_Wire `json:"figures"`,
	rounds:     []Task_Token_Round_Wire `json:"rounds"`,
}

Task_Token_Attempt_Work_Wire :: struct {
	figures: Task_Token_Figures_Wire  `json:"figures"`,
	holders: []Task_Token_Holder_Wire `json:"holders"`,
}

// Task_Token_Attempt_Reviewer_Wire is one reviewing agent on one attempt, with
// the instances that reviewed for it.
Task_Token_Attempt_Reviewer_Wire :: struct {
	agent_id:   string                   `json:"agent_id"`,
	agent_name: string                   `json:"agent_name"`,
	figures:    Task_Token_Figures_Wire  `json:"figures"`,
	holders:    []Task_Token_Holder_Wire `json:"holders"`,
}

Task_Token_Attempt_Review_Wire :: struct {
	figures:   Task_Token_Figures_Wire            `json:"figures"`,
	reviewers: []Task_Token_Attempt_Reviewer_Wire `json:"reviewers"`,
}

Task_Token_Attempt_Wire :: struct {
	attempt_no: int                            `json:"attempt_no"`,
	work:       Task_Token_Attempt_Work_Wire   `json:"work"`,
	review:     Task_Token_Attempt_Review_Wire `json:"review"`,
}

// Task_Token_Usage_Wire is the data of GET /api/v1/tasks/{task_id}/token-usage.
// A task that ran before per-task tracking (or used nothing) has zero figures
// and empty lists.
Task_Token_Usage_Wire :: struct {
	task_id:   string                     `json:"task_id"`,
	chain_id:  string                     `json:"chain_id"`,
	total:     Task_Token_Figures_Wire    `json:"total"`,
	work:      Task_Token_Figures_Wire    `json:"work"`,
	review:    Task_Token_Figures_Wire    `json:"review"`,
	reviewers: []Task_Token_Reviewer_Wire `json:"reviewers"`,
	attempts:  []Task_Token_Attempt_Wire  `json:"attempts"`,
}

// Chain_Task_Token_Row_Wire is one ticket in a chain's By task view.
// task_chain_id is set only when the ticket belongs to another chain than the
// one whose instances paid for it ("ticket in another chain", plan 4.3).
Chain_Task_Token_Row_Wire :: struct {
	task_id:       string                  `json:"task_id"`,
	title:         string                  `json:"title"`,
	state:         string                  `json:"state"`,
	task_chain_id: string                  `json:"task_chain_id,omitempty"`,
	total:         Task_Token_Figures_Wire `json:"total"`,
	work:          Task_Token_Figures_Wire `json:"work"`,
	review:        Task_Token_Figures_Wire `json:"review"`,
	attempts:      int                     `json:"attempts"`, // distinct attempts with usage
}

// Chain_Task_Token_Reconciliation_Wire explains a By task sum that differs from
// the chain total (total tokens). reset_excess: counted per ticket but missing
// from the chain total after a usage reset. unexplained: a negative Chain
// (no task) total that the guards should make impossible (a bug, reported).
Chain_Task_Token_Reconciliation_Wire :: struct {
	chain_total:      i64 `json:"chain_total"`,
	attributed_total: i64 `json:"attributed_total"`,
	reset_excess:     i64 `json:"reset_excess"`,
	unexplained:      i64 `json:"unexplained"`,
}

// Chain_Task_Token_Usage_Wire is the by_task member of the chain token-usage
// response with ?include=tasks. tasks + no_task = the chain total
// (+ reconciliation.reset_excess); reconciliation is present only when they differ.
Chain_Task_Token_Usage_Wire :: struct {
	tasks:          []Chain_Task_Token_Row_Wire                 `json:"tasks"`,
	work:           Task_Token_Figures_Wire                     `json:"work"`,
	review:         Task_Token_Figures_Wire                     `json:"review"`,
	no_task:        Task_Token_Figures_Wire                     `json:"no_task"`,
	reconciliation: Maybe(Chain_Task_Token_Reconciliation_Wire) `json:"reconciliation,omitempty"`,
}

// TASK_TOKEN_USAGE_INCLUDE_TASKS is the include= value that adds by_task.
TASK_TOKEN_USAGE_INCLUDE_TASKS :: "tasks"
