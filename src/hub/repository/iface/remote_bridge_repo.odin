package iface

import domain "odin_test:hub/domain"

// Remote bridge lifecycle persistence (migration 395). Every write is one statement:
// create inserts the 'disabled' row (idempotent), transition is a compare-and-set
// UPDATE whose audit row a trigger writes. Returned strings are context.allocator.

Remote_Bridge_Get_Proc :: proc(ctx: rawptr, owner: domain.User_ID) -> (domain.Remote_Bridge, bool, domain.Domain_Error)
// ensure creates the owner's row as 'disabled' when absent and returns the row.
Remote_Bridge_Ensure_Proc :: proc(ctx: rawptr, owner: domain.User_ID, now: string) -> (domain.Remote_Bridge, domain.Domain_Error)
// transition applies one change; false (no error) when the state or version moved
// underneath (a Conflict for the caller to re-read). A transition the allowed table
// refuses is a Validation_Failed error and writes nothing.
Remote_Bridge_Transition_Proc :: proc(ctx: rawptr, change: domain.Remote_Bridge_Change) -> (domain.Remote_Bridge, bool, domain.Domain_Error)
Remote_Bridge_List_Transitions_Proc :: proc(ctx: rawptr, owner: domain.User_ID, limit: int) -> ([]domain.Remote_Bridge_Transition, domain.Domain_Error)
// allowed_transitions reads the SQL allowed table (for the parity test).
Remote_Bridge_Allowed_Proc :: proc(ctx: rawptr) -> ([][2]string, domain.Domain_Error)

// find_by_bridge returns the record that names this bridge id (false when none).
Remote_Bridge_Find_By_Bridge_Proc :: proc(ctx: rawptr, bridge_id: string) -> (domain.Remote_Bridge, bool, domain.Domain_Error)
// list_in_states returns every record in one of the given states (startup reconcile).
Remote_Bridge_List_In_States_Proc :: proc(ctx: rawptr, states: []domain.Remote_Bridge_State) -> ([]domain.Remote_Bridge, domain.Domain_Error)
// set_bridge_kind writes bridges.kind (migration 395) for the owner's bridge; false
// when no such bridge row exists.
Remote_Bridge_Set_Kind_Proc :: proc(ctx: rawptr, owner: domain.User_ID, bridge_id: string, remote: bool) -> (bool, domain.Domain_Error)

// other_live_family reports whether the bridge holds an unrevoked token family other
// than family_id (then family_id was superseded, e.g. by a re-enrolment attach).
Remote_Bridge_Other_Live_Family_Proc :: proc(ctx: rawptr, bridge_id, family_id: string) -> (bool, domain.Domain_Error)

// bridge_kind reads bridges.kind ('local' or 'remote'); false when no such bridge.
Remote_Bridge_Kind_Proc :: proc(ctx: rawptr, bridge_id: string) -> (string, bool, domain.Domain_Error)

// set_start stores a start id and boot verifier (migration 397) under the answer's
// guard (domain.Remote_Bridge_Start_Guard); false (no error) when the guard no longer
// holds. Never bumps state_version or updated_at. Clearing happens in transition:
// a move to disabled or needs_reenroll clears both columns in the same statement.
Remote_Bridge_Set_Start_Proc :: proc(ctx: rawptr, answer: domain.Remote_Bridge_Start_Answer) -> (bool, domain.Domain_Error)

// set_enrol_marker records the Enable ceremony's marker (migration 402, C6.1) when the
// record is still disabled or needs_reenroll at expected_version; false (no error)
// when it moved. Never bumps state_version or updated_at. Every transition clears it.
Remote_Bridge_Set_Enrol_Marker_Proc :: proc(ctx: rawptr, owner: domain.User_ID, nonce, expires_at: string, expected_version: i64) -> (bool, domain.Domain_Error)

// clear_enrol_marker clears the marker only while it still holds nonce (compare-and-set);
// false (no error) when it moved on or was already clear. No transition, no version bump.
Remote_Bridge_Clear_Enrol_Marker_Proc :: proc(ctx: rawptr, owner: domain.User_ID, nonce: string) -> (bool, domain.Domain_Error)

