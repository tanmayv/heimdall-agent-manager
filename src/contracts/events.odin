package contracts

import "core:encoding/json"

// Agent events travel through the bridge envelope. Identity is derived from
// authentication; none of these requests accepts owner/subscriber ids.
Events_Next_Input :: struct {
	wait_ms, limit: int,
}
Events_Ack_Input :: struct {
	event_ids: []string,
}
Events_Watch_Input :: struct {
	chain_id: string,
}

// The public event catalog: every type a catalog replay returns, and the only
// types `agent sleep --wake-on` accepts. Shared by the hub's replay filter and
// ham-ctl's validation so the two cannot drift.
EVENT_CATALOG_TYPES :: []string{
	"chain.state", "task.state", "task.review_requested_from_user", "task.blocked_on_human",
	"task.requirements_changed", "task.review_verdict", "task.merge_conflict", "task.lease_stalled",
	"chain.work_finished", "chain.knowledge_check",
}
event_catalog_type :: proc(typ: string) -> bool {
	for known in EVENT_CATALOG_TYPES do if known == typ do return true
	return false
}

// C9 (plan task_18f434cd09cee201 rev 2, §2 9.1): `ham-ctl agent sleep`. The
// caller's instance stops and is woken by an event of a listed type, or at
// `until` (RFC 3339, in the future, at most AGENT_SLEEP_MAX_DAYS ahead).
Agent_Sleep_Input :: struct {
	wake_on: []string,
	until:   string,
}
AGENT_SLEEP_MAX_DAYS :: 7

// catalog_cursor is an opaque decimal HEIM_EVENTS sequence. It never replaces
// the per-connection UI stream_epoch/stream_seq transport watermark.
Catalog_Replay_Input :: struct {
	catalog_cursor: string,
	limit: int,
}

// Public catalog/producer envelope. Internal timer messages are a separate wire shape.
Event_Entity :: struct { kind, id: string }
Event_Envelope :: struct {
 event_id, type, class, owner_user_id: string,
 entity: Event_Entity,
 entity_version: i64,
 actor, occurred_at: string,
 data: json.Object,
 topic_key: string `json:"topic_key,omitempty"`,
 topic_generation: i64 `json:"topic_generation,omitempty"`,
}
