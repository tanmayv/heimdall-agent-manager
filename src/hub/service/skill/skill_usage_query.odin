// Skill usage queries (docs/plans/skills-catalog-and-usage.md §3.2, §4.3,
// §5.3). Owners read grouped loads, raw recent events, per-skill 30-day stats
// for the merged list, and per-bridge delivery state for a skill's detail.
// Usage rows identify a skill by (skill_kind, skill_ref); the API speaks slugs.
package skill

import "core:strconv"
import "core:strings"
import "core:time"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import platform "odin_test:hub/platform"
import iface "odin_test:hub/repository/iface"
import ownership "odin_test:hub/service/ownership"
import placement "odin_test:hub/service/placement"

SKILL_USAGE_LOADS_WINDOW_DAYS :: 30
SKILL_USAGE_GROUPS_MAX :: 1000
SKILL_USAGE_EVENTS_DEFAULT_LIMIT :: 50
SKILL_USAGE_EVENTS_MAX_LIMIT :: 200

Skill_Usage_Report_Input :: struct {
	skill:    string, // slug of any source; "" = every skill
	agent_id: string,
	provider: string,
	from:     string, // YYYY-MM-DD or RFC 3339 UTC; "" = open
	to:       string,
	group_by: string, // a Skill_Usage_Group wire name; "" = day
}

Skill_Usage_Events_Input :: struct {
	skill:    string,
	agent_id: string,
	cursor:   string, // the seq of the last row of the previous page
	limit:    int,
}

Skill_Usage_Events_Page :: struct {
	rows:        []contracts.Skill_Usage_Event_View,
	next_cursor: string,
	has_more:    bool,
}

// skill_usage_now is the service clock as a time; tests without a clock fall
// back to the wall clock.
@(private = "file")
skill_usage_now :: proc(s: ^Skill_Service) -> time.Time {
	if now, ok := platform.parse_rfc3339_utc(platform.clock_now(s.clock)); ok do return now
	return time.now()
}

// resolve_skill_ref maps a slug of any source to its usage identity:
// builtin+slug, memory+memory_id, catalog+skill_id. Unknown slugs are Not_Found.
resolve_skill_ref :: proc(s: ^Skill_Service, owner: domain.User_ID, slug: string) -> (kind, ref: string, err: domain.Domain_Error) {
	if _, builtin := contracts.agent_scaffold_skill(slug); builtin do return contracts.SKILL_KIND_WIRE[.Builtin], slug, {}
	if strings.has_prefix(slug, domain.SKILL_MEMORY_SLUG_PREFIX) {
		memories, list_err := memory_skills(s, owner)
		if list_err.code != .None do return "", "", list_err
		for m in memories {
			if domain.skill_memory_slug(m.memory_id, context.temp_allocator) == slug do return contracts.SKILL_KIND_WIRE[.Memory], m.memory_id, {}
		}
		return "", "", domain.domain_error(.Not_Found, "skill not found")
	}
	row, found, get_err := iface.skill_get_by_slug(s.skills, owner, slug)
	if !found {
		if get_err.code == .None do get_err = domain.domain_error(.Not_Found, "skill not found")
		return "", "", get_err
	}
	return contracts.SKILL_KIND_WIRE[.Catalog], row.skill_id, {}
}

// Slug_Names turns usage identities back into slugs. Catalog ids are looked up
// once per request (at most SKILL_CATALOG_PER_OWNER_MAX rows, archived included).
@(private = "file")
Slug_Names :: struct {
	s:       ^Skill_Service,
	owner:   domain.User_ID,
	catalog: map[string]string,
	loaded:  bool,
}

@(private = "file")
slug_for :: proc(n: ^Slug_Names, kind, ref: string) -> string {
	switch kind {
	case "builtin": return ref
	case "memory":  return domain.skill_memory_slug(ref, context.temp_allocator)
	case "catalog":
		if !n.loaded {
			n.loaded = true
			n.catalog = make(map[string]string, allocator = context.temp_allocator)
			rows, _ := iface.skill_list(n.s.skills, domain.Skill_Filter{owner_user_id = n.owner})
			for r in rows do n.catalog[r.skill_id] = r.slug
		}
		if slug, ok := n.catalog[ref]; ok do return slug
	}
	return ref
}