// C5.1 metering (migration remote_bridge_008). run_open inserts an open run unless the
// owner already has one (false, no error: at most one open run per owner). run_close
// closes the open run at `at`, never before its start (false when none is open).
Remote_Bridge_Run_Open_Proc :: proc(ctx: rawptr, owner: domain.User_ID, at: string, at_unix: i64, kind: domain.Remote_Bridge_Run_Start_Kind) -> (bool, domain.Domain_Error)
Remote_Bridge_Run_Close_Proc :: proc(ctx: rawptr, owner: domain.User_ID, at: string, at_unix: i64, kind: domain.Remote_Bridge_Run_End_Kind) -> (bool, domain.Domain_Error)
Remote_Bridge_Open_Run_Proc :: proc(ctx: rawptr, owner: domain.User_ID) -> (domain.Remote_Bridge_Run, bool, domain.Domain_Error)
// runs_overlapping returns every run of the owner that overlaps [from_unix, to_unix)
// (an open run overlaps when it started before to_unix). A time-ranged read on the
// runs table, so the answer never depends on paging through transitions.
Remote_Bridge_Runs_Overlapping_Proc :: proc(ctx: rawptr, owner: domain.User_ID, from_unix, to_unix: i64) -> ([]domain.Remote_Bridge_Run, domain.Domain_Error)
// settings_get answers the stored row (false: none stored, the caller uses defaults).
Remote_Bridge_Settings_Get_Proc :: proc(ctx: rawptr, owner: domain.User_ID) -> (domain.Remote_Bridge_Settings, bool, domain.Domain_Error)
// settings_put stores the owner's settings (insert or replace; validation is the
// service's).
Remote_Bridge_Settings_Put_Proc :: proc(ctx: rawptr, owner: domain.User_ID, settings: domain.Remote_Bridge_Settings, now: string) -> domain.Domain_Error

// active_leases counts the owner's active work and review leases granted to bridge_id
// (waiting claims excluded): the usage route's active_leases, C5.3's cap count.
Remote_Bridge_Active_Leases_Proc :: proc(ctx: rawptr, owner: domain.User_ID, bridge_id: string) -> (int, domain.Domain_Error)

// C5.2 (migration remote_bridge_008 columns). None of these is a transition: no
// state_version or updated_at bump.
// set_last_busy writes the idle clock.
Remote_Bridge_Set_Last_Busy_Proc :: proc(ctx: rawptr, owner: domain.User_ID, at: string) -> domain.Domain_Error
// set_hold writes hold_reason (from any value, '' included, to hold) and, when it
// changed, an audit row (reason 'hold:<hold>'). clear_hold clears it only while it is
// still hold (compare-and-set) and audits 'unhold:<hold>'. Answer: whether it changed.
Remote_Bridge_Set_Hold_Proc :: proc(ctx: rawptr, owner: domain.User_ID, hold: string, actor_kind: domain.Remote_Bridge_Actor_Kind, actor_id, now: string) -> (bool, domain.Domain_Error)
Remote_Bridge_Clear_Hold_Proc :: proc(ctx: rawptr, owner: domain.User_ID, hold: string, actor_kind: domain.Remote_Bridge_Actor_Kind, actor_id, now: string) -> (bool, domain.Domain_Error)
// note_stop records a hub stop request: stop_requested_at is set when empty (the first
// request starts the 10 min bound) and an audit row 'stop:<reason>' is written.
Remote_Bridge_Note_Stop_Proc :: proc(ctx: rawptr, owner: domain.User_ID, reason, now: string) -> domain.Domain_Error
// set_stop_failed sets stop_failed_at (never last_error). clear_stop clears both stop
// marks (the container stopped).
Remote_Bridge_Set_Stop_Failed_Proc :: proc(ctx: rawptr, owner: domain.User_ID, at: string) -> domain.Domain_Error
Remote_Bridge_Clear_Stop_Proc :: proc(ctx: rawptr, owner: domain.User_ID) -> domain.Domain_Error
// C5.3: set_alerted moves the owner's alerted_month from expected to month (compare-
// and-set; a missing settings row is the defaults with alerted_month ''). Answer:
// whether it changed (false: another sweep or a raise moved it first).
Remote_Bridge_Set_Alerted_Proc :: proc(ctx: rawptr, owner: domain.User_ID, month, expected, now: string) -> (bool, domain.Domain_Error)
// C5.4 (migration remote_bridge_009): the hub-wide kill switch row. switch_set writes
// paused and moves version; switch_bump moves version only (a per-account pause or
// resume, so a running hub notices a CLI change and re-runs placement).
Remote_Bridge_Switch_Get_Proc :: proc(ctx: rawptr) -> (domain.Remote_Bridge_Switch, domain.Domain_Error)
Remote_Bridge_Switch_Set_Proc :: proc(ctx: rawptr, paused: bool, actor, now: string) -> domain.Domain_Error
Remote_Bridge_Switch_Bump_Proc :: proc(ctx: rawptr, actor, now: string) -> domain.Domain_Error
// switch_set_forced records whether the running hub is env-forced (no version move).
Remote_Bridge_Switch_Set_Forced_Proc :: proc(ctx: rawptr, forced: bool) -> domain.Domain_Error
// The per-account pause (remote_bridge_paused_owners). owner_pause_set/clear answer
// whether the row changed; paused_owners lists every paused account.
Remote_Bridge_Owner_Pause_Set_Proc :: proc(ctx: rawptr, owner: domain.User_ID, actor, now: string) -> (bool, domain.Domain_Error)
Remote_Bridge_Owner_Pause_Clear_Proc :: proc(ctx: rawptr, owner: domain.User_ID) -> (bool, domain.Domain_Error)
Remote_Bridge_Owner_Paused_Proc :: proc(ctx: rawptr, owner: domain.User_ID) -> (bool, domain.Domain_Error)
Remote_Bridge_Paused_Owners_Proc :: proc(ctx: rawptr) -> ([]domain.User_ID, domain.Domain_Error)

