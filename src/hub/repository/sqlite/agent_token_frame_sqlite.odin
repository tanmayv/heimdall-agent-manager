package sqlite

// Task-level token usage recording (chain "Task-level token usage", REQ-TTU-2;
// plan sections 4.1 and 5). agent_apply_token_frame_sqlite applies the token
// members of one agent_instance_status frame in ONE transaction:
//   1. the final: the guarded totals UPDATE (agent_add_token_totals_on), then
//      its delta against the run's reading to the run's last bucket;
//   2. promotion of a stale uncounted stored snapshot (same guard), which
//      closes that run's reading and adds nothing (except a legacy run);
//   3. the snapshot UPDATE (agent_update_token_usage_on);
//   4. the snapshot's delta against its run's reading, to the bucket that
//      domain.task_token_select_bucket picks, and the reading itself.
// Bucket writes follow the lifetime guards exactly (domain.task_token_delta),
// so sum(buckets) - reset_excess never exceeds the instance's lifetime figure.
//
// Locking: the same as the skill repository writes on the shared connection:
// the repository write gate (tx_mutex), then the connection mutex, then
// BEGIN IMMEDIATE; inside this thread's unit of work a SAVEPOINT instead (the
// UoW already holds the gate). No taskv2 unit of work is opened and nothing
// takes state_mutex, so the order tx_mutex -> state_mutex is kept.

import "core:c"
import "core:fmt"
import "core:strings"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"

@(private = "file")
Atf_Instance :: struct {
	owner_user_id: string,
	agent_id:      string,
	chain_id:      string,
	state:         domain.Task_Token_Counted_State,
	usage_json:    string,
}

@(private = "file")
Atf_Scope :: struct {
	conn:      ^Conn,
	guard:     Repository_Tx_Guard,
	mutex:     rawptr,
	began:     bool,
	committed: bool,
	nested:    bool,
}

@(private = "file")
atf_begin :: proc(conn: ^Conn) -> (scope: Atf_Scope, ok: bool) {
	scope.conn = conn
	if tx_thread_owns_uow() {
		scope.nested = true
		if !exec(conn, "SAVEPOINT token_frame;") do return scope, false
		scope.began = true
		return scope, true
	}
	scope.guard = tx_repository_enter(.Write)
	scope.mutex = sqlite3_db_mutex(conn.db)
	sqlite3_mutex_enter(scope.mutex)
	if !exec(conn, "BEGIN IMMEDIATE;") do return scope, false
	scope.began = true
	return scope, true
}

@(private = "file")
atf_commit :: proc(scope: ^Atf_Scope) -> bool {
	if !exec(scope.conn, "RELEASE token_frame;" if scope.nested else "COMMIT;") do return false
	scope.committed = true
	return true
}

@(private = "file")
atf_end :: proc(scope: ^Atf_Scope) {
	if scope.began && !scope.committed {
		_ = exec(scope.conn, "ROLLBACK TO token_frame; RELEASE token_frame;" if scope.nested else "ROLLBACK;")
	}
	if scope.mutex != nil do sqlite3_mutex_leave(scope.mutex)
	tx_repository_leave(scope.guard)
}

@(private = "file")
atf_error :: proc(what: string) -> domain.Domain_Error {
	return domain.domain_error(.Internal_Error, what)
}

