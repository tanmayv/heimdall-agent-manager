// Skill usage ingest (docs/plans/skills-catalog-and-usage.md §3.3, §5.4,
// §5.5). A bridge posts batches of id-only load events and instance delivery
// reports. The Hub trusts the bridge only for what it observed (which skill,
// when, through which signal); owner, bridge, agent, chain, task and project
// come from the bridge token and the Hub's own instance record.
package skill

import "core:crypto/sha2"
import "core:fmt"
import "core:strings"
import "core:time"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import platform "odin_test:hub/platform"
import iface "odin_test:hub/repository/iface"

// Raw events are kept this long; daily rollups are kept indefinitely. Delivery
// rows of instances that are no longer running go after the same time (§2.3).
SKILL_USAGE_RETENTION_DAYS :: 90
// An event claiming to be further in the future than this is refused (clock
// skew between bridge and Hub is far smaller).
SKILL_USAGE_FUTURE_SKEW :: time.Hour
SKILL_USAGE_ID_MAX :: 128

Skill_Usage_Service :: struct {
	usage:  ^iface.Skill_Usage_Repository,
	agents: ^iface.Agent_Repository,
}

new_skill_usage_service :: proc(usage: ^iface.Skill_Usage_Repository, agents: ^iface.Agent_Repository) -> Skill_Usage_Service {
	return {usage = usage, agents = agents}
}

// Counts returned to the bridge. Rejected rows (an instance not owned by the
// calling bridge, a skill not owned by the owner, an event outside the
// retention window, a stale report) are dropped, not retried: a bridge must
// never keep resending a batch the Hub will not take.
Skill_Usage_Ingest_Result :: struct {
	accepted:            int `json:"accepted"`,
	duplicates:          int `json:"duplicates"`,
	rejected:            int `json:"rejected"`,
	deliveries_applied:  int `json:"deliveries_applied"`,
	deliveries_rejected: int `json:"deliveries_rejected"`,
	delivered_counted:   int `json:"delivered_counted"`,
}

// skill_usage_id_valid: bridge-generated ids and refs are short tokens.
skill_usage_id_valid :: proc(value: string) -> bool {
	if len(value) == 0 || len(value) > SKILL_USAGE_ID_MAX do return false
	for ch in transmute([]byte)value {
		ok := ch >= 'a' && ch <= 'z' || ch >= 'A' && ch <= 'Z' || ch >= '0' && ch <= '9' || ch == '_' || ch == '-' || ch == '.' || ch == ':'
		if !ok do return false
	}
	return true
}

// skill_usage_stored_event_id is the key the Hub stores for a bridge event
// id: "sku_" + hex sha256(owner|bridge|event_id) (temp-allocated). A retry from
// the same bridge maps to the same key (idempotent), while a bridge can never
// claim the key of another owner's or bridge's event by predicting its id.
skill_usage_stored_event_id :: proc(owner, bridge_id, event_id: string) -> string {
	key := strings.join({owner, bridge_id, event_id}, "|", context.temp_allocator)
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	sha2.update(&ctx, transmute([]byte)key)
	digest: [sha2.DIGEST_SIZE_256]byte
	sha2.final(&ctx, digest[:])
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, "sku_")
	for x in digest do fmt.sbprintf(&b, "%02x", x)
	return strings.to_string(b)
}

@(private = "file")
Usage_Instance :: struct {
	owned:                                        bool,
	agent_id, chain_id, task_id, project_id, provider: string,
	run_count:                                    int,
}

@(private = "file")
usage_instance :: proc(s: ^Skill_Usage_Service, cache: ^map[string]Usage_Instance, owner, bridge_id, instance_id: string) -> Usage_Instance {
	if cached, seen := cache[instance_id]; seen do return cached
	out: Usage_Instance
	inst, found, _ := iface.agent_get_instance(s.agents, instance_id)
	if found {
		defer domain.agent_instance_destroy(&inst)
		if string(inst.owner_user_id) == owner && inst.bridge_id == bridge_id {
			out = Usage_Instance{
				owned = true,
				agent_id = strings.clone(inst.agent_id, context.temp_allocator),
				chain_id = strings.clone(inst.chain_id, context.temp_allocator),
				task_id = strings.clone(inst.current_task_id, context.temp_allocator),
				project_id = strings.clone(string(inst.project_id), context.temp_allocator),
				provider = strings.clone(inst.provider, context.temp_allocator),
				run_count = inst.run_count,
			}
		}
	}
	cache[strings.clone(instance_id, context.temp_allocator)] = out
	return out
}