// usage_bound parses a from/to bound: a UTC day, or an RFC 3339 instant
// (canonicalised). at_time reports the second form.
@(private = "file")
usage_bound :: proc(value: string, end_of_day: bool) -> (canonical: string, at_time, ok: bool) {
	if value == "" do return "", false, true
	if len(value) == 10 {
		suffix := "T23:59:59Z" if end_of_day else "T00:00:00Z"
		if _, parsed := platform.parse_rfc3339_utc(strings.concatenate({value, suffix}, context.temp_allocator)); !parsed do return "", false, false
		return value, false, true
	}
	t, parsed := platform.parse_rfc3339_utc(value)
	if !parsed do return "", false, false
	return platform.format_rfc3339_utc(t), true, true
}

// skill_usage_report answers GET /api/v1/skill-usage. Day, skill, agent and
// provider groupings read the daily rollup; chain, and any window that starts
// at a time of day inside raw retention, read raw events (§3.2).
skill_usage_report :: proc(s: ^Skill_Service, auth: contracts.Auth_Context, input: Skill_Usage_Report_Input) -> (contracts.Skill_Usage_Report, domain.Domain_Error) {
	if s == nil || s.skills == nil || s.usage == nil || s.usage.aggregate == nil do return {}, domain.domain_error(.Internal_Error, "skill usage is not configured")
	owner, ok, err := ownership.owner_from_auth(auth)
	if !ok do return {}, err
	group_wire := input.group_by if input.group_by != "" else contracts.SKILL_USAGE_GROUP_WIRE[.Day]
	group, group_ok := contracts.skill_usage_group_parse(group_wire)
	if !group_ok do return {}, domain.domain_error(.Validation_Failed, "group_by must be one of day, skill, agent, provider, chain")
	from, from_time, from_ok := usage_bound(input.from, false)
	to, to_time, to_ok := usage_bound(input.to, true)
	if !from_ok || !to_ok do return {}, domain.domain_error(.Validation_Failed, "from and to must be YYYY-MM-DD or RFC 3339 UTC times")

	query := iface.Skill_Usage_Query{owner_user_id = string(owner), agent_id = input.agent_id, provider = input.provider, group_by = group_wire, limit = SKILL_USAGE_GROUPS_MAX}
	if input.skill != "" {
		kind, ref, ref_err := resolve_skill_ref(s, owner, input.skill)
		if ref_err.code != .None do return {}, ref_err
		query.skill_kind, query.skill_ref = kind, ref
	}
	retention_start := platform.format_rfc3339_utc(time.time_add(skill_usage_now(s), -time.Duration(SKILL_USAGE_RETENTION_DAYS) * 24 * time.Hour))
	query.from_events = group == .Chain || (from_time && from >= retention_start)
	source := "events" if query.from_events else "daily"
	if query.from_events {
		// Events compare instants: widen day bounds to the whole day.
		query.from = from if from_time || from == "" else strings.concatenate({from, "T00:00:00Z"}, context.temp_allocator)
		query.to = to if to_time || to == "" else strings.concatenate({to, "T23:59:59Z"}, context.temp_allocator)
	} else {
		// The rollup is per UTC day: an instant bound keeps its day.
		query.from = from[:10] if len(from) >= 10 else from
		query.to = to[:10] if len(to) >= 10 else to
	}

	context.allocator = context.temp_allocator
	groups, agg_err := s.usage.aggregate(s.usage.ctx, query)
	if agg_err.code != .None do return {}, agg_err
	names := Slug_Names{s = s, owner = owner}
	rows := make([]contracts.Skill_Usage_Row, len(groups))
	for g, i in groups {
		key := g.key
		if group == .Skill do key = slug_for(&names, g.skill_kind, g.skill_ref)
		rows[i] = contracts.Skill_Usage_Row{key = key, skill_kind = g.skill_kind, skill_ref = g.skill_ref, loads = g.loads, delivered = g.delivered}
	}
	return contracts.Skill_Usage_Report{
		group_by = group_wire, from = input.from, to = input.to, source = source, rows = rows,
		quality = skill_usage_quality_for(rows, group == .Provider),
	}, {}
}

