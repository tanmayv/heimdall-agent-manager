package sqlite

import "core:encoding/json"
import domain "odin_test:hub/domain"

// Chain indicators: the facts a compact sidebar row shows for each chain.
// Every query is owner-scoped and keyed by an explicit list of chain ids
// (json array in ?2), so a page of rows costs a fixed handful of statements.

CI_TASKS :: `
SELECT chain_id, state,
  SUM(CASE WHEN blocked_on_json NOT IN ('','{}','null') AND state NOT IN ('done','cancelled') THEN 1 ELSE 0 END),
  COUNT(*)
FROM tasks
WHERE owner_user_id=?1 AND chain_id IN (SELECT value FROM json_each(?2)) AND publish_state='published'
GROUP BY chain_id, state
`

// An instance belongs to a chain when it coordinates it, is a member, or owns
// one of its conversations.
CI_INSTANCES :: `
WITH ids(id) AS (SELECT value FROM json_each(?2)),
ci(chain_id, inst) AS (
  SELECT c.chain_id, c.agent_instance_id FROM chat_conversations c
    WHERE c.owner_user_id=?1 AND c.chain_id IN ids AND c.agent_instance_id<>''
  UNION SELECT m.chain_id, m.agent_instance_id FROM task_chain_members m
    WHERE m.owner_user_id=?1 AND m.chain_id IN ids
  UNION SELECT t.chain_id, t.coordinator_agent_instance_id FROM task_chains t
    WHERE t.owner_user_id=?1 AND t.chain_id IN ids AND t.coordinator_agent_instance_id<>'')
`

CI_AGENTS :: CI_INSTANCES + `
SELECT ci.chain_id,
  SUM(CASE WHEN i.runtime_status IN ` + domain.CHAIN_RUNNING_STATES + ` THEN 1 ELSE 0 END),
  SUM(CASE WHEN i.runtime_status IN ` + domain.CHAIN_RUNNING_STATES + ` THEN 0 ELSE 1 END)
FROM ci JOIN agent_instances i ON i.agent_instance_id=ci.inst AND i.owner_user_id=?1 AND i.kind='agent'
GROUP BY ci.chain_id
`

CI_UNREAD :: `
SELECT c.chain_id,
  SUM(CASE WHEN c.agent_instance_id=t.coordinator_agent_instance_id AND t.coordinator_agent_instance_id<>'' THEN c.unread_count ELSE 0 END),
  SUM(CASE WHEN c.agent_instance_id=t.coordinator_agent_instance_id AND t.coordinator_agent_instance_id<>'' THEN 0 ELSE c.unread_count END)
FROM chat_conversations c
JOIN task_chains t ON t.chain_id=c.chain_id AND t.owner_user_id=c.owner_user_id
WHERE c.owner_user_id=?1 AND c.chain_id IN (SELECT value FROM json_each(?2)) AND c.unread_count>0
GROUP BY c.chain_id
`

CI_NEEDS_YOU :: `
SELECT json_extract(action_refs_json,'$.chain_id') AS chain, COUNT(*)
FROM cards
WHERE owner_user_id=?1 AND status='pending' AND json_valid(action_refs_json)
  AND json_extract(action_refs_json,'$.chain_id') IN (SELECT value FROM json_each(?2))
GROUP BY chain
`

// A project's chat whose last message still asks the user something, read or not.
// Its question card goes away once read, so cards alone would call it quiet.
CI_QUESTIONS :: `SELECT c.chain_id, COUNT(*)` + ACTIONABLE_MESSAGE_FROM + `
WHERE c.owner_user_id=?1 AND c.chain_id IN (SELECT value FROM json_each(?2))
  AND c.chain_id IN (SELECT coordinator_chain_id FROM projects WHERE owner_user_id=?1) AND` + ACTIONABLE_MESSAGE_WHERE + `
GROUP BY c.chain_id
`

CI_TO_LAND :: `
SELECT chain_id, COUNT(*) FROM task_delivery
WHERE owner_user_id=?1 AND chain_id IN (SELECT value FROM json_each(?2))
  AND state IN ('uncommitted','not_pushed','pushed','attention')
GROUP BY chain_id
`

CI_ARTIFACTS :: `
SELECT chain_id, COUNT(*) FROM artifacts
WHERE owner_user_id=?1 AND chain_id IN (SELECT value FROM json_each(?2)) AND (deleted_at IS NULL OR deleted_at = '')
GROUP BY chain_id
`

CI_PRS :: `
SELECT chain_id, COUNT(*) FROM chain_prs
WHERE owner_user_id=?1 AND chain_id IN (SELECT value FROM json_each(?2))
GROUP BY chain_id
`