// atf_load_instance reads what the frame needs, inside the transaction. Strings
// are temp-allocated.
@(private = "file")
atf_load_instance :: proc(db: sqlite3, instance_id, bridge_id: string) -> (inst: Atf_Instance, found: bool, err: domain.Domain_Error) {
	stmt: sqlite3_stmt = nil
	query := "SELECT owner_user_id, agent_id, COALESCE(chain_id, ''), COALESCE(token_totals_last_run, -1), COALESCE(token_usage_json, '') FROM agent_instances WHERE agent_instance_id = ?1 AND bridge_id = ?2 AND kind = 'agent';"
	if sqlite3_prepare_v2(db, cstring(raw_data(query)), -1, &stmt, nil) != SQLITE_OK do return {}, false, atf_error("failed to prepare token frame instance read")
	defer sqlite3_finalize(stmt)
	bind_text(stmt, 1, instance_id); bind_text(stmt, 2, bridge_id)
	rc := sqlite3_step(stmt)
	if rc == SQLITE_DONE do return {}, false, {}
	if rc != SQLITE_ROW do return {}, false, atf_error("token frame instance read failed")
	last := sqlite3_column_int64(stmt, 3)
	inst = Atf_Instance{
		owner_user_id = strings.clone(column_text_unowned(stmt, 0), context.temp_allocator),
		agent_id = strings.clone(column_text_unowned(stmt, 1), context.temp_allocator),
		chain_id = strings.clone(column_text_unowned(stmt, 2), context.temp_allocator),
		state = domain.Task_Token_Counted_State{has_totals = last >= 0, last_run = int(max(last, 0))},
		usage_json = strings.clone(column_text_unowned(stmt, 4), context.temp_allocator),
	}
	return inst, true, {}
}

@(private = "file")
ATF_READING_COLUMNS :: "agent_instance_id, run_count, epoch, input_uncached, cache_read, cache_write, consumed_output, reasoning, cost_usd_micros, tool_calls, tail_open, reset_input_uncached, reset_cache_read, reset_cache_write, reset_consumed_output, reset_reasoning, reset_cost_usd_micros, reset_tool_calls, last_chain_id, last_task_id, last_attempt_no, last_role, updated_at"

// atf_load_reading reads the reading of (instance, run). Strings are temp-allocated.
@(private = "file")
atf_load_reading :: proc(db: sqlite3, instance_id: string, run_count: int) -> (Maybe(domain.Agent_Token_Reading), domain.Domain_Error) {
	stmt: sqlite3_stmt = nil
	query := "SELECT " + ATF_READING_COLUMNS + " FROM agent_token_readings WHERE agent_instance_id = ?1 AND run_count = ?2;"
	if sqlite3_prepare_v2(db, cstring(raw_data(query)), -1, &stmt, nil) != SQLITE_OK do return nil, atf_error("failed to prepare token reading read")
	defer sqlite3_finalize(stmt)
	bind_text(stmt, 1, instance_id); sqlite3_bind_int64(stmt, 2, i64(run_count))
	rc := sqlite3_step(stmt)
	if rc == SQLITE_DONE do return nil, {}
	if rc != SQLITE_ROW do return nil, atf_error("token reading read failed")
	tmp :: proc(stmt: sqlite3_stmt, i: int) -> string { return strings.clone(column_text_unowned(stmt, i), context.temp_allocator) }
	i64_at :: proc(stmt: sqlite3_stmt, i: int) -> i64 { return sqlite3_column_int64(stmt, c.int(i)) }
	r := domain.Agent_Token_Reading{
		agent_instance_id = tmp(stmt, 0),
		run_count = int(i64_at(stmt, 1)),
		epoch = tmp(stmt, 2),
		meter = domain.Task_Token_Meter{i64_at(stmt, 3), i64_at(stmt, 4), i64_at(stmt, 5), i64_at(stmt, 6), i64_at(stmt, 7), i64_at(stmt, 8), i64_at(stmt, 9)},
		tail_open = i64_at(stmt, 10) != 0,
		reset_excess = domain.Task_Token_Meter{i64_at(stmt, 11), i64_at(stmt, 12), i64_at(stmt, 13), i64_at(stmt, 14), i64_at(stmt, 15), i64_at(stmt, 16), i64_at(stmt, 17)},
		last = domain.Task_Token_Bucket_Key{chain_id = tmp(stmt, 18), task_id = tmp(stmt, 19), attempt_no = int(i64_at(stmt, 20)), role = tmp(stmt, 21)},
		updated_at = tmp(stmt, 22),
	}
	return r, {}
}

