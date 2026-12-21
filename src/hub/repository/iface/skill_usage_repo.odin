package iface

import domain "odin_test:hub/domain"

// Skill usage storage (docs/plans/skills-catalog-and-usage.md §2.3, §3.3,
// §5.4): id-only load events, their daily rollup, and each instance's current
// delivery state. Strings in rows are borrowed for the call.

Skill_Usage_Event_Row :: struct {
	event_id:       string,
	owner_user_id:  string,
	skill_kind:     string,
	skill_ref:      string,
	skill_revision: i64,
	agent_id:       string,
	instance_id:    string,
	chain_id:       string,
	task_id:        string,
	project_id:     string,
	bridge_id:      string,
	provider:       string,
	signal:         string,
	occurred_at:    string, // RFC 3339 UTC; its date is the rollup day
}

Skill_Delivery_Row :: struct {
	skill_kind: string,
	skill_ref:  string,
	revision:   i64,
	status:     string,
	reason:     string,
}

// One instance's full delivered table. day is the UTC date the delivered
// counter is added to; provider keys that rollup row.
Skill_Delivery_Write :: struct {
	instance_id:   string,
	owner_user_id: string,
	agent_id:      string,
	bridge_id:     string,
	provider:      string,
	run_count:     i64,
	reported_at:   string,
	day:           string,
	items:         []Skill_Delivery_Row,
}

// Read side (§3.2). Empty filter strings match anything. from/to bound the
// UTC day (daily) or occurred_at (events), inclusive; "" leaves a side open.
Skill_Usage_Query :: struct {
	owner_user_id: string,
	skill_kind:    string,
	skill_ref:     string,
	agent_id:      string,
	provider:      string,
	from:          string,
	to:            string,
	group_by:      string, // "day" | "skill" | "agent" | "provider" | "chain"
	from_events:   bool,   // read skill_usage_events instead of the daily rollup
	limit:         int,
}

Skill_Usage_Group_Row :: struct {
	key:        string, // day, agent_id, provider or chain_id; "" for skill groups
	skill_kind: string, // set for group_by "skill"
	skill_ref:  string,
	loads:      i64,
	delivered:  i64,
}

Skill_Usage_Event_Query :: struct {
	owner_user_id: string,
	skill_kind:    string,
	skill_ref:     string,
	agent_id:      string,
	before_seq:    i64, // keyset: rows with seq < before_seq; 0 = newest
	limit:         int,
}

Skill_Usage_Event_Record :: struct {
	seq: i64,
	using row: Skill_Usage_Event_Row,
}

// Per skill: loads since since_day (UTC date, inclusive) and the last use: the
// newest raw event, else the newest rollup day with loads.
Skill_Usage_Skill_Stats :: struct {
	skill_kind:   string,
	skill_ref:    string,
	loads:        i64,
	last_used_at: string,
}

Skill_Usage_Repository :: struct {
	ctx: rawptr,
	// INSERT OR IGNORE on event_id; skill_usage_daily.loads grows by one only
	// for rows actually inserted, in the same transaction. Returns that count.
	record_events:      proc(ctx: rawptr, rows: []Skill_Usage_Event_Row) -> (inserted: int, err: domain.Domain_Error),
	// Replaces the instance's skill_deliveries rows in one transaction and adds
	// one delivered to the rollup per item that is newly delivered or has a new
	// revision. Returns that count.
	replace_deliveries: proc(ctx: rawptr, write: Skill_Delivery_Write) -> (newly_delivered: int, err: domain.Domain_Error),
	// True when a catalog skill_id or memory_id belongs to owner.
	ref_owned:          proc(ctx: rawptr, owner, skill_kind, skill_ref: string) -> (owned: bool, err: domain.Domain_Error),
	// Deletes events that occurred before events_before; delivery rows reported
	// before deliveries_before whose instance is not running; and delivery rows
	// whose instance no longer exists. Rollups are never pruned.
	prune:              proc(ctx: rawptr, events_before, deliveries_before: string) -> (events, deliveries: int, err: domain.Domain_Error),
	// Grouped loads/delivered, at most query.limit groups. Rows are allocated
	// with context.allocator (strings included).
	aggregate:          proc(ctx: rawptr, query: Skill_Usage_Query) -> ([]Skill_Usage_Group_Row, domain.Domain_Error),
	// Raw events newest first, at most query.limit rows.
	list_events:        proc(ctx: rawptr, query: Skill_Usage_Event_Query) -> ([]Skill_Usage_Event_Record, domain.Domain_Error),
	// One row per skill the owner has any usage for.
	skill_stats:        proc(ctx: rawptr, owner, since_day: string) -> ([]Skill_Usage_Skill_Stats, domain.Domain_Error),
	// One row per bridge holding skill_deliveries rows for the skill.
	bridge_deliveries:  proc(ctx: rawptr, owner, skill_kind, skill_ref: string) -> ([]Skill_Bridge_Delivery_Row, domain.Domain_Error),
}

Skill_Bridge_Delivery_Row :: struct {
	bridge_id:        string,
	delivered:        int,
	skipped:          int,
	revision:         i64,
	last_reported_at: string,
	reason:           string,
}
