package sqlite

import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"

// Select and count the same scoped snapshot in one statement. The live-row
// index bounds the scan to the owner's pending or snoozed rows. The
// conversation lookup is by primary key, and only for chain-filtered messages.
ATTENTION_PAGE_SQL :: `
WITH snapshot AS (
	SELECT CASE WHEN ?14 >= 0 THEN ?14 ELSE coalesce(
		(SELECT revision FROM attention_card_revisions WHERE owner_user_id = ?1), 0) END AS revision
), scoped AS MATERIALIZED (
	SELECT card_id, kind, attention_since, snooze_until, attention_revision,
		CASE
			WHEN EXISTS (SELECT 1 FROM attention_assignments a
				WHERE a.owner_user_id = cards.owner_user_id AND a.card_id = cards.card_id
					AND a.status = 'assigned' AND (a.fix = 1 OR a.source_marker = coalesce(nullif(cards.source_marker, ''), cards.attention_since))) THEN 4
			WHEN status = 'snoozed' AND (snooze_until = '' OR snooze_until > ?2) THEN 3
			WHEN kind = 'task' AND attention_since < ?6 THEN 0
			WHEN kind = 'task' OR (kind = 'message' AND attention_since < ?7)
				OR (kind = 'memory' AND NULLIF(json_extract(
					CASE WHEN json_valid(details_json) THEN details_json ELSE '{}' END, '$.expires_at'), '') < ?8) THEN 1
			ELSE 2
		END AS rank
	FROM cards INDEXED BY idx_cards_live
	WHERE owner_user_id = ?1 AND status IN ('pending', 'snoozed')
		AND kind IN ('message', 'task', 'memory', 'approval')
		AND (kind != 'approval' OR ttl_at = '' OR ttl_at > ?2)
		AND (?4 = '' OR (
			CASE WHEN kind = 'message' THEN (
				SELECT c.chain_id FROM chat_conversations c
				WHERE c.owner_user_id = ?1 AND c.conversation_id = json_extract(
					CASE WHEN json_valid(action_refs_json) THEN action_refs_json ELSE '{}' END, '$.conversation_id')
			) ELSE json_extract(
				CASE WHEN json_valid(action_refs_json) THEN action_refs_json ELSE '{}' END, '$.chain_id'
			) END
		) = ?4 OR EXISTS (
			SELECT 1 FROM attention_assignments a WHERE a.owner_user_id = ?1 AND a.card_id = cards.card_id
				AND a.chain_id = ?4 AND a.status = 'assigned'
				AND a.source_marker = coalesce(nullif(cards.source_marker, ''), cards.attention_since)
		))
		AND (?5 = '' OR coalesce(
			json_extract(CASE WHEN json_valid(action_refs_json) THEN action_refs_json ELSE '{}' END, '$.agent_instance_id'),
			json_extract(CASE WHEN json_valid(details_json) THEN details_json ELSE '{}' END, '$.holder_instance_id')
		) = ?5)
), totals AS (
	SELECT count(*) FILTER (WHERE rank < 3 AND attention_since >= ?3 AND kind = 'message'),
		count(*) FILTER (WHERE rank < 3 AND attention_since >= ?3 AND kind = 'task'),
		count(*) FILTER (WHERE rank < 3 AND attention_since >= ?3 AND kind = 'memory'),
		count(*) FILTER (WHERE rank < 3 AND attention_since >= ?3 AND kind = 'approval'),
		count(*) FILTER (WHERE rank < 3 AND attention_since < ?3),
		count(*) FILTER (WHERE rank = 3),
		count(*) FILTER (WHERE rank = 4)
	FROM scoped
), keyed AS (
	SELECT *, CASE WHEN rank = 3 THEN coalesce(nullif(snooze_until, ''), '~') ELSE attention_since END AS sort_at
	FROM scoped
	WHERE ((rank = 4 AND ?9 IN ('assigned', '*'))
		OR (rank = 3 AND ?9 IN ('', 'snoozed', '*'))
		OR (rank < 3 AND attention_since >= ?3 AND (?9 IN ('', '*') OR kind = ?9)))
		AND (?16 = '' OR card_id IN (SELECT value FROM json_each(CASE WHEN ?16 = '' THEN '[]' ELSE ?16 END)))
), paged AS (
	SELECT card_id, rank, sort_at FROM keyed
	WHERE (rank, sort_at, card_id) > (?10, ?11, ?12)
		AND attention_revision <= (SELECT revision FROM snapshot)
	ORDER BY rank, sort_at, card_id LIMIT ?13
), legacy_ranked AS (
	SELECT card_id, rank, sort_at, row_number() OVER (
		PARTITION BY CASE WHEN rank = 3 THEN 'snoozed' WHEN rank = 4 THEN 'assigned' ELSE kind END
		ORDER BY sort_at, card_id
	) AS position
	FROM keyed WHERE ?15 > 0
), page AS (
	SELECT card_id, rank, sort_at FROM paged
	UNION ALL
	SELECT card_id, rank, sort_at FROM legacy_ranked WHERE position <= ?15
), page_status AS MATERIALIZED (
	-- Compute the flag once per request, not once per returned card.
	SELECT revision, (?14 >= 0 AND EXISTS (
		SELECT 1 FROM scoped WHERE attention_revision > snapshot.revision
	)) AS restart
	FROM snapshot
)
SELECT body.*, totals.*, page_status.revision, page_status.restart
FROM totals CROSS JOIN page_status
LEFT JOIN (
	SELECT ` + CARD_COLUMNS + `, page.rank, page.sort_at
	-- CROSS JOIN keeps this order: each page row finds its card by key. Left to
	-- the planner, every stored card is scanned, settled ones included.
	FROM page CROSS JOIN cards USING (card_id)
) body ON true
ORDER BY rank, sort_at, card_id;
`