// skill_usage_quality_for is the compiled coverage table plus one not_tracked
// row for each provider in the data that the table does not name (REQ-SKILL-7).
@(private = "file")
skill_usage_quality_for :: proc(rows: []contracts.Skill_Usage_Row, by_provider: bool) -> []contracts.Skill_Usage_Quality_Wire {
	out := make([dynamic]contracts.Skill_Usage_Quality_Wire, context.temp_allocator)
	append(&out, ..contracts.skill_usage_quality_rows())
	if !by_provider do return out[:]
	outer: for r in rows {
		if r.key == "" do continue
		for e in out do if e.provider == r.key do continue outer
		append(&out, contracts.Skill_Usage_Quality_Wire{provider = r.key, transport = "pty", quality = contracts.SKILL_USAGE_QUALITY_WIRE[.Not_Tracked]})
	}
	return out[:]
}

// skill_usage_events answers GET /api/v1/skill-usage/events: raw events newest
// first, keyset-paged on seq.
skill_usage_events :: proc(s: ^Skill_Service, auth: contracts.Auth_Context, input: Skill_Usage_Events_Input) -> (Skill_Usage_Events_Page, domain.Domain_Error) {
	if s == nil || s.skills == nil || s.usage == nil || s.usage.list_events == nil do return {}, domain.domain_error(.Internal_Error, "skill usage is not configured")
	owner, ok, err := ownership.owner_from_auth(auth)
	if !ok do return {}, err
	query := iface.Skill_Usage_Event_Query{owner_user_id = string(owner), agent_id = input.agent_id}
	if input.cursor != "" {
		seq, parsed := strconv.parse_i64_of_base(input.cursor, 10)
		if !parsed || seq < 1 do return {}, domain.domain_error(.Validation_Failed, "cursor must be a positive integer")
		query.before_seq = seq
	}
	limit := input.limit
	if limit <= 0 do limit = SKILL_USAGE_EVENTS_DEFAULT_LIMIT
	if limit > SKILL_USAGE_EVENTS_MAX_LIMIT do limit = SKILL_USAGE_EVENTS_MAX_LIMIT
	query.limit = limit + 1 // one extra row tells whether another page exists
	if input.skill != "" {
		kind, ref, ref_err := resolve_skill_ref(s, owner, input.skill)
		if ref_err.code != .None do return {}, ref_err
		query.skill_kind, query.skill_ref = kind, ref
	}
	context.allocator = context.temp_allocator
	records, list_err := s.usage.list_events(s.usage.ctx, query)
	if list_err.code != .None do return {}, list_err
	has_more := len(records) > limit
	if has_more do records = records[:limit]
	names := Slug_Names{s = s, owner = owner}
	rows := make([]contracts.Skill_Usage_Event_View, len(records))
	for r, i in records {
		rows[i] = contracts.Skill_Usage_Event_View{
			seq = r.seq, slug = slug_for(&names, r.skill_kind, r.skill_ref), skill_kind = r.skill_kind, skill_ref = r.skill_ref,
			skill_revision = r.skill_revision, agent_id = r.agent_id, instance_id = r.instance_id, chain_id = r.chain_id,
			task_id = r.task_id, project_id = r.project_id, bridge_id = r.bridge_id, provider = r.provider,
			signal = r.signal, occurred_at = r.occurred_at,
		}
	}
	next := ""
	if has_more do next = strconv.write_int(make([]byte, 24), rows[len(rows) - 1].seq, 10)
	return Skill_Usage_Events_Page{rows = rows, next_cursor = next, has_more = has_more}, {}
}

