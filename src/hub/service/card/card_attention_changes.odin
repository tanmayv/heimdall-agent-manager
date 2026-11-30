package card

import "core:encoding/json"
import "core:slice"
import "core:strings"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import platform "odin_test:hub/platform"
import iface "odin_test:hub/repository/iface"
import events "odin_test:hub/service/events"
import ownership "odin_test:hub/service/ownership"

// Changed cards (attention deck v1): the small read behind an attention_changed
// event. A client names the changed cards and the scopes it shows (the bar, the
// deck and a chat tray may differ); one response updates all of them.

ATTENTION_CHANGES_MAX_SCOPES :: 8

Attention_Scope :: struct {
	since, chain_id, instance_id: string,
}

// Attention_Change_View: one scope's counts and which named cards are in it now.
// A named card in no view has left (or never was in) it.
Attention_Change_View :: struct {
	counts:   iface.Attention_Counts,
	card_ids: []string,
}

Attention_Changes :: struct {
	epoch:   string,
	version: u64,
	// Stored revision the read covers. A row changed after it takes a later
	// version, so a patched client may page on from here (Attention_Filters).
	revision: i64,
	items:   []Attention_Item, // each named card that is in some view, once, light
	views:   []Attention_Change_View, // as the requested scopes
}

list_attention_changes :: proc(s: ^Card_Service, auth: contracts.Auth_Context, card_ids: []string, scopes: []Attention_Scope) -> (Attention_Changes, domain.Domain_Error) {
	owner, ok, err := ownership.owner_from_auth(auth)
	if !ok do return {}, err
	if s == nil || s.attention_repo == nil do return {}, domain.domain_error(.Internal_Error, "attention is not configured")
	if len(card_ids) > events.ATTENTION_EVENT_MAX_CARDS || len(scopes) == 0 || len(scopes) > ATTENTION_CHANGES_MAX_SCOPES {
		return {}, domain.domain_error(.Validation_Failed, "invalid number of cards or scopes")
	}
	for id in card_ids {
		if !events.attention_card_id_listable(id) do return {}, domain.domain_error(.Validation_Failed, "invalid card id")
	}
	out: Attention_Changes
	// Before any read: a change these reads miss takes a later version.
	out.epoch, out.version = attention_version(s, owner)
	now, now_ok := platform.parse_rfc3339_utc(platform.clock_now(s.clock))
	if !now_ok do return {}, domain.domain_error(.Internal_Error, "clock returned an unparseable time")
	ids_json := "[]"
	if len(card_ids) > 0 {
		raw, merr := json.marshal(card_ids, allocator = context.temp_allocator)
		if merr != nil do return {}, domain.domain_error(.Internal_Error, "failed to encode card ids")
		ids_json = string(raw)
	}

	items := make([dynamic]Attention_Item, context.temp_allocator)
	views := make([dynamic]Attention_Change_View, 0, len(scopes), context.temp_allocator)
	for scope, i in scopes {
		window, all_time, range_ok := attention_range_duration(scope.since)
		if !range_ok || len(scope.chain_id) > 256 || len(scope.instance_id) > 256 do return {}, domain.domain_error(.Validation_Failed, "invalid attention scope")
		query := attention_page_query(now, window, all_time)
		query.chain_id, query.instance_id = scope.chain_id, scope.instance_id
		query.card_ids_json, query.limit = ids_json, len(card_ids)
		rows, counts, revision, _, read_err := iface.attention_read_page(s.attention_repo, owner, query)
		if read_err.code != .None do return {}, read_err
		if i == 0 do out.revision = revision
		blockers, blocker_err := attention_scope_blockers(s, owner, scope.chain_id, scope.instance_id, &counts)
		if blocker_err.code != .None do return {}, blocker_err

		ids := make([dynamic]string, context.temp_allocator)
		add :: proc(items: ^[dynamic]Attention_Item, ids: ^[dynamic]string, item: Attention_Item) {
			append(ids, string(item.card.card_id))
			for known in items do if known.card.card_id == item.card.card_id do return
			append(items, item)
		}
		for row in rows do add(&items, &ids, attention_row_item(row, now))
		for item in blockers do if slice.contains(card_ids, string(item.card.card_id)) do add(&items, &ids, item)
		append(&views, Attention_Change_View{counts, ids[:]})
	}
	if finish_err := attention_finish_items(s, owner, items[:], true); finish_err.code != .None do return {}, finish_err
	out.items, out.views = items[:], views[:]
	return out, {}
}

// attention_parse_scopes reads "since~chain~instance,…" (chain and instance may
// be empty; ids contain neither separator).
attention_parse_scopes :: proc(raw: string) -> (scopes: []Attention_Scope, ok: bool) {
	out := make([dynamic]Attention_Scope, context.temp_allocator)
	for part in strings.split(raw, ",", context.temp_allocator) {
		fields := strings.split(part, "~", context.temp_allocator)
		if len(fields) != 3 do return nil, false
		append(&out, Attention_Scope{fields[0], fields[1], fields[2]})
	}
	return out[:], true
}