Remote_Bridge_Repository :: struct {
	ctx:              rawptr,
	get:              Remote_Bridge_Get_Proc,
	ensure:           Remote_Bridge_Ensure_Proc,
	transition:       Remote_Bridge_Transition_Proc,
	list_transitions: Remote_Bridge_List_Transitions_Proc,
	allowed:          Remote_Bridge_Allowed_Proc,
	find_by_bridge:   Remote_Bridge_Find_By_Bridge_Proc,
	list_in_states:   Remote_Bridge_List_In_States_Proc,
	set_bridge_kind:  Remote_Bridge_Set_Kind_Proc,
	other_live_family: Remote_Bridge_Other_Live_Family_Proc,
	bridge_kind:       Remote_Bridge_Kind_Proc,
	set_start:         Remote_Bridge_Set_Start_Proc,
	set_enrol_marker:  Remote_Bridge_Set_Enrol_Marker_Proc,
	clear_enrol_marker: Remote_Bridge_Clear_Enrol_Marker_Proc,
	run_open:           Remote_Bridge_Run_Open_Proc,
	run_close:          Remote_Bridge_Run_Close_Proc,
	open_run:           Remote_Bridge_Open_Run_Proc,
	runs_overlapping:   Remote_Bridge_Runs_Overlapping_Proc,
	settings_get:       Remote_Bridge_Settings_Get_Proc,
	settings_put:       Remote_Bridge_Settings_Put_Proc,
	active_leases:      Remote_Bridge_Active_Leases_Proc,
	set_last_busy:      Remote_Bridge_Set_Last_Busy_Proc,
	set_hold:           Remote_Bridge_Set_Hold_Proc,
	clear_hold:         Remote_Bridge_Clear_Hold_Proc,
	note_stop:          Remote_Bridge_Note_Stop_Proc,
	set_stop_failed:    Remote_Bridge_Set_Stop_Failed_Proc,
	clear_stop:         Remote_Bridge_Clear_Stop_Proc,
	switch_get:         Remote_Bridge_Switch_Get_Proc,
	switch_set:         Remote_Bridge_Switch_Set_Proc,
	switch_bump:        Remote_Bridge_Switch_Bump_Proc,
	switch_set_forced:  Remote_Bridge_Switch_Set_Forced_Proc,
	owner_pause_set:    Remote_Bridge_Owner_Pause_Set_Proc,
	owner_pause_clear:  Remote_Bridge_Owner_Pause_Clear_Proc,
	owner_paused:       Remote_Bridge_Owner_Paused_Proc,
	paused_owners:      Remote_Bridge_Paused_Owners_Proc,
	set_alerted:        Remote_Bridge_Set_Alerted_Proc,
}

