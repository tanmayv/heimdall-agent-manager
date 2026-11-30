package iface

import domain "odin_test:hub/domain"

// Attention_Repository backs the attention card projector and the attention API
// (attention deck v1). It owns the projector's conditional card writes and the
// indexed source queries the projector and its reconciliation sweep need, so the
// general Card/Taskchain/Content repositories keep their existing contracts.

// Attention_Card_Insert_Proc inserts card only when no row with its card_id
// exists. inserted=false (with no error) means another writer got there first.
Attention_Card_Insert_Proc :: proc(ctx: rawptr, card: domain.Card) -> (inserted: bool, err: domain.Domain_Error)

// Attention_Card_CAS_Proc writes every mutable column of card only if the stored
// row still has expect_status and expect_marker (compare-and-set). changed=false
// means the row moved underneath; the caller re-reads and recomputes.
Attention_Card_CAS_Proc :: proc(ctx: rawptr, card: domain.Card, expect_status, expect_marker: string) -> (changed: bool, err: domain.Domain_Error)

Attention_List_Validation_Task_IDs_Proc :: proc(ctx: rawptr, owner_user_id: domain.User_ID) -> ([]domain.Task_ID, domain.Domain_Error)

// Attention_Latest_Actionable_Message_Proc returns the newest unread
// agent_to_user message sent by instance_id whose metadata.options is a
// non-empty array and that the user has not answered since (no later
// user_to_agent message in its conversation). other_unread counts the
// instance's remaining unread agent_to_user messages.
Attention_Latest_Actionable_Message_Proc :: proc(ctx: rawptr, owner_user_id: domain.User_ID, agent_instance_id: string) -> (msg: domain.Chat_Message, found: bool, other_unread: int, err: domain.Domain_Error)

Attention_List_Actionable_Instance_IDs_Proc :: proc(ctx: rawptr, owner_user_id: domain.User_ID) -> ([]string, domain.Domain_Error)

// Attention_List_Pending_Memory_IDs_Proc lists an owner's pending memory
// proposals (expired ones included: the projector decides and retires them).
Attention_List_Pending_Memory_IDs_Proc :: proc(ctx: rawptr, owner_user_id: domain.User_ID) -> ([]string, domain.Domain_Error)

// Attention_List_Live_Cards_Proc lists an owner's cards of provider that are
// still live for the deck (pending or snoozed) -- the reconciliation sweep
// re-projects each one so a stale card is retired.
Attention_List_Live_Cards_Proc :: proc(ctx: rawptr, owner_user_id: domain.User_ID, provider: string) -> ([]domain.Card, domain.Domain_Error)

// Settled_Card is the light row the retention policy judges: no text or JSON.
Settled_Card :: struct {
	card_id:       domain.Card_ID,
	owner_user_id: domain.User_ID,
	provider:      string,
	kind:          string,
	status:        string,
	updated_at:    string,
	source_marker: string,
}

// Attention_List_Settled_Cards_Proc lists settled (accepted, rejected,
// discarded, resolved) cards of every owner with updated_at < cutoff, ordered by
// (updated_at, card_id), strictly after the cursor, at most limit. Any read
// error is returned as an error, never as a shorter list.
Attention_List_Settled_Cards_Proc :: proc(ctx: rawptr, cutoff, after_updated_at, after_id: string, limit: int) -> ([]Settled_Card, domain.Domain_Error)

// Attention_Delete_Settled_Card_Proc deletes card only while it is still settled
// and its status, updated_at and source_marker are unchanged (compare-and-delete).
Attention_Delete_Settled_Card_Proc :: proc(ctx: rawptr, card: Settled_Card) -> (deleted: bool, err: domain.Domain_Error)

// Attention_List_Chain_Cards_Proc lists an owner's cards, of any status, that
// belong to a chain: ticket, placement, question and created action cards. Memory
// cards are never included: their source is the memory, not the chain. Any read
// error is returned as an error, never as a shorter list.
Attention_List_Chain_Cards_Proc :: proc(ctx: rawptr, owner_user_id: domain.User_ID, chain_id: domain.Task_Chain_ID) -> ([]Settled_Card, domain.Domain_Error)

// Attention_Delete_Card_Proc deletes card, whatever its status, only while its
// owner, status, updated_at and source_marker are unchanged (compare-and-delete).
Attention_Delete_Card_Proc :: proc(ctx: rawptr, card: Settled_Card) -> (deleted: bool, err: domain.Domain_Error)

// Attention_List_Chain_Instance_IDs_Proc lists the agent instances that have a
// conversation in the chain (the keys of its question cards).
Attention_List_Chain_Instance_IDs_Proc :: proc(ctx: rawptr, owner_user_id: domain.User_ID, chain_id: domain.Task_Chain_ID) -> ([]string, domain.Domain_Error)