@(private = "file")
atf_save_reading :: proc(db: sqlite3, r: domain.Agent_Token_Reading) -> domain.Domain_Error {
	stmt: sqlite3_stmt = nil
	query := "INSERT OR REPLACE INTO agent_token_readings (" + ATF_READING_COLUMNS + ") VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, ?15, ?16, ?17, ?18, ?19, ?20, ?21, ?22, ?23);"
	if sqlite3_prepare_v2(db, cstring(raw_data(query)), -1, &stmt, nil) != SQLITE_OK do return atf_error("failed to prepare token reading save")
	defer sqlite3_finalize(stmt)
	bind_text(stmt, 1, r.agent_instance_id); sqlite3_bind_int64(stmt, 2, i64(r.run_count)); bind_text(stmt, 3, r.epoch)
	m, x := r.meter, r.reset_excess
	meters := [14]i64{m.input_uncached, m.cache_read, m.cache_write, m.consumed_output, m.reasoning, m.cost_usd_micros, m.tool_calls,
		x.input_uncached, x.cache_read, x.cache_write, x.consumed_output, x.reasoning, x.cost_usd_micros, x.tool_calls}
	for v, i in meters[:7] do sqlite3_bind_int64(stmt, c.int(4 + i), v)
	sqlite3_bind_int64(stmt, 11, 1 if r.tail_open else 0)
	for v, i in meters[7:] do sqlite3_bind_int64(stmt, c.int(12 + i), v)
	bind_text(stmt, 19, r.last.chain_id); bind_text(stmt, 20, r.last.task_id); sqlite3_bind_int64(stmt, 21, i64(r.last.attempt_no)); bind_text(stmt, 22, r.last.role)
	bind_text(stmt, 23, r.updated_at)
	rc, _ := step_changes(db, stmt)
	if rc != SQLITE_DONE do return atf_error("token reading could not be saved")
	return {}
}

// atf_close_reading moves the run's reset excess onto the instance and deletes
// the reading: the run is counted and nothing depends on the row afterwards.
@(private = "file")
atf_close_reading :: proc(db: sqlite3, instance_id: string, run_count: int, excess: domain.Task_Token_Meter) -> domain.Domain_Error {
	if excess != (domain.Task_Token_Meter{}) {
		stmt: sqlite3_stmt = nil
		query := "UPDATE agent_instances SET token_reset_excess_input_uncached = token_reset_excess_input_uncached + ?1, token_reset_excess_cache_read = token_reset_excess_cache_read + ?2, token_reset_excess_cache_write = token_reset_excess_cache_write + ?3, token_reset_excess_consumed_output = token_reset_excess_consumed_output + ?4, token_reset_excess_reasoning = token_reset_excess_reasoning + ?5, token_reset_excess_cost_usd_micros = token_reset_excess_cost_usd_micros + ?6, token_reset_excess_tool_calls = token_reset_excess_tool_calls + ?7 WHERE agent_instance_id = ?8;"
		if sqlite3_prepare_v2(db, cstring(raw_data(query)), -1, &stmt, nil) != SQLITE_OK do return atf_error("failed to prepare reset excess update")
		defer sqlite3_finalize(stmt)
		vals := [7]i64{excess.input_uncached, excess.cache_read, excess.cache_write, excess.consumed_output, excess.reasoning, excess.cost_usd_micros, excess.tool_calls}
		for v, i in vals do sqlite3_bind_int64(stmt, c.int(1 + i), v)
		bind_text(stmt, 8, instance_id)
		rc, _ := step_changes(db, stmt)
		if rc != SQLITE_DONE do return atf_error("reset excess could not be saved")
	}
	stmt: sqlite3_stmt = nil
	query := "DELETE FROM agent_token_readings WHERE agent_instance_id = ?1 AND run_count = ?2;"
	if sqlite3_prepare_v2(db, cstring(raw_data(query)), -1, &stmt, nil) != SQLITE_OK do return atf_error("failed to prepare token reading delete")
	defer sqlite3_finalize(stmt)
	bind_text(stmt, 1, instance_id); sqlite3_bind_int64(stmt, 2, i64(run_count))
	rc, _ := step_changes(db, stmt)
	if rc != SQLITE_DONE do return atf_error("token reading could not be deleted")
	return {}
}