remote_bridge_bridge_kind :: proc(repo: ^Remote_Bridge_Repository, bridge_id: string) -> (string, bool, domain.Domain_Error) {
	if repo == nil || repo.bridge_kind == nil do return "", false, remote_bridge_unconfigured()
	return repo.bridge_kind(repo.ctx, bridge_id)
}

@(private = "file")
remote_bridge_unconfigured :: proc() -> domain.Domain_Error {
	return domain.domain_error(.Internal_Error, "remote bridge repository is not configured")
}

remote_bridge_get :: proc(repo: ^Remote_Bridge_Repository, owner: domain.User_ID) -> (domain.Remote_Bridge, bool, domain.Domain_Error) {
	if repo == nil || repo.get == nil do return {}, false, remote_bridge_unconfigured()
	return repo.get(repo.ctx, owner)
}

remote_bridge_ensure :: proc(repo: ^Remote_Bridge_Repository, owner: domain.User_ID, now: string) -> (domain.Remote_Bridge, domain.Domain_Error) {
	if repo == nil || repo.ensure == nil do return {}, remote_bridge_unconfigured()
	return repo.ensure(repo.ctx, owner, now)
}

remote_bridge_transition :: proc(repo: ^Remote_Bridge_Repository, change: domain.Remote_Bridge_Change) -> (domain.Remote_Bridge, bool, domain.Domain_Error) {
	if repo == nil || repo.transition == nil do return {}, false, remote_bridge_unconfigured()
	return repo.transition(repo.ctx, change)
}

remote_bridge_list_transitions :: proc(repo: ^Remote_Bridge_Repository, owner: domain.User_ID, limit: int) -> ([]domain.Remote_Bridge_Transition, domain.Domain_Error) {
	if repo == nil || repo.list_transitions == nil do return nil, remote_bridge_unconfigured()
	return repo.list_transitions(repo.ctx, owner, limit)
}

remote_bridge_allowed :: proc(repo: ^Remote_Bridge_Repository) -> ([][2]string, domain.Domain_Error) {
	if repo == nil || repo.allowed == nil do return nil, remote_bridge_unconfigured()
	return repo.allowed(repo.ctx)
}

remote_bridge_find_by_bridge :: proc(repo: ^Remote_Bridge_Repository, bridge_id: string) -> (domain.Remote_Bridge, bool, domain.Domain_Error) {
	if repo == nil || repo.find_by_bridge == nil do return {}, false, remote_bridge_unconfigured()
	return repo.find_by_bridge(repo.ctx, bridge_id)
}

remote_bridge_list_in_states :: proc(repo: ^Remote_Bridge_Repository, states: []domain.Remote_Bridge_State) -> ([]domain.Remote_Bridge, domain.Domain_Error) {
	if repo == nil || repo.list_in_states == nil do return nil, remote_bridge_unconfigured()
	return repo.list_in_states(repo.ctx, states)
}

remote_bridge_set_bridge_kind :: proc(repo: ^Remote_Bridge_Repository, owner: domain.User_ID, bridge_id: string, remote: bool) -> (bool, domain.Domain_Error) {
	if repo == nil || repo.set_bridge_kind == nil do return false, remote_bridge_unconfigured()
	return repo.set_bridge_kind(repo.ctx, owner, bridge_id, remote)
}

remote_bridge_other_live_family :: proc(repo: ^Remote_Bridge_Repository, bridge_id, family_id: string) -> (bool, domain.Domain_Error) {
	if repo == nil || repo.other_live_family == nil do return false, remote_bridge_unconfigured()
	return repo.other_live_family(repo.ctx, bridge_id, family_id)
}

remote_bridge_set_start :: proc(repo: ^Remote_Bridge_Repository, answer: domain.Remote_Bridge_Start_Answer) -> (bool, domain.Domain_Error) {
	if repo == nil || repo.set_start == nil do return false, remote_bridge_unconfigured()
	return repo.set_start(repo.ctx, answer)
}