// Attention_Source_Mark names a source changed since it was last projected. kind
// is a contracts.ATTENTION_SOURCE_* value. Marks are written by triggers.
Attention_Source_Mark :: struct {
	owner: domain.User_ID,
	kind:  string,
	id:    string,
}

// Attention_List_Marks_Proc pages the marks in (owner, kind, id) order, strictly
// after the given one ({} = from the start).
Attention_List_Marks_Proc :: proc(ctx: rawptr, after: Attention_Source_Mark, limit: int) -> ([]Attention_Source_Mark, domain.Domain_Error)
Attention_Clear_Mark_Proc :: proc(ctx: rawptr, mark: Attention_Source_Mark) -> domain.Domain_Error

// Attention_List_Expired_Memories_Proc lists, as marks, the proposals whose live
// card has expired: expiry is the one source change that writes nothing.
Attention_List_Expired_Memories_Proc :: proc(ctx: rawptr, now: string) -> ([]Attention_Source_Mark, domain.Domain_Error)

Attention_List_Owners_Proc :: proc(ctx: rawptr) -> ([]domain.User_ID, domain.Domain_Error)

// ---- attention API reads ----

// A card is LIVE for the deck when it is pending, or snoozed with a snooze that
// has expired as of now. cutoff is the RFC3339 lower bound on attention_since
// ('' = all time).

// Attention_Counts: live cards per kind with attention_since >= cutoff, plus
// older = live cards (any served kind) older than cutoff, plus snoozed = cards
// (any served kind) whose snooze is still running -- range-independent, and
// never part of the deck's total.
Attention_Counts :: struct {
	message: int,
	task:    int,
	memory:  int,
	approval: int,
	older:   int,
	snoozed: int,
	assigned: int,
	// Live agent blockers (in memory, never stored); the card service fills it.
	agent_blocker: int,
}

// Attention_List_Cards_Proc lists one kind's live cards in range, oldest first
// (attention_since ASC, card_id ASC), at most limit.
Attention_List_Cards_Proc :: proc(ctx: rawptr, owner_user_id: domain.User_ID, kind, cutoff, now: string, limit: int) -> ([]domain.Card, domain.Domain_Error)
// Attention_List_Snoozed_Cards_Proc lists the served kinds' cards whose snooze is
// still running as of now (snooze_until '' or > now), soonest to wake first.
Attention_List_Snoozed_Cards_Proc :: proc(ctx: rawptr, owner_user_id: domain.User_ID, now: string, limit: int) -> ([]domain.Card, domain.Domain_Error)
Attention_Count_Proc :: proc(ctx: rawptr, owner_user_id: domain.User_ID, cutoff, now: string) -> (Attention_Counts, domain.Domain_Error)

// Attention_Context resolves display context in batch (one query per map),
// owner-scoped, so listing N items never costs N queries.
Attention_Context :: struct {
	conversation_chain: map[string]string, // conversation_id -> chain_id
	chain_title:        map[string]string, // chain_id -> title (may be ciphertext)
	instance_name:      map[string]string, // agent_instance_id -> display_name
}
// Attention_Scope_Names names a memory's scope ids in batch, owner-scoped
// (agent -> name, project -> name, bridge -> label, template -> name). Built-in
// templates are not stored, so the caller names those.
Attention_Scope_Names :: struct {
	agents:    map[string]string,
	projects:  map[string]string,
	bridges:   map[string]string,
	templates: map[string]string,
}
Attention_Resolve_Scope_Names_Proc :: proc(ctx: rawptr, owner_user_id: domain.User_ID, agent_ids, project_ids, bridge_ids, template_ids: []string) -> (Attention_Scope_Names, domain.Domain_Error)

Attention_Resolve_Context_Proc :: proc(ctx: rawptr, owner_user_id: domain.User_ID, conversation_ids, chain_ids, instance_ids: []string) -> (Attention_Context, domain.Domain_Error)

Attention_Repository :: struct {
	ctx:                           rawptr,
	card_insert_if_absent:         Attention_Card_Insert_Proc,
	card_compare_and_set:          Attention_Card_CAS_Proc,
	list_validation_task_ids:      Attention_List_Validation_Task_IDs_Proc,
	linked_question_tasks: proc(ctx: rawptr, owner: domain.User_ID, instance: string) -> ([]domain.Task_ID, domain.Domain_Error),
	latest_actionable_message:     Attention_Latest_Actionable_Message_Proc,
	list_actionable_instance_ids:  Attention_List_Actionable_Instance_IDs_Proc,
	list_pending_memory_ids:       Attention_List_Pending_Memory_IDs_Proc,
	list_live_cards:               Attention_List_Live_Cards_Proc,
	list_owners:                   Attention_List_Owners_Proc,
	list_marks:                    Attention_List_Marks_Proc,
	clear_mark:                    Attention_Clear_Mark_Proc,
	list_expired_memories:         Attention_List_Expired_Memories_Proc,
	list_settled_cards:            Attention_List_Settled_Cards_Proc,
	delete_settled_card:           Attention_Delete_Settled_Card_Proc,
	list_chain_cards:              Attention_List_Chain_Cards_Proc,
	delete_card:                   Attention_Delete_Card_Proc,
	list_chain_instance_ids:       Attention_List_Chain_Instance_IDs_Proc,
	list_cards:                    Attention_List_Cards_Proc,
	list_snoozed_cards:            Attention_List_Snoozed_Cards_Proc,
	count:                         Attention_Count_Proc,
	read_page:                     Attention_Read_Page_Proc,
	resolve_context:               Attention_Resolve_Context_Proc,
	resolve_scope_names:           Attention_Resolve_Scope_Names_Proc,
}

