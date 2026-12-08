package iface

import contracts "odin_test:contracts"

Telemetry_Store :: struct {
	ctx: rawptr,
	get_default: proc(ctx: rawptr, owner: string) -> (enabled, ok: bool),
	set_default: proc(ctx: rawptr, owner: string, enabled: bool) -> bool,
	// true only when this call stored a new window (gate on, not a duplicate).
	ingest: proc(ctx: rawptr, bridge_id: string, start: i64, rows_json: string) -> bool,
	activity: proc(ctx: rawptr, owner, metric: string, from_s, to_s: i64) -> ([]i64, bool),
	uptime: proc(ctx: rawptr, owner, bridge_id: string, from_ms: i64) -> ([]Telemetry_Uptime_Transition, bool),
	recall: proc(ctx: rawptr, owner, bridge_id: string, from_ms: i64) -> ([]Telemetry_Rollup, bool),
	// usage.* rows (per provider) of a consenting bridge.
	usage: proc(ctx: rawptr, owner, bridge_id: string, from_ms: i64) -> ([]Telemetry_Rollup, bool),
}

Telemetry_Uptime_Transition :: struct { at_ms: i64, online: bool }

Telemetry_Rollup :: struct {
	window_start_ms: i64,
	row: contracts.Telemetry_Row,
}