attention_read_page_sqlite :: proc(ctx: rawptr, owner: domain.User_ID, q: iface.Attention_Page_Query) -> ([]iface.Attention_Page_Row, iface.Attention_Counts, i64, bool, domain.Domain_Error) {
	context.allocator = context.temp_allocator
	impl, ok := attention_repo_open(ctx)
	if !ok do return nil, {}, 0, false, not_open()
	stmt: sqlite3_stmt
	query := ATTENTION_PAGE_SQL
	if sqlite3_prepare_v2(impl.conn.db, cstring(raw_data(query)), -1, &stmt, nil) != SQLITE_OK {
		return nil, {}, 0, false, domain.domain_error(.Internal_Error, "failed to prepare attention page")
	}
	defer sqlite3_finalize(stmt)
	bind_text(stmt, 1, string(owner))
	bind_text(stmt, 2, q.now)
	bind_text(stmt, 3, q.cutoff)
	bind_text(stmt, 4, q.chain_id)
	bind_text(stmt, 5, q.instance_id)
	bind_text(stmt, 6, q.task_error_before)
	bind_text(stmt, 7, q.message_warn_before)
	bind_text(stmt, 8, q.memory_warn_before)
	bind_text(stmt, 9, q.kind if q.card_ids_json == "" else "*")
	sqlite3_bind_int64(stmt, 10, i64(q.after.rank))
	bind_text(stmt, 11, q.after.at)
	bind_text(stmt, 12, q.after.id)
	sqlite3_bind_int64(stmt, 13, i64(q.limit))
	sqlite3_bind_int64(stmt, 14, q.revision)
	sqlite3_bind_int64(stmt, 15, i64(q.legacy_per_kind))
	bind_text(stmt, 16, q.card_ids_json)
	out := make([dynamic]iface.Attention_Page_Row, 0, q.limit, context.temp_allocator)
	counts: iface.Attention_Counts
	rev: i64
	restart: bool
	for {
		step := sqlite3_step(stmt)
		if step == SQLITE_DONE do break
		if step != SQLITE_ROW do return nil, {}, 0, false, domain.domain_error(.Internal_Error, "attention page query failed")
		counts.message = int(sqlite3_column_int64(stmt, 23))
		counts.task = int(sqlite3_column_int64(stmt, 24))
		counts.memory = int(sqlite3_column_int64(stmt, 25))
		counts.approval = int(sqlite3_column_int64(stmt, 26))
		counts.older = int(sqlite3_column_int64(stmt, 27))
		counts.snoozed = int(sqlite3_column_int64(stmt, 28))
		counts.assigned = int(sqlite3_column_int64(stmt, 29))
		rev = sqlite3_column_int64(stmt, 30)
		restart = sqlite3_column_int64(stmt, 31) != 0
		if column_text_unowned(stmt, 0) == "" do continue
		c := card_from_stmt(stmt)
		append(&out, iface.Attention_Page_Row{
			card = c,
			key = {rank = int(sqlite3_column_int64(stmt, 21)), at = column_text(stmt, 22), id = string(c.card_id)},
		})
	}
	return out[:], counts, rev, restart, {}
}