attention_not_configured :: proc() -> domain.Domain_Error {
	return domain.domain_error(.Internal_Error, "attention repository is not configured")
}

attention_card_insert_if_absent :: proc(r: ^Attention_Repository, card: domain.Card) -> (bool, domain.Domain_Error) {
	if r == nil || r.card_insert_if_absent == nil do return false, attention_not_configured()
	return r.card_insert_if_absent(r.ctx, card)
}

attention_card_compare_and_set :: proc(r: ^Attention_Repository, card: domain.Card, expect_status, expect_marker: string) -> (bool, domain.Domain_Error) {
	if r == nil || r.card_compare_and_set == nil do return false, attention_not_configured()
	return r.card_compare_and_set(r.ctx, card, expect_status, expect_marker)
}

attention_list_validation_task_ids :: proc(r: ^Attention_Repository, owner: domain.User_ID) -> ([]domain.Task_ID, domain.Domain_Error) {
	if r == nil || r.list_validation_task_ids == nil do return nil, attention_not_configured()
	return r.list_validation_task_ids(r.ctx, owner)
}

attention_latest_actionable_message :: proc(r: ^Attention_Repository, owner: domain.User_ID, agent_instance_id: string) -> (domain.Chat_Message, bool, int, domain.Domain_Error) {
	if r == nil || r.latest_actionable_message == nil do return {}, false, 0, attention_not_configured()
	return r.latest_actionable_message(r.ctx, owner, agent_instance_id)
}

attention_list_actionable_instance_ids :: proc(r: ^Attention_Repository, owner: domain.User_ID) -> ([]string, domain.Domain_Error) {
	if r == nil || r.list_actionable_instance_ids == nil do return nil, attention_not_configured()
	return r.list_actionable_instance_ids(r.ctx, owner)
}

attention_list_pending_memory_ids :: proc(r: ^Attention_Repository, owner: domain.User_ID) -> ([]string, domain.Domain_Error) {
	if r == nil || r.list_pending_memory_ids == nil do return nil, attention_not_configured()
	return r.list_pending_memory_ids(r.ctx, owner)
}

attention_list_live_cards :: proc(r: ^Attention_Repository, owner: domain.User_ID, provider: string) -> ([]domain.Card, domain.Domain_Error) {
	if r == nil || r.list_live_cards == nil do return nil, attention_not_configured()
	return r.list_live_cards(r.ctx, owner, provider)
}

attention_list_owners :: proc(r: ^Attention_Repository) -> ([]domain.User_ID, domain.Domain_Error) {
	if r == nil || r.list_owners == nil do return nil, attention_not_configured()
	return r.list_owners(r.ctx)
}

attention_list_marks :: proc(r: ^Attention_Repository, after: Attention_Source_Mark, limit: int) -> ([]Attention_Source_Mark, domain.Domain_Error) {
	if r == nil || r.list_marks == nil do return nil, attention_not_configured()
	return r.list_marks(r.ctx, after, limit)
}

attention_clear_mark :: proc(r: ^Attention_Repository, mark: Attention_Source_Mark) -> domain.Domain_Error {
	if r == nil || r.clear_mark == nil do return attention_not_configured()
	return r.clear_mark(r.ctx, mark)
}

attention_list_expired_memories :: proc(r: ^Attention_Repository, now: string) -> ([]Attention_Source_Mark, domain.Domain_Error) {
	if r == nil || r.list_expired_memories == nil do return nil, attention_not_configured()
	return r.list_expired_memories(r.ctx, now)
}

attention_list_settled_cards :: proc(r: ^Attention_Repository, cutoff, after_updated_at, after_id: string, limit: int) -> ([]Settled_Card, domain.Domain_Error) {
	if r == nil || r.list_settled_cards == nil do return nil, attention_not_configured()
	return r.list_settled_cards(r.ctx, cutoff, after_updated_at, after_id, limit)
}