remote_bridge_set_enrol_marker :: proc(repo: ^Remote_Bridge_Repository, owner: domain.User_ID, nonce, expires_at: string, expected_version: i64) -> (bool, domain.Domain_Error) {
	if repo == nil || repo.set_enrol_marker == nil do return false, remote_bridge_unconfigured()
	return repo.set_enrol_marker(repo.ctx, owner, nonce, expires_at, expected_version)
}

remote_bridge_clear_enrol_marker :: proc(repo: ^Remote_Bridge_Repository, owner: domain.User_ID, nonce: string) -> (bool, domain.Domain_Error) {
	if repo == nil || repo.clear_enrol_marker == nil do return false, remote_bridge_unconfigured()
	return repo.clear_enrol_marker(repo.ctx, owner, nonce)
}

remote_bridge_run_open :: proc(repo: ^Remote_Bridge_Repository, owner: domain.User_ID, at: string, at_unix: i64, kind: domain.Remote_Bridge_Run_Start_Kind) -> (bool, domain.Domain_Error) {
	if repo == nil || repo.run_open == nil do return false, remote_bridge_unconfigured()
	return repo.run_open(repo.ctx, owner, at, at_unix, kind)
}

remote_bridge_run_close :: proc(repo: ^Remote_Bridge_Repository, owner: domain.User_ID, at: string, at_unix: i64, kind: domain.Remote_Bridge_Run_End_Kind) -> (bool, domain.Domain_Error) {
	if repo == nil || repo.run_close == nil do return false, remote_bridge_unconfigured()
	return repo.run_close(repo.ctx, owner, at, at_unix, kind)
}

remote_bridge_open_run :: proc(repo: ^Remote_Bridge_Repository, owner: domain.User_ID) -> (domain.Remote_Bridge_Run, bool, domain.Domain_Error) {
	if repo == nil || repo.open_run == nil do return {}, false, remote_bridge_unconfigured()
	return repo.open_run(repo.ctx, owner)
}

remote_bridge_runs_overlapping :: proc(repo: ^Remote_Bridge_Repository, owner: domain.User_ID, from_unix, to_unix: i64) -> ([]domain.Remote_Bridge_Run, domain.Domain_Error) {
	if repo == nil || repo.runs_overlapping == nil do return nil, remote_bridge_unconfigured()
	return repo.runs_overlapping(repo.ctx, owner, from_unix, to_unix)
}

remote_bridge_settings_get :: proc(repo: ^Remote_Bridge_Repository, owner: domain.User_ID) -> (domain.Remote_Bridge_Settings, bool, domain.Domain_Error) {
	if repo == nil || repo.settings_get == nil do return {}, false, remote_bridge_unconfigured()
	return repo.settings_get(repo.ctx, owner)
}

remote_bridge_settings_put :: proc(repo: ^Remote_Bridge_Repository, owner: domain.User_ID, settings: domain.Remote_Bridge_Settings, now: string) -> domain.Domain_Error {
	if repo == nil || repo.settings_put == nil do return remote_bridge_unconfigured()
	return repo.settings_put(repo.ctx, owner, settings, now)
}

remote_bridge_active_leases :: proc(repo: ^Remote_Bridge_Repository, owner: domain.User_ID, bridge_id: string) -> (int, domain.Domain_Error) {
	if repo == nil || repo.active_leases == nil do return 0, remote_bridge_unconfigured()
	return repo.active_leases(repo.ctx, owner, bridge_id)
}

remote_bridge_set_last_busy :: proc(repo: ^Remote_Bridge_Repository, owner: domain.User_ID, at: string) -> domain.Domain_Error {
	if repo == nil || repo.set_last_busy == nil do return remote_bridge_unconfigured()
	return repo.set_last_busy(repo.ctx, owner, at)
}

remote_bridge_set_hold :: proc(repo: ^Remote_Bridge_Repository, owner: domain.User_ID, hold: string, actor_kind: domain.Remote_Bridge_Actor_Kind, actor_id, now: string) -> (bool, domain.Domain_Error) {
	if repo == nil || repo.set_hold == nil do return false, remote_bridge_unconfigured()
	return repo.set_hold(repo.ctx, owner, hold, actor_kind, actor_id, now)
}