// atf_close_dead_readings closes the readings of runs in [lo, hi] that can no
// longer be counted: everything they attributed is gone from the lifetime
// figure, so it moves to the instance's reset excess (like a ledger reset,
// plan 4.1.4) and is reported rather than lost. Two cases:
//   - when run M is counted, runs 1..M-1 still open were skipped (no final, no
//     promotion: the totals guard now needs last_run < R and refuses them);
//   - run 0 (unknown generation) is never counted; its usage leaves the
//     lifetime figure when a snapshot of a known run replaces it.
@(private = "file")
atf_close_dead_readings :: proc(db: sqlite3, instance_id: string, lo, hi: int) -> domain.Domain_Error {
	if hi < lo do return {}
	stmt: sqlite3_stmt = nil
	sum :: "(SELECT COALESCE(SUM(%s + reset_%s), 0) FROM agent_token_readings WHERE agent_instance_id = ?1 AND run_count BETWEEN ?2 AND ?3)"
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, "UPDATE agent_instances SET ")
	channels := [7]string{"input_uncached", "cache_read", "cache_write", "consumed_output", "reasoning", "cost_usd_micros", "tool_calls"}
	for ch, i in channels {
		if i > 0 do strings.write_string(&b, ", ")
		strings.write_string(&b, fmt.tprintf("token_reset_excess_%s = token_reset_excess_%s + "+sum, ch, ch, ch, ch))
	}
	strings.write_string(&b, " WHERE agent_instance_id = ?1 AND EXISTS (SELECT 1 FROM agent_token_readings WHERE agent_instance_id = ?1 AND run_count BETWEEN ?2 AND ?3);")
	query := strings.to_string(b)
	if sqlite3_prepare_v2(db, cstring(raw_data(query)), c.int(len(query)), &stmt, nil) != SQLITE_OK do return atf_error("failed to prepare dead reading excess update")
	defer sqlite3_finalize(stmt)
	bind_text(stmt, 1, instance_id); sqlite3_bind_int64(stmt, 2, i64(lo)); sqlite3_bind_int64(stmt, 3, i64(hi))
	if rc, _ := step_changes(db, stmt); rc != SQLITE_DONE do return atf_error("dead reading excess could not be saved")
	del: sqlite3_stmt = nil
	dq := "DELETE FROM agent_token_readings WHERE agent_instance_id = ?1 AND run_count BETWEEN ?2 AND ?3;"
	if sqlite3_prepare_v2(db, cstring(raw_data(dq)), -1, &del, nil) != SQLITE_OK do return atf_error("failed to prepare dead reading delete")
	defer sqlite3_finalize(del)
	bind_text(del, 1, instance_id); sqlite3_bind_int64(del, 2, i64(lo)); sqlite3_bind_int64(del, 3, i64(hi))
	if rc, _ := step_changes(db, del); rc != SQLITE_DONE do return atf_error("dead readings could not be deleted")
	return {}
}