attention_delete_settled_card :: proc(r: ^Attention_Repository, card: Settled_Card) -> (bool, domain.Domain_Error) {
	if r == nil || r.delete_settled_card == nil do return false, attention_not_configured()
	return r.delete_settled_card(r.ctx, card)
}

attention_list_chain_cards :: proc(r: ^Attention_Repository, owner: domain.User_ID, chain_id: domain.Task_Chain_ID) -> ([]Settled_Card, domain.Domain_Error) {
	if r == nil || r.list_chain_cards == nil do return nil, attention_not_configured()
	return r.list_chain_cards(r.ctx, owner, chain_id)
}

attention_delete_card :: proc(r: ^Attention_Repository, card: Settled_Card) -> (bool, domain.Domain_Error) {
	if r == nil || r.delete_card == nil do return false, attention_not_configured()
	return r.delete_card(r.ctx, card)
}

attention_list_chain_instance_ids :: proc(r: ^Attention_Repository, owner: domain.User_ID, chain_id: domain.Task_Chain_ID) -> ([]string, domain.Domain_Error) {
	if r == nil || r.list_chain_instance_ids == nil do return nil, attention_not_configured()
	return r.list_chain_instance_ids(r.ctx, owner, chain_id)
}

attention_list_cards :: proc(r: ^Attention_Repository, owner: domain.User_ID, kind, cutoff, now: string, limit: int) -> ([]domain.Card, domain.Domain_Error) {
	if r == nil || r.list_cards == nil do return nil, attention_not_configured()
	return r.list_cards(r.ctx, owner, kind, cutoff, now, limit)
}

attention_list_snoozed_cards :: proc(r: ^Attention_Repository, owner: domain.User_ID, now: string, limit: int) -> ([]domain.Card, domain.Domain_Error) {
	if r == nil || r.list_snoozed_cards == nil do return nil, attention_not_configured()
	return r.list_snoozed_cards(r.ctx, owner, now, limit)
}

attention_count :: proc(r: ^Attention_Repository, owner: domain.User_ID, cutoff, now: string) -> (Attention_Counts, domain.Domain_Error) {
	if r == nil || r.count == nil do return {}, attention_not_configured()
	return r.count(r.ctx, owner, cutoff, now)
}

attention_resolve_scope_names :: proc(r: ^Attention_Repository, owner: domain.User_ID, agent_ids, project_ids, bridge_ids, template_ids: []string) -> (Attention_Scope_Names, domain.Domain_Error) {
	if r == nil || r.resolve_scope_names == nil do return {}, attention_not_configured()
	return r.resolve_scope_names(r.ctx, owner, agent_ids, project_ids, bridge_ids, template_ids)
}

attention_resolve_context :: proc(r: ^Attention_Repository, owner: domain.User_ID, conversation_ids, chain_ids, instance_ids: []string) -> (Attention_Context, domain.Domain_Error) {
	if r == nil || r.resolve_context == nil do return {}, attention_not_configured()
	return r.resolve_context(r.ctx, owner, conversation_ids, chain_ids, instance_ids)
}

// Attention_Page_Query orders the live set by (rank, sort time, card ID).
// A traversal keeps its original clock so age and snooze do not change order
// between pages. A per-owner revision fences later writes out of the pages;
// the restart result is true if a current eligible row had to be fenced.
Attention_Page_Key :: struct {
	rank: int,
	at: string,
	id: string,
}

Attention_Page_Query :: struct {
	chain_id, instance_id, kind: string,
	now, cutoff, task_error_before, message_warn_before, memory_warn_before: string,
	after: Attention_Page_Key,
	revision: i64, // -1 captures the current owner revision
	limit: int,
	legacy_per_kind: int,
	// When set, rows are only these cards (a JSON array of ids), of every kind
	// and rank in the scope. Counts still cover the whole scope.
	card_ids_json: string,
}

Attention_Page_Row :: struct {
	card: domain.Card,
	key: Attention_Page_Key,
}

Attention_Read_Page_Proc :: proc(ctx: rawptr, owner: domain.User_ID, q: Attention_Page_Query) -> ([]Attention_Page_Row, Attention_Counts, i64, bool, domain.Domain_Error)

attention_read_page :: proc(r: ^Attention_Repository, owner: domain.User_ID, q: Attention_Page_Query) -> ([]Attention_Page_Row, Attention_Counts, i64, bool, domain.Domain_Error) {
	if r == nil || r.read_page == nil do return nil, {}, 0, false, attention_not_configured()
	return r.read_page(r.ctx, owner, q)
}

attention_linked_question_tasks :: proc(r: ^Attention_Repository, owner: domain.User_ID, instance: string) -> ([]domain.Task_ID, domain.Domain_Error) {
	if r == nil || r.linked_question_tasks == nil do return nil, {}
	return r.linked_question_tasks(r.ctx, owner, instance)
}