CI_CHAINS :: `
SELECT chain_id, CASE WHEN last_activity_at<>'' THEN last_activity_at ELSE updated_at END, coordinator_agent_instance_id
FROM task_chains WHERE owner_user_id=?1 AND chain_id IN (SELECT value FROM json_each(?2))
`

// chain_indicators returns one entry per listed chain the owner has; unknown
// or foreign ids are absent.
chain_indicators :: proc(conn: ^Conn, owner: string, chain_ids: []string) -> (map[string]domain.Chain_Indicators, domain.Domain_Error) {
	out := make(map[string]domain.Chain_Indicators, len(chain_ids), context.temp_allocator)
	if len(chain_ids) == 0 do return out, {}
	ids_json, merr := json.marshal(chain_ids, allocator = context.temp_allocator)
	if merr != nil do return out, wd_error("could not encode chain ids")
	ids := string(ids_json)

	stmt, err := wd_prepare(conn, CI_CHAINS, {owner, ids})
	if err.code != .None do return out, err
	for sqlite3_step(stmt) == SQLITE_ROW {
		id := wd_column(stmt, 0)
		out[id] = {chain_id = id, last_activity_at = wd_column(stmt, 1)}
	}
	sqlite3_finalize(stmt)

	stmt, err = wd_prepare(conn, CI_TASKS, {owner, ids})
	if err.code != .None do return out, err
	for sqlite3_step(stmt) == SQLITE_ROW {
		row, found := &out[wd_column(stmt, 0)]
		if !found do continue
		blocked := int(sqlite3_column_int64(stmt, 2))
		count := int(sqlite3_column_int64(stmt, 3))
		t := &row.tasks
		t.total += count
		t.blocked += blocked
		rest := count - blocked
		switch wd_column(stmt, 1) {
		case "done": t.done += rest
		case "cancelled": t.cancelled += rest
		case "in_review": t.in_review += rest
		case "in_progress": t.in_progress += rest
		case "ready": t.ready += rest
		case: t.backlog += rest
		}
	}
	sqlite3_finalize(stmt)

	stmt, err = wd_prepare(conn, CI_AGENTS, {owner, ids})
	if err.code != .None do return out, err
	for sqlite3_step(stmt) == SQLITE_ROW {
		row, found := &out[wd_column(stmt, 0)]
		if !found do continue
		row.agents_running = int(sqlite3_column_int64(stmt, 1))
		row.agents_stopped = int(sqlite3_column_int64(stmt, 2))
	}
	sqlite3_finalize(stmt)

	stmt, err = wd_prepare(conn, CI_UNREAD, {owner, ids})
	if err.code != .None do return out, err
	for sqlite3_step(stmt) == SQLITE_ROW {
		row, found := &out[wd_column(stmt, 0)]
		if !found do continue
		row.unread = int(sqlite3_column_int64(stmt, 1))
		row.unread_other = int(sqlite3_column_int64(stmt, 2))
	}
	sqlite3_finalize(stmt)

	stmt, err = wd_prepare(conn, CI_NEEDS_YOU, {owner, ids})
	if err.code != .None do return out, err
	for sqlite3_step(stmt) == SQLITE_ROW {
		row, found := &out[wd_column(stmt, 0)]
		if found do row.needs_you = int(sqlite3_column_int64(stmt, 1))
	}
	sqlite3_finalize(stmt)

	stmt, err = wd_prepare(conn, CI_QUESTIONS, {owner, ids})
	if err.code != .None do return out, err
	for sqlite3_step(stmt) == SQLITE_ROW {
		row, found := &out[wd_column(stmt, 0)]
		if found do row.needs_you += int(sqlite3_column_int64(stmt, 1))
	}
	sqlite3_finalize(stmt)

	stmt, err = wd_prepare(conn, CI_TO_LAND, {owner, ids})
	if err.code != .None do return out, err
	for sqlite3_step(stmt) == SQLITE_ROW {
		row, found := &out[wd_column(stmt, 0)]
		if found do row.to_land = int(sqlite3_column_int64(stmt, 1))
	}
	sqlite3_finalize(stmt)

	stmt, err = wd_prepare(conn, CI_ARTIFACTS, {owner, ids})
	if err.code != .None do return out, err
	for sqlite3_step(stmt) == SQLITE_ROW {
		row, found := &out[wd_column(stmt, 0)]
		if found do row.artifacts = int(sqlite3_column_int64(stmt, 1))
	}
	sqlite3_finalize(stmt)

	stmt, err = wd_prepare(conn, CI_PRS, {owner, ids})
	if err.code != .None do return out, err
	for sqlite3_step(stmt) == SQLITE_ROW {
		row, found := &out[wd_column(stmt, 0)]
		if found do row.prs = int(sqlite3_column_int64(stmt, 1))
	}
	sqlite3_finalize(stmt)
	return out, {}
}