// atf_add_bucket adds delta to one task bucket. A zero delta writes nothing,
// and a key without a task never reaches the table (it also has a CHECK).
@(private = "file")
atf_add_bucket :: proc(db: sqlite3, inst: Atf_Instance, instance_id: string, key: domain.Task_Token_Bucket_Key, delta: domain.Task_Token_Figures, now: string) -> (bool, domain.Domain_Error) {
	if !domain.task_token_bucket_key_set(key) || !domain.task_token_role_valid(key.role) || domain.task_token_figures_is_zero(delta) do return false, {}
	stmt: sqlite3_stmt = nil
	query := "INSERT INTO task_token_usage (owner_user_id, chain_id, task_id, attempt_no, role, agent_instance_id, agent_id, input_uncached, cache_read, cache_write, consumed_output, reasoning, cost_usd_micros, cost_flags, legacy_tokens, tool_calls, first_at, last_at) " +
		"VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, ?15, ?16, ?17, ?17) " +
		"ON CONFLICT(task_id, attempt_no, role, agent_instance_id) DO UPDATE SET input_uncached = input_uncached + excluded.input_uncached, cache_read = cache_read + excluded.cache_read, cache_write = cache_write + excluded.cache_write, consumed_output = consumed_output + excluded.consumed_output, reasoning = reasoning + excluded.reasoning, cost_usd_micros = cost_usd_micros + excluded.cost_usd_micros, cost_flags = cost_flags | excluded.cost_flags, legacy_tokens = legacy_tokens + excluded.legacy_tokens, tool_calls = tool_calls + excluded.tool_calls, last_at = excluded.last_at;"
	if sqlite3_prepare_v2(db, cstring(raw_data(query)), -1, &stmt, nil) != SQLITE_OK do return false, atf_error("failed to prepare task token bucket upsert")
	defer sqlite3_finalize(stmt)
	bind_text(stmt, 1, inst.owner_user_id); bind_text(stmt, 2, key.chain_id); bind_text(stmt, 3, key.task_id)
	sqlite3_bind_int64(stmt, 4, i64(key.attempt_no)); bind_text(stmt, 5, key.role); bind_text(stmt, 6, instance_id); bind_text(stmt, 7, inst.agent_id)
	d := delta
	vals := [9]i64{d.consumed_input, d.consumed_cache_read, d.consumed_cache_write, d.consumed_output, d.consumed_reasoning, d.cost_usd_micros, i64(d.cost_flags), d.legacy_tokens, d.tool_calls}
	for v, i in vals do sqlite3_bind_int64(stmt, c.int(8 + i), v)
	bind_text(stmt, 17, now)
	rc, _ := step_changes(db, stmt)
	if rc != SQLITE_DONE do return false, atf_error("task token bucket could not be saved")
	return true, {}
}

// atf_count_run applies a Final or Promotion of `run` whose totals UPDATE
// accepted it: the delta goes to the run's own last bucket and the reading is
// closed. inst.state is advanced to the counted run.
@(private = "file")
atf_count_run :: proc(db: sqlite3, frame: iface.Agent_Token_Frame, inst: ^Atf_Instance, kind: domain.Task_Token_Input_Kind, u: domain.Agent_Token_Usage, state_before: domain.Task_Token_Counted_State) -> (attributed: bool, err: domain.Domain_Error) {
	reading: Maybe(domain.Agent_Token_Reading)
	if reading, err = atf_load_reading(db, frame.instance_id, u.run_count); err.code != .None do return
	delta := domain.task_token_delta(kind, u, state_before, reading, true)
	if delta.outcome != .Closed do return
	choice := domain.task_token_select_bucket(domain.Task_Token_Bucket_Input{kind = kind, instance_chain = inst.chain_id, claim = frame.claim,
		coordinator = frame.coordinator, activity_status = frame.activity_status, reading = reading, legacy = !u.has_consumption})
	if choice.source != .None {
		if attributed, err = atf_add_bucket(db, inst^, frame.instance_id, choice.key, delta.delta, frame.now); err.code != .None do return
	}
	if err = atf_close_reading(db, frame.instance_id, u.run_count, delta.excess_to_instance); err.code != .None do return
	err = atf_close_dead_readings(db, frame.instance_id, 1, u.run_count - 1)
	return
}

// atf_apply_snapshot attributes a snapshot whose row was (or already is) the
// stored one. Refused (counted run) writes nothing; Unchanged saves the
// reading only when its tail state moved.
@(private = "file")
atf_apply_snapshot :: proc(db: sqlite3, frame: iface.Agent_Token_Frame, inst: ^Atf_Instance) -> (attributed: bool, err: domain.Domain_Error) {
	u := frame.snapshot
	reading: Maybe(domain.Agent_Token_Reading)
	if reading, err = atf_load_reading(db, frame.instance_id, u.run_count); err.code != .None do return
	delta := domain.task_token_delta(.Snapshot, u, inst.state, reading, false)
	if delta.outcome == .Refused do return
	choice := domain.task_token_select_bucket(domain.Task_Token_Bucket_Input{kind = .Snapshot, instance_chain = inst.chain_id, claim = frame.claim,
		coordinator = frame.coordinator, activity_status = frame.activity_status, reading = reading, legacy = !u.has_consumption})
	next := delta.reading
	next.agent_instance_id = frame.instance_id
	next.run_count = u.run_count
	next.tail_open = choice.tail_open
	next.last = choice.last
	next.updated_at = frame.now
	if delta.outcome == .Unchanged {
		prev, _ := reading.?
		if prev.tail_open == next.tail_open && prev.last == next.last do return
		next.updated_at = prev.updated_at if prev.updated_at != "" else frame.now
		err = atf_save_reading(db, next)
		return
	}
	if choice.source != .None {
		if attributed, err = atf_add_bucket(db, inst^, frame.instance_id, choice.key, delta.delta, frame.now); err.code != .None do return
	}
	err = atf_save_reading(db, next)
	return
}

