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
}