wd_chain_indicators :: proc(ctx: rawptr, owner: string, chain_ids: []string) -> ([]domain.Chain_Indicators, domain.Domain_Error) {
	guard := tx_repository_enter()
	defer tx_repository_leave(guard)
	found, err := chain_indicators((^Conn)(ctx), owner, chain_ids)
	if err.code != .None do return nil, err
	rows := make([dynamic]domain.Chain_Indicators, 0, len(found), context.temp_allocator)
	for id in chain_ids do if row, ok := found[id]; ok do append(&rows, row)
	return rows[:], {}
}

// The coordinator first, then running agents, then unread, then the latest.
CI_SIDEBAR_AGENTS :: CI_INSTANCES + `
SELECT i.agent_instance_id, i.agent_id, i.display_name,
  COALESCE((SELECT m.role FROM task_chain_members m WHERE m.chain_id=ci.chain_id AND m.agent_instance_id=i.agent_instance_id AND m.owner_user_id=?1), ''),
  i.runtime_status,
  CASE WHEN i.runtime_status IN ` + domain.CHAIN_RUNNING_STATES + ` THEN 1 ELSE 0 END AS running,
  CASE WHEN t.coordinator_agent_instance_id=i.agent_instance_id THEN 1 ELSE 0 END AS coordinator,
  COALESCE(i.current_task_id, ''),
  COALESCE((SELECT k.title FROM tasks k WHERE k.task_id=i.current_task_id AND k.owner_user_id=?1), ''),
  COALESCE(cv.conversation_id, ''),
  COALESCE(NULLIF(cv.last_activity_at, ''), i.updated_at) AS active_at,
  COALESCE(cv.unread_count, 0) AS unread
FROM ci
JOIN task_chains t ON t.chain_id=ci.chain_id AND t.owner_user_id=?1
JOIN agent_instances i ON i.agent_instance_id=ci.inst AND i.owner_user_id=?1 AND i.kind='agent'
LEFT JOIN chat_conversations cv ON cv.conversation_id=(
  SELECT c2.conversation_id FROM chat_conversations c2
  WHERE c2.owner_user_id=?1 AND c2.agent_instance_id=i.agent_instance_id AND c2.chain_id=ci.chain_id
  ORDER BY c2.created_at DESC, c2.conversation_id DESC LIMIT 1)
ORDER BY coordinator DESC, running DESC, unread DESC, active_at DESC, i.agent_instance_id
LIMIT 200
`

// wd_chain_sidebar_agents lists one chain's instances. A chain the owner does
// not have answers Not_Found.
wd_chain_sidebar_agents :: proc(ctx: rawptr, owner, chain_id: string) -> ([]domain.Chain_Sidebar_Agent, domain.Domain_Error) {
	conn := (^Conn)(ctx)
	guard := tx_repository_enter()
	defer tx_repository_leave(guard)
	exists, eerr := wd_prepare(conn, "SELECT 1 FROM task_chains WHERE chain_id=?1 AND owner_user_id=?2", {chain_id, owner})
	if eerr.code != .None do return nil, eerr
	found := sqlite3_step(exists) == SQLITE_ROW
	sqlite3_finalize(exists)
	if !found do return nil, domain.domain_error(.Not_Found, "task chain not found")
	ids, _ := json.marshal([]string{chain_id}, allocator = context.temp_allocator)
	stmt, err := wd_prepare(conn, CI_SIDEBAR_AGENTS, {owner, string(ids)})
	if err.code != .None do return nil, err
	defer sqlite3_finalize(stmt)
	rows := make([dynamic]domain.Chain_Sidebar_Agent, context.temp_allocator)
	rc: i32
	for rc = sqlite3_step(stmt); rc == SQLITE_ROW; rc = sqlite3_step(stmt) {
		append(&rows, domain.Chain_Sidebar_Agent{
			agent_instance_id = wd_column(stmt, 0), agent_id = wd_column(stmt, 1), display_name = wd_column(stmt, 2),
			role = wd_column(stmt, 3), runtime_status = wd_column(stmt, 4),
			running = sqlite3_column_int64(stmt, 5) != 0, coordinator = sqlite3_column_int64(stmt, 6) != 0,
			current_task_id = wd_column(stmt, 7), current_task_title = wd_column(stmt, 8),
			conversation_id = wd_column(stmt, 9), last_activity_at = wd_column(stmt, 10),
			unread = int(sqlite3_column_int64(stmt, 11)),
		})
	}
	if rc != SQLITE_DONE do return nil, wd_error("could not read chain agents")
	return rows[:], {}
}