// fill_usage_stats sets loads_30d and last_used_at on merged list rows. A
// missing usage repository leaves them zero (graphs without usage).
fill_usage_stats :: proc(s: ^Skill_Service, owner: domain.User_ID, rows: []contracts.Skill_Summary) -> domain.Domain_Error {
	if s.usage == nil || s.usage.skill_stats == nil || len(rows) == 0 do return {}
	since := platform.format_rfc3339_utc(time.time_add(skill_usage_now(s), -time.Duration(SKILL_USAGE_LOADS_WINDOW_DAYS - 1) * 24 * time.Hour))[:10]
	stats: []iface.Skill_Usage_Skill_Stats
	err: domain.Domain_Error
	{
		context.allocator = context.temp_allocator
		stats, err = s.usage.skill_stats(s.usage.ctx, string(owner), since)
	}
	if err.code != .None do return err
	if len(stats) == 0 do return {}
	by_key := make(map[string]iface.Skill_Usage_Skill_Stats, len(stats), context.temp_allocator)
	for st in stats do by_key[strings.concatenate({st.skill_kind, "|", st.skill_ref}, context.temp_allocator)] = st
	for &r in rows {
		key: string
		switch r.source {
		case contracts.SKILL_SOURCE_WIRE[.Builtin]: key = strings.concatenate({"builtin|", r.slug}, context.temp_allocator)
		case contracts.SKILL_SOURCE_WIRE[.Memory]:
			// A memory row (no skill_id) is the memory skill itself; a catalog row
			// with source memory is a converted skill and has its own id.
			key = strings.concatenate({"memory|", r.source_ref}, context.temp_allocator) if r.skill_id == "" else strings.concatenate({"catalog|", r.skill_id}, context.temp_allocator)
		case: key = strings.concatenate({"catalog|", r.skill_id}, context.temp_allocator)
		}
		if st, ok := by_key[key]; ok {
			r.loads_30d = st.loads
			r.last_used_at = st.last_used_at
		}
	}
	return {}
}

// bridge_deliveries_for is the per-bridge delivery state of one skill (§4.3).
// Rows carry the bridge's label. For a catalog skill, each of the owner's
// non-revoked bridges that does not advertise catalog_skill_v1 is flagged
// needs_update, with a row of its own when it reported nothing (T9).
bridge_deliveries_for :: proc(s: ^Skill_Service, owner: domain.User_ID, kind, ref: string) -> ([]contracts.Skill_Bridge_Delivery, domain.Domain_Error) {
	rows: []iface.Skill_Bridge_Delivery_Row
	if s.usage != nil && s.usage.bridge_deliveries != nil {
		err: domain.Domain_Error
		{
			context.allocator = context.temp_allocator
			rows, err = s.usage.bridge_deliveries(s.usage.ctx, string(owner), kind, ref)
		}
		if err.code != .None do return nil, err
	}
	bridges: []domain.Bridge
	if s.bridges != nil && s.bridges.list_by_owner != nil {
		context.allocator = context.temp_allocator
		// Labels and features are decoration: a failed read leaves them out.
		bridges, _ = iface.bridge_list_by_owner(s.bridges, owner)
	}
	catalog := kind == contracts.SKILL_KIND_WIRE[.Catalog]
	out := make([dynamic]contracts.Skill_Bridge_Delivery, 0, len(rows) + len(bridges))
	for r in rows {
		d := contracts.Skill_Bridge_Delivery{
			bridge_id = strings.clone(r.bridge_id), delivered = r.delivered, skipped = r.skipped, revision = r.revision,
			last_reported_at = strings.clone(r.last_reported_at), reason = strings.clone(r.reason),
		}
		for b in bridges {
			if b.bridge_id != r.bridge_id do continue
			d.bridge_label = strings.clone(b.label)
			d.needs_update = catalog && !placement.bridge_has_feature(b, contracts.BRIDGE_FEATURE_CATALOG_SKILL_V1)
		}
		append(&out, d)
	}
	if catalog {
		outer: for b in bridges {
			if b.status == .Revoked || placement.bridge_has_feature(b, contracts.BRIDGE_FEATURE_CATALOG_SKILL_V1) do continue
			for r in rows do if r.bridge_id == b.bridge_id do continue outer
			append(&out, contracts.Skill_Bridge_Delivery{bridge_id = strings.clone(b.bridge_id), bridge_label = strings.clone(b.label), needs_update = true})
		}
	}
	return out[:], {}
}