remote_bridge_clear_hold :: proc(repo: ^Remote_Bridge_Repository, owner: domain.User_ID, hold: string, actor_kind: domain.Remote_Bridge_Actor_Kind, actor_id, now: string) -> (bool, domain.Domain_Error) {
	if repo == nil || repo.clear_hold == nil do return false, remote_bridge_unconfigured()
	return repo.clear_hold(repo.ctx, owner, hold, actor_kind, actor_id, now)
}

remote_bridge_note_stop :: proc(repo: ^Remote_Bridge_Repository, owner: domain.User_ID, reason, now: string) -> domain.Domain_Error {
	if repo == nil || repo.note_stop == nil do return remote_bridge_unconfigured()
	return repo.note_stop(repo.ctx, owner, reason, now)
}

remote_bridge_set_stop_failed :: proc(repo: ^Remote_Bridge_Repository, owner: domain.User_ID, at: string) -> domain.Domain_Error {
	if repo == nil || repo.set_stop_failed == nil do return remote_bridge_unconfigured()
	return repo.set_stop_failed(repo.ctx, owner, at)
}

remote_bridge_clear_stop :: proc(repo: ^Remote_Bridge_Repository, owner: domain.User_ID) -> domain.Domain_Error {
	if repo == nil || repo.clear_stop == nil do return remote_bridge_unconfigured()
	return repo.clear_stop(repo.ctx, owner)
}

remote_bridge_switch_get :: proc(repo: ^Remote_Bridge_Repository) -> (domain.Remote_Bridge_Switch, domain.Domain_Error) {
	if repo == nil || repo.switch_get == nil do return {}, remote_bridge_unconfigured()
	return repo.switch_get(repo.ctx)
}

remote_bridge_switch_set :: proc(repo: ^Remote_Bridge_Repository, paused: bool, actor, now: string) -> domain.Domain_Error {
	if repo == nil || repo.switch_set == nil do return remote_bridge_unconfigured()
	return repo.switch_set(repo.ctx, paused, actor, now)
}

remote_bridge_switch_bump :: proc(repo: ^Remote_Bridge_Repository, actor, now: string) -> domain.Domain_Error {
	if repo == nil || repo.switch_bump == nil do return remote_bridge_unconfigured()
	return repo.switch_bump(repo.ctx, actor, now)
}

remote_bridge_switch_set_forced :: proc(repo: ^Remote_Bridge_Repository, forced: bool) -> domain.Domain_Error {
	if repo == nil || repo.switch_set_forced == nil do return remote_bridge_unconfigured()
	return repo.switch_set_forced(repo.ctx, forced)
}

remote_bridge_owner_pause_set :: proc(repo: ^Remote_Bridge_Repository, owner: domain.User_ID, actor, now: string) -> (bool, domain.Domain_Error) {
	if repo == nil || repo.owner_pause_set == nil do return false, remote_bridge_unconfigured()
	return repo.owner_pause_set(repo.ctx, owner, actor, now)
}

remote_bridge_owner_pause_clear :: proc(repo: ^Remote_Bridge_Repository, owner: domain.User_ID) -> (bool, domain.Domain_Error) {
	if repo == nil || repo.owner_pause_clear == nil do return false, remote_bridge_unconfigured()
	return repo.owner_pause_clear(repo.ctx, owner)
}

remote_bridge_owner_paused :: proc(repo: ^Remote_Bridge_Repository, owner: domain.User_ID) -> (bool, domain.Domain_Error) {
	if repo == nil || repo.owner_paused == nil do return false, remote_bridge_unconfigured()
	return repo.owner_paused(repo.ctx, owner)
}

remote_bridge_paused_owners :: proc(repo: ^Remote_Bridge_Repository) -> ([]domain.User_ID, domain.Domain_Error) {
	if repo == nil || repo.paused_owners == nil do return nil, remote_bridge_unconfigured()
	return repo.paused_owners(repo.ctx)
}

remote_bridge_set_alerted :: proc(repo: ^Remote_Bridge_Repository, owner: domain.User_ID, month, expected, now: string) -> (bool, domain.Domain_Error) {
	if repo == nil || repo.set_alerted == nil do return false, remote_bridge_unconfigured()
	return repo.set_alerted(repo.ctx, owner, month, expected, now)
}