agent_apply_token_frame_sqlite :: proc(ctx: rawptr, frame: iface.Agent_Token_Frame) -> (res: iface.Agent_Token_Frame_Result, err: domain.Domain_Error) {
	impl := (^Agent_Repo_SQLite)(ctx)
	if impl == nil || impl.conn == nil || impl.conn.db == nil do return {}, atf_error("agent repository is not open")
	if frame.instance_id == "" || frame.bridge_id == "" || (!frame.has_final && !frame.has_snapshot) do return
	scope, began := atf_begin(impl.conn)
	defer atf_end(&scope)
	if !began do return {}, atf_error("failed to begin token frame transaction")
	db := impl.conn.db
	inst, found, ierr := atf_load_instance(db, frame.instance_id, frame.bridge_id)
	if ierr.code != .None do return {}, ierr
	if !found do return {}, {}
	attributed: bool

	// 1. The final first, so a frame with run N's final and run N+1's snapshot
	// counts run N from its accurate final and the promotion finds it counted.
	if frame.has_final && frame.final.run_count > 0 {
		before := inst.state
		added, aerr := agent_add_token_totals_on(db, frame.instance_id, frame.bridge_id, frame.final.run_count, domain.agent_token_run_totals_from(frame.final))
		if aerr.code != .None do return {}, aerr
		if added {
			res.totals_added = true
			inst.state = domain.Task_Token_Counted_State{has_totals = true, last_run = frame.final.run_count}
			if attributed, err = atf_count_run(db, frame, &inst, .Final, frame.final, before); err.code != .None do return {}, err
			if attributed do res.attributed = true
		}
	}
	if frame.has_snapshot {
		// 2. Promotion: the stored, still uncounted snapshot of an older run is
		// counted as that run's final before a newer run's snapshot replaces it.
		new_run := frame.snapshot.run_count
		if new_run > 0 && inst.usage_json != "" {
			if stored, ok := domain.agent_token_usage_from_json(inst.usage_json); ok && stored.run_count > 0 && stored.run_count < new_run && !domain.task_token_run_counted(inst.state, stored.run_count) {
				before := inst.state
				added, aerr := agent_add_token_totals_on(db, frame.instance_id, frame.bridge_id, stored.run_count, domain.agent_token_run_totals_from(stored))
				if aerr.code != .None do return {}, aerr
				if added {
					res.totals_added = true
					inst.state = domain.Task_Token_Counted_State{has_totals = true, last_run = stored.run_count}
					if attributed, err = atf_count_run(db, frame, &inst, .Promotion, stored, before); err.code != .None do return {}, err
					if attributed do res.attributed = true
				}
			}
		}
		// A run-0 snapshot replaced by a known run leaves the lifetime figure.
		if new_run > 0 {
			if stored, ok := domain.agent_token_usage_from_json(inst.usage_json); ok && stored.run_count == 0 {
				if err = atf_close_dead_readings(db, frame.instance_id, 0, 0); err.code != .None do return {}, err
			}
		}
		// 3. The snapshot row, then 4. its delta and reading.
		saved, serr := agent_update_token_usage_on(db, frame.instance_id, frame.bridge_id, frame.snapshot_json, frame.now)
		if serr.code != .None do return {}, serr
		res.snapshot_saved = saved
		if attributed, err = atf_apply_snapshot(db, frame, &inst); err.code != .None do return {}, err
		if attributed do res.attributed = true
	}
	if !atf_commit(&scope) do return {}, atf_error(fmt.tprintf("token frame for %s could not be committed", frame.instance_id))
	return res, {}
}
