package providergroup

import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import placement "odin_test:hub/service/placement"

// Strategy selectors (REQ-PG-4) as placement.Selector values, the same pick
// interface placement rules use. Selection hands them the entries that are
// valid on the bridge, as placement candidates in position order
// (rule_position = the entry's position); ctx is a ^Usage_Context holding the
// group's usage rows on that bridge.
//   ordered:     placement.FIRST_SATISFIABLE, the first valid entry.
//   round_robin: the first valid entry after the last-used one (the highest
//                rr_seq, among all of the group's entries), wrapping around.
//   lru:         the least recently used; never-used entries first.
//   mru:         the most recently used; never-used entries last.
// Ties fall back to position order.
Usage_Context :: struct {
	entries: []contracts.Provider_Group_Entry, // the whole group, position order
	usage:   []domain.Provider_Group_Usage,
}

ROUND_ROBIN :: placement.Selector{name = "round_robin", pick = pick_round_robin}
LEAST_RECENTLY_USED :: placement.Selector{name = "lru", pick = pick_lru}
MOST_RECENTLY_USED :: placement.Selector{name = "mru", pick = pick_mru}

// strategy_selector is the selector for a strategy, bound to usage.
strategy_selector :: proc(strategy: contracts.Provider_Group_Strategy, usage: ^Usage_Context) -> placement.Selector {
	sel: placement.Selector
	switch strategy {
	case .Ordered:     sel = placement.FIRST_SATISFIABLE
	case .Round_Robin: sel = ROUND_ROBIN
	case .LRU:         sel = LEAST_RECENTLY_USED
	case .MRU:         sel = MOST_RECENTLY_USED
	}
	sel.ctx = usage
	return sel
}

// candidate_usage is the usage row of the entry a candidate stands for.
@(private)
candidate_usage :: proc(u: ^Usage_Context, c: placement.Candidate) -> (domain.Provider_Group_Usage, bool) {
	if u == nil do return {}, false
	for e in u.entries {
		if e.position != c.rule_position do continue
		for row in u.usage do if domain.provider_group_usage_matches(row, e) do return row, true
		return {}, false
	}
	return {}, false
}

pick_round_robin :: proc(ctx: rawptr, ordered: []placement.Candidate, req: placement.Requirements) -> (int, bool) {
	if len(ordered) == 0 do return 0, false
	u := (^Usage_Context)(ctx)
	if u == nil do return 0, true
	// The cursor: the position of the entry used last on this bridge. It may
	// be an entry that is not valid right now; the next valid one follows it.
	last_seq, last_position := i64(0), -1
	for e in u.entries {
		for row in u.usage do if domain.provider_group_usage_matches(row, e) && row.rr_seq > last_seq {
			last_seq, last_position = row.rr_seq, e.position
		}
	}
	if last_position < 0 do return 0, true
	for c, i in ordered do if c.rule_position > last_position do return i, true
	return 0, true
}

pick_lru :: proc(ctx: rawptr, ordered: []placement.Candidate, req: placement.Requirements) -> (int, bool) {
	return pick_by_recency(ctx, ordered, false)
}

pick_mru :: proc(ctx: rawptr, ordered: []placement.Candidate, req: placement.Requirements) -> (int, bool) {
	return pick_by_recency(ctx, ordered, true)
}

// pick_by_recency compares last_used_at (RFC 3339 UTC, so text order is time
// order). Never-used entries ("") sort before every used one for LRU and after
// every used one for MRU; ties keep position order (the first one wins).
@(private)
pick_by_recency :: proc(ctx: rawptr, ordered: []placement.Candidate, most_recent: bool) -> (int, bool) {
	if len(ordered) == 0 do return 0, false
	u := (^Usage_Context)(ctx)
	best, best_at := -1, ""
	for c, i in ordered {
		row, _ := candidate_usage(u, c)
		at := row.last_used_at
		if best < 0 {best, best_at = i, at; continue}
		if most_recent {
			if at != "" && (best_at == "" || at > best_at) do best, best_at = i, at
		} else {
			if best_at != "" && (at == "" || at < best_at) do best, best_at = i, at
		}
	}
	return best, true
}
