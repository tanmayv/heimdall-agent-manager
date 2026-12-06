package contracts

import "core:encoding/json"

// Generic Bridge-to-Hub events (REQ-TOPQ-4). The Hub accepts only registered
// types, dedups by idempotency key and fires accepted events through its
// event outbox. Data holds ids, enums, numbers, booleans and sealed vault
// tokens only.
Bridge_Events_Path :: "/api/v1/bridge/events"
Bridge_Event_Batch_Max :: 32
Bridge_Event_Max_Body :: 64 * 1024

Bridge_Event_Entity :: struct {
	kind, id: string,
}

Bridge_Event :: struct {
	type, idempotency_key: string,
	entity: Bridge_Event_Entity,
	data: json.Value,
	occurred_at: string,
}

Bridge_Events_Input :: struct {
	events: []Bridge_Event,
}

// status: accepted | duplicate | rejected. reason (rejected only):
// unknown_type | invalid_data | foreign_entity | stale | rate_limited |
// daily_cap | internal_error. internal_error is safe to retry.
Bridge_Event_Result :: struct {
	index: int `json:"index"`,
	status: string `json:"status"`,
	reason: string `json:"reason,omitempty"`,
	event_id: string `json:"event_id,omitempty"`,
}