@(private = "file")
usage_ref_owned :: proc(s: ^Skill_Usage_Service, cache: ^map[string]bool, owner: string, kind: contracts.Skill_Kind, ref: string) -> (bool, domain.Domain_Error) {
	if kind == .Builtin {
		_, compiled := contracts.agent_scaffold_skill(ref)
		return compiled, {}
	}
	key := strings.concatenate({contracts.SKILL_KIND_WIRE[kind], "|", ref}, context.temp_allocator)
	if owned, seen := cache[key]; seen do return owned, {}
	owned, err := s.usage.ref_owned(s.usage.ctx, owner, contracts.SKILL_KIND_WIRE[kind], ref)
	if err.code != .None do return false, err
	cache[key] = owned
	return owned, {}
}

// ingest_usage stores one batch from bridge_id (owned by owner). It returns
// Validation_Failed for a malformed batch (a bridge bug: the bridge drops it)
// and per-row counts otherwise. Scratch is temp-allocated.
ingest_usage :: proc(s: ^Skill_Usage_Service, owner, bridge_id: string, batch: contracts.Skill_Usage_Batch, now: time.Time) -> (res: Skill_Usage_Ingest_Result, err: domain.Domain_Error) {
	if s == nil || s.usage == nil || s.agents == nil do return res, domain.domain_error(.Internal_Error, "skill usage is not configured")
	if owner == "" || bridge_id == "" do return res, domain.domain_error(.Unauthenticated, "bridge identity is required")
	if len(batch.events) > contracts.SKILL_USAGE_BATCH_MAX do return res, domain.domain_error(.Validation_Failed, "too many events in one batch")
	if len(batch.deliveries) > contracts.SKILL_DELIVERY_REPORTS_MAX do return res, domain.domain_error(.Validation_Failed, "too many delivery reports in one batch")

	// Validate the whole batch before writing anything.
	Parsed :: struct { kind: contracts.Skill_Kind, at: time.Time }
	parsed := make([]Parsed, len(batch.events), context.temp_allocator)
	for e, i in batch.events {
		kind, kind_ok := contracts.skill_kind_parse(e.skill_kind)
		signal, signal_ok := contracts.skill_usage_signal_parse(e.signal)
		at, at_ok := platform.parse_rfc3339_utc(e.occurred_at)
		if !skill_usage_id_valid(e.event_id) || !skill_usage_id_valid(e.instance_id) || !kind_ok || !skill_usage_id_valid(e.skill_ref) ||
		   !signal_ok || signal == .Self_Report || !skill_usage_id_valid(e.provider) || !at_ok || e.skill_revision < 0 {
			return res, domain.domain_error(.Validation_Failed, "invalid skill usage event")
		}
		parsed[i] = {kind = kind, at = at}
	}
	for r in batch.deliveries {
		if !skill_usage_id_valid(r.instance_id) || r.run_count < 0 do return res, domain.domain_error(.Validation_Failed, "invalid skill delivery report")
		if len(r.items) > contracts.SKILL_DELIVERY_ITEMS_MAX do return res, domain.domain_error(.Validation_Failed, "too many items in a skill delivery report")
		for it in r.items {
			_, kind_ok := contracts.skill_kind_parse(it.skill_kind)
			status, status_ok := contracts.skill_delivery_status_parse(it.status)
			reason, reason_ok := contracts.skill_delivery_reason_parse(it.reason)
			if !kind_ok || !status_ok || !reason_ok || it.revision < 0 || (status == .Delivered && reason != .None) || len(it.skill_ref) > SKILL_USAGE_ID_MAX {
				return res, domain.domain_error(.Validation_Failed, "invalid skill delivery item")
			}
		}
	}

	instances := make(map[string]Usage_Instance, allocator = context.temp_allocator)
	refs := make(map[string]bool, allocator = context.temp_allocator)
	oldest := time.time_add(now, -time.Duration(SKILL_USAGE_RETENTION_DAYS) * 24 * time.Hour)
	newest := time.time_add(now, SKILL_USAGE_FUTURE_SKEW)

	rows := make([dynamic]iface.Skill_Usage_Event_Row, 0, len(batch.events), context.temp_allocator)
	for e, i in batch.events {
		inst := usage_instance(s, &instances, owner, bridge_id, e.instance_id)
		at := parsed[i].at
		if !inst.owned || time.diff(oldest, at) < 0 || time.diff(at, newest) < 0 { res.rejected += 1; continue }
		owned, ref_err := usage_ref_owned(s, &refs, owner, parsed[i].kind, e.skill_ref)
		if ref_err.code != .None do return res, ref_err
		if !owned { res.rejected += 1; continue }
		revision := e.skill_revision if parsed[i].kind == .Catalog else 0
		append(&rows, iface.Skill_Usage_Event_Row{
			event_id = skill_usage_stored_event_id(owner, bridge_id, e.event_id), owner_user_id = owner, skill_kind = e.skill_kind, skill_ref = e.skill_ref, skill_revision = revision,
			agent_id = inst.agent_id, instance_id = e.instance_id, chain_id = inst.chain_id, task_id = inst.task_id, project_id = inst.project_id,
			bridge_id = bridge_id, provider = e.provider, signal = e.signal,
			// Canonical form: its first ten bytes are the UTC rollup day.
			occurred_at = platform.format_rfc3339_utc(at),
		})
	}
	if len(rows) > 0 {
		inserted, write_err := s.usage.record_events(s.usage.ctx, rows[:])
		if write_err.code != .None do return res, write_err
		res.accepted = inserted
		res.duplicates = len(rows) - inserted
	}

	reported_at := platform.format_rfc3339_utc(now)
	for r in batch.deliveries {
		inst := usage_instance(s, &instances, owner, bridge_id, r.instance_id)
		// A report from an older run arriving after a restart is stale.
		if !inst.owned || r.run_count < i64(inst.run_count) { res.deliveries_rejected += 1; continue }
		items := make([dynamic]iface.Skill_Delivery_Row, 0, len(r.items), context.temp_allocator)
		seen := make(map[string]bool, allocator = context.temp_allocator)
		for it in r.items {
			// An item without an identity (a name still sealed) or repeated
			// cannot be keyed; it is left out rather than failing the report.
			if !skill_usage_id_valid(it.skill_ref) do continue
			key := strings.concatenate({it.skill_kind, "|", it.skill_ref}, context.temp_allocator)
			if key in seen do continue
			seen[key] = true
			kind, _ := contracts.skill_kind_parse(it.skill_kind)
			if owned, ref_err := usage_ref_owned(s, &refs, owner, kind, it.skill_ref); ref_err.code != .None {
				return res, ref_err
			} else if !owned {
				continue
			}
			append(&items, iface.Skill_Delivery_Row{skill_kind = it.skill_kind, skill_ref = it.skill_ref, revision = it.revision if kind == .Catalog else 0, status = it.status, reason = it.reason})
		}
		counted, write_err := s.usage.replace_deliveries(s.usage.ctx, iface.Skill_Delivery_Write{
			instance_id = r.instance_id, owner_user_id = owner, agent_id = inst.agent_id, bridge_id = bridge_id, provider = inst.provider,
			run_count = r.run_count, reported_at = reported_at, day = reported_at[:10], items = items[:],
		})
		if write_err.code != .None do return res, write_err
		res.deliveries_applied += 1
		res.delivered_counted += counted
	}
	return res, {}
}

// prune_usage deletes raw events and stale delivery rows past retention
// (rollups are kept). Run from the Hub's periodic maintenance sweep.
prune_usage :: proc(s: ^Skill_Usage_Service, now: time.Time) -> (events, deliveries: int, err: domain.Domain_Error) {
	if s == nil || s.usage == nil || s.usage.prune == nil do return 0, 0, {}
	cutoff := platform.format_rfc3339_utc(time.time_add(now, -time.Duration(SKILL_USAGE_RETENTION_DAYS) * 24 * time.Hour))
	return s.usage.prune(s.usage.ctx, cutoff, cutoff)
}
