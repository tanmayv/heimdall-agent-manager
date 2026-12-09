package agent

import "core:fmt"
import "core:mem"
import virtual "core:mem/virtual"
import "core:strings"
import "core:testing"
import "core:time"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import jsonx "odin_test:lib/jsonx"
import iface "odin_test:hub/repository/iface"
import sqlite "odin_test:hub/repository/sqlite"
import placement "odin_test:hub/service/placement"
import fleet_settings "odin_test:hub/service/fleet_settings"
import providergroup "odin_test:hub/service/providergroup"
import provider_service "odin_test:hub/service/provider"

// Provider Groups in the agent lifecycle (REQ-PG-5, REQ-DET-5): the start
// fixture (start_begin_test.odin: bridge brg without ACP, codex present) plus
// pi present and the Provider Group service wired in.
Failover_Test :: struct {
	gi:        sqlite.Provider_Group_Repo_SQLite,
	gr:        iface.Provider_Group_Repository,
	ps:        provider_service.Provider_Service,
	placement: placement.Service,
	groups:    providergroup.Service,
	codex:     [2]string, // two active codex models
	pi:        string,
	starts:    [dynamic]string,
	allocator: mem.Allocator,
}

failover_test_log :: proc(ctx: rawptr, line: string) {
	f := (^Failover_Test)(ctx)
	// Starts log from their own scratch arena: keep a copy in the fixture's.
	context.allocator = f.allocator
	append(&f.starts, strings.clone(line))
}

failover_test_open :: proc(t: ^testing.T, h: ^Start_Test, f: ^Failover_Test) -> bool {
	_, perr := iface.bridge_provider_status_upsert(&h.pr, {bridge_id = "brg", provider = "pi", binary_path = "/usr/bin/pi", state = "present", checked_at = START_TEST_NOW})
	if !testing.expect_value(t, perr.code, domain.Error_Code.None) do return false
	f.gr = sqlite.new_provider_group_repository(&f.gi, &h.db)
	f.ps = provider_service.Provider_Service{repo = &h.pr, bridges = &h.br}
	f.placement = placement.new_service(&h.br, &h.ar, &f.ps, &h.registry, {})
	f.groups = providergroup.new_service(&f.gr, &f.placement, &h.clock, &h.ids)
	h.service.provider_groups = &f.groups
	h.service.fixture_start_log = failover_test_log
	h.service.fixture_start_log_ctx = f
	f.allocator = context.allocator
	f.starts = make([dynamic]string)
	n := 0
	for p in ([]string{"codex", "pi"}) {
		entry, found, _ := iface.provider_catalog_get(&h.pr, p)
		if !testing.expectf(t, found, "%s in catalog", p) do return false
		for m in entry.models do if m.state == "active" {
			if p == "pi" && f.pi == "" do f.pi = strings.clone(m.model_id)
			if p == "codex" && n < 2 {f.codex[n] = strings.clone(m.model_id); n += 1}
		}
		domain.provider_catalog_entry_destroy(entry)
	}
	return testing.expect(t, n == 2 && f.pi != "", "codex has two active models and pi one")
}

failover_test_close :: proc(f: ^Failover_Test) {
	for s in f.starts do delete(s)
	delete(f.starts)
	providergroup.service_destroy(&f.groups)
	placement.service_destroy(&f.placement)
}

// Like start_test_run: the scenario runs on an arena (legacy helpers return
// borrowed scratch), so only heap state outside it must be released.
failover_test_run :: proc(t: ^testing.T, scenario: proc(t: ^testing.T, h: ^Start_Test, f: ^Failover_Test)) {
	arena: virtual.Arena
	assert(virtual.arena_init_growing(&arena) == nil)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	h: Start_Test
	f: Failover_Test
	if start_test_open(t, &h) && failover_test_open(t, &h, &f) do scenario(t, &h, &f)
	provider_failover_tracker_destroy(&h.service.failover)
	failover_test_close(&f)
	start_test_close(&h)
}

// failover_test_group creates a named group and points the instance at it.
failover_test_group :: proc(t: ^testing.T, h: ^Start_Test, f: ^Failover_Test, strategy: contracts.Provider_Group_Strategy, entries: []contracts.Provider_Group_Entry) -> string {
	g, err := providergroup.create(&f.groups, "owner", providergroup.Group_Input{name = fmt.tprintf("Failover %d", len(entries)), strategy = strategy, entries = entries})
	if !testing.expect(t, err.code == .None, err.message) do return ""
	ok, serr := iface.agent_set_provider_group(&h.ar, "inst", g.provider_group_id, "")
	testing.expect(t, ok, serr.message)
	return g.provider_group_id
}

// failover_test_fault applies a status report carrying a classified fault for
// the instance's current run and delivers its facts as the Bridge handler does
// (after the write).
failover_test_fault :: proc(t: ^testing.T, h: ^Start_Test, status, kind, scope, cause: string, retry_ms: i64 = 0, reset_known := false) {
	row := start_test_row(t, h)
	defer domain.agent_instance_destroy(&row)
	err_json := fmt.tprintf(`{{"code":"provider_unavailable","class":"recoverable","cause":"%s","message":"limit","fault_kind":"%s","fault_scope":"%s","retry_after_ms":%d%s}}`, cause, kind, scope, retry_ms, `,"reset_known":true` if reset_known else "")
	facts := make([dynamic]Lifecycle_Fact)
	defer lifecycle_facts_destroy(&facts)
	saved, applied, err := apply_bridge_status_report(&h.service, "brg", "inst", row.last_applied_seq + 1, status, "idle", launch_epoch = row.launch_epoch, error_json = err_json, facts = &facts)
	if !testing.expect(t, applied, err.message) do return
	domain.agent_instance_destroy(&saved)
	testing.expect_value(t, len(facts), 1)
	notify_facts(&h.service, facts[:])
}

failover_test_has_start :: proc(f: ^Failover_Test, reason: string) -> int {
	n := 0
	for line in f.starts do if strings.contains(line, fmt.tprintf("reason=%s ", reason)) do n += 1
	return n
}

// A named group: the first launch takes the ordered first entry; a quota fault
// cools it down and relaunches the same instance on the next entry with
// Start_Reason.Provider_Failover; a fault on the last entry exhausts the group
// (no relaunch, a failed row names the exhaustion and the earliest retry).
failover_named_group_scenario :: proc(t: ^testing.T, h: ^Start_Test, f: ^Failover_Test) {
	group := failover_test_group(t, h, f, .Ordered, []contracts.Provider_Group_Entry{
		{position = 0, provider = "codex", model = f.codex[0], transport = "pty"},
		{position = 1, provider = "pi", model = f.pi},
	})
	inst, ok, err := start_instance(&h.service, start_test_auth(), "inst", .User_Start)
	if !testing.expect(t, ok, err.message) do return
	testing.expect_value(t, inst.provider, "codex")
	testing.expect_value(t, inst.model, f.codex[0])
	testing.expect_value(t, inst.provider_group_id, group)
	domain.agent_instance_destroy(&inst)
	testing.expect_value(t, len(h.commands), 1)

	failover_test_fault(t, h, "blocked", "quota_exhausted", "entry", "codex_usage_limit", 120_000)
	_, cooling := providergroup.health_cooling(&f.groups.health, "brg", "codex", "codex", f.codex[0], time.now())
	testing.expect(t, cooling, "the faulted entry cools down")
	row := start_test_row(t, h)
	testing.expect_value(t, row.provider, "pi")
	testing.expect_value(t, row.model, f.pi)
	testing.expect_value(t, row.provider_group_id, group)
	testing.expect_value(t, row.conversation_id, "chat")
	testing.expect_value(t, row.run_count, 5)
	testing.expect_value(t, row.runtime_status, "launching")
	domain.agent_instance_destroy(&row)
	testing.expect_value(t, len(h.commands), 2)
	testing.expect(t, strings.contains(h.commands[1], `"provider":"pi"`), "the relaunch names the next entry")
	testing.expect_value(t, failover_test_has_start(f, "provider_failover"), 1)

	// The same faulted run reported again is superseded: no second failover.
	testing.expect(t, !provider_failover(&h.service, Fault_Fact{run_count = 4, kind = .Quota_Exhausted}, "inst"), "a superseded run never fails over")

	// pi fails too: nothing left on this bridge.
	failover_test_fault(t, h, "blocked", "auth_required", "profile", "pi_auth")
	testing.expect_value(t, len(h.commands), 2)
	row = start_test_row(t, h)
	testing.expect_value(t, row.provider, "pi")
	testing.expect_value(t, row.runtime_status, "blocked")
	domain.agent_instance_destroy(&row)
	// Repeated reports of the exhausted run do nothing more.
	failover_test_fault(t, h, "blocked", "auth_required", "profile", "pi_auth")
	testing.expect_value(t, len(h.commands), 2)

	// A user restart is a retry: cooldowns of the group's choices clear and
	// the cycle starts over at the first entry.
	inst, ok, err = restart_instance(&h.service, start_test_auth(), "inst", .User_Restart)
	if !testing.expect(t, ok, err.message) do return
	testing.expect_value(t, inst.provider, "codex")
	domain.agent_instance_destroy(&inst)
}

// Profile-scoped auth skips every model of the broken login: from codex model
// A the failover goes past codex model B to pi.
failover_profile_auth_scenario :: proc(t: ^testing.T, h: ^Start_Test, f: ^Failover_Test) {
	failover_test_group(t, h, f, .Ordered, []contracts.Provider_Group_Entry{
		{position = 0, provider = "codex", model = f.codex[0], transport = "pty"},
		{position = 1, provider = "codex", model = f.codex[1], transport = "pty"},
		{position = 2, provider = "pi", model = f.pi},
	})
	inst, ok, err := start_instance(&h.service, start_test_auth(), "inst", .User_Start)
	if !testing.expect(t, ok, err.message) do return
	domain.agent_instance_destroy(&inst)
	failover_test_fault(t, h, "blocked", "auth_required", "profile", "codex_auth_required")
	row := start_test_row(t, h)
	defer domain.agent_instance_destroy(&row)
	testing.expect_value(t, row.provider, "pi")
	testing.expect_value(t, len(h.commands), 2)
}

// An entry-scoped quota leaves the other model of the same login usable, and
// a failed exit fails over without the terminal notification (the lease stays).
failover_entry_quota_failed_scenario :: proc(t: ^testing.T, h: ^Start_Test, f: ^Failover_Test) {
	failover_test_group(t, h, f, .Ordered, []contracts.Provider_Group_Entry{
		{position = 0, provider = "codex", model = f.codex[0], transport = "pty"},
		{position = 1, provider = "codex", model = f.codex[1], transport = "pty"},
	})
	terminal_calls := 0
	h.service.hooks.ctx = &terminal_calls
	h.service.hooks.on_terminal = proc(ctx: rawptr, _: string) {(^int)(ctx)^ += 1}
	inst, ok, err := start_instance(&h.service, start_test_auth(), "inst", .User_Start)
	if !testing.expect(t, ok, err.message) do return
	domain.agent_instance_destroy(&inst)
	// A failed exit is terminal: it needs the pty-host's exit evidence.
	row := start_test_row(t, h)
	proof := Process_Exit_Evidence{pid = 42, exit_code = 1, run_count = row.run_count}
	err_json := `{"code":"provider_unavailable","class":"recoverable","cause":"codex_usage_limit","fault_kind":"quota_exhausted","fault_scope":"entry"}`
	facts := make([dynamic]Lifecycle_Fact)
	defer lifecycle_facts_destroy(&facts)
	saved, applied, aerr := apply_bridge_status_report(&h.service, "brg", "inst", row.last_applied_seq + 1, "failed", "idle", launch_epoch = row.launch_epoch, error_json = err_json, facts = &facts, reason = "pty_child_exited", process_exit = &proof)
	domain.agent_instance_destroy(&row)
	if !testing.expect(t, applied, aerr.message) do return
	domain.agent_instance_destroy(&saved)
	notify_facts(&h.service, facts[:])
	testing.expect_value(t, terminal_calls, 0)
	row = start_test_row(t, h)
	defer domain.agent_instance_destroy(&row)
	testing.expect_value(t, row.provider, "codex")
	testing.expect_value(t, row.model, f.codex[1])
	testing.expect_value(t, row.runtime_status, "launching")
}

// The inline 1-entry group: a fault cools the choice down with nothing to fail
// over to (the existing terminal handling runs); an automatic start then
// refuses the cooling choice, and a user start (a retry) clears it.
failover_inline_scenario :: proc(t: ^testing.T, h: ^Start_Test, f: ^Failover_Test) {
	inst, ok, err := start_instance(&h.service, start_test_auth(), "inst", .User_Start)
	if !testing.expect(t, ok, err.message) do return
	testing.expect_value(t, inst.provider_group_id, "")
	testing.expect_value(t, inst.runtime_transport, "pty")
	domain.agent_instance_destroy(&inst)
	failover_test_fault(t, h, "blocked", "quota_exhausted", "profile", "codex_usage_limit")
	testing.expect_value(t, len(h.commands), 1)
	start_test_sql(t, h, "UPDATE agent_instances SET runtime_status='stopped' WHERE agent_instance_id='inst';")
	_, _, started, serr := start(&h.service, start_test_auth(), "inst", {reason = .Event_Wake, if_live = .Refuse})
	testing.expect(t, !started)
	testing.expect_value(t, serr.code, domain.Error_Code.Provider_Unavailable)
	testing.expect_value(t, serr.cause, "provider_group_no_valid_entry")
	testing.expect(t, strings.contains(serr.details_json, "cooling_down"), serr.details_json)
	inst, ok, err = start_instance(&h.service, start_test_auth(), "inst", .User_Start)
	testing.expect(t, ok, err.message)
	domain.agent_instance_destroy(&inst)
	testing.expect_value(t, len(h.commands), 2)
}

// REQ-AGYQ-4/6: Antigravity's post-turn quota fault (the bridge's session-log
// check fails the runtime with an entry-scoped antigravity_quota_exhausted
// fault and the provider's reset as retry_after_ms) fails over from profile A
// to profile B of the same provider. Only A's entry cools down, for the stated
// reset; B stays selectable. Like the codex scenarios, the fixture bridge runs
// PTY only, so the report is the runtime-phase "blocked" status.
failover_antigravity_profiles_scenario :: proc(t: ^testing.T, h: ^Start_Test, f: ^Failover_Test) {
	pr := provider_service.apply_profiles_report(&f.ps, "brg", []domain.Bridge_Provider_Profile{
		{profile_id = "agy_a", provider = "antigravity", enabled = true, state = "ok"},
		{profile_id = "agy_b", provider = "antigravity", enabled = true, state = "ok"},
	})
	if !testing.expect_value(t, pr.code, domain.Error_Code.None) do return
	for profile in ([]string{"agy_a", "agy_b"}) {
		_, perr := iface.bridge_provider_status_upsert(&h.pr, {bridge_id = "brg", provider = "antigravity", profile_id = profile, binary_path = "/usr/bin/agy", state = "present", checked_at = START_TEST_NOW})
		if !testing.expect_value(t, perr.code, domain.Error_Code.None) do return
	}
	entry, found, _ := iface.provider_catalog_get(&h.pr, "antigravity")
	if !testing.expect(t, found, "antigravity in catalog") do return
	model := ""
	for m in entry.models do if m.state == "active" && model == "" do model = strings.clone(m.model_id)
	domain.provider_catalog_entry_destroy(entry)
	if !testing.expect(t, model != "", "antigravity has an active model") do return

	failover_test_group(t, h, f, .Ordered, []contracts.Provider_Group_Entry{
		{position = 0, provider = "antigravity", provider_profile = "agy_a", model = model, transport = "pty"},
		{position = 1, provider = "antigravity", provider_profile = "agy_b", model = model, transport = "pty"},
		{position = 2, provider = "pi", model = f.pi},
	})
	inst, ok, err := start_instance(&h.service, start_test_auth(), "inst", .User_Start)
	if !testing.expect(t, ok, err.message) do return
	testing.expect_value(t, inst.provider, "antigravity")
	testing.expect_value(t, inst.provider_profile, "agy_a")
	domain.agent_instance_destroy(&inst)

	// "Resets in 123h22m46s" as the bridge reports it.
	resets :: i64((123 * 3600 + 22 * 60 + 46) * 1000)
	failover_test_fault(t, h, "blocked", "quota_exhausted", "entry", "antigravity_quota_exhausted", resets)
	now := time.now()
	cooldown, cooling := providergroup.health_cooling(&f.groups.health, "brg", "antigravity", "agy_a", model, now)
	testing.expect(t, cooling && cooldown.kind == .Quota_Exhausted && cooldown.scope == .Entry, "A's entry cools down")
	remaining := time.duration_milliseconds(time.diff(now, cooldown.until))
	testing.expectf(t, remaining > f64(resets - 60_000) && remaining <= f64(resets), "cooldown follows the stated reset: %v ms", remaining)
	_, b_cooling := providergroup.health_cooling(&f.groups.health, "brg", "antigravity", "agy_b", model, now)
	testing.expect(t, !b_cooling, "A's quota never cools B")
	row := start_test_row(t, h)
	defer domain.agent_instance_destroy(&row)
	testing.expect_value(t, row.provider, "antigravity")
	testing.expect_value(t, row.provider_profile, "agy_b")
	testing.expect_value(t, row.model, model)
	testing.expect_value(t, row.runtime_status, "launching")
	testing.expect_value(t, len(h.commands), 2)
	testing.expect(t, strings.contains(h.commands[1], `"provider_profile":"agy_b"`), "the relaunch names profile B")
	testing.expect_value(t, failover_test_has_start(f, "provider_failover"), 1)
}

@(test)
test_provider_failover_antigravity_runtime_quota_moves_to_next_profile :: proc(t: ^testing.T) {failover_test_run(t, failover_antigravity_profiles_scenario)}

@(test)
test_provider_failover_named_group :: proc(t: ^testing.T) {failover_test_run(t, failover_named_group_scenario)}

@(test)
test_provider_failover_profile_auth_skips_same_login :: proc(t: ^testing.T) {failover_test_run(t, failover_profile_auth_scenario)}

@(test)
test_provider_failover_entry_quota_keeps_lease :: proc(t: ^testing.T) {failover_test_run(t, failover_entry_quota_failed_scenario)}

@(test)
test_provider_failover_inline_cooldown_and_user_retry :: proc(t: ^testing.T) {failover_test_run(t, failover_inline_scenario)}

// Open Decision #6: only the catalog default yields to a previous run's PTY.
@(test)
test_runtime_transport_keep_frozen :: proc(t: ^testing.T) {
	R :: provider_service.Runtime_Transport_Resolution
	testing.expect_value(t, runtime_transport_keep_frozen(R{transport = "acp", source = .Catalog_Default}, "pty"), "pty")
	testing.expect_value(t, runtime_transport_keep_frozen(R{transport = "acp", source = .Catalog_Default}, ""), "acp")
	testing.expect_value(t, runtime_transport_keep_frozen(R{transport = "acp", source = .Profile_Setting}, "pty"), "acp")
	testing.expect_value(t, runtime_transport_keep_frozen(R{transport = "acp", source = .Entry_Transport}, "pty"), "acp")
	testing.expect_value(t, runtime_transport_keep_frozen(R{transport = "acp", source = .Instance_Override}, "pty"), "acp")
	testing.expect_value(t, runtime_transport_keep_frozen(R{transport = "pty", source = .Catalog_Default, acp_fallback = true}, "acp"), "pty")
	prev := domain.Agent_Instance{run_count = 2, provider = "claude", provider_profile = "", runtime_transport = "pty"}
	testing.expect_value(t, launch_keep_frozen_transport(prev, {provider = "claude", provider_profile = "claude"}, .User_Start), "pty")
	testing.expect_value(t, launch_keep_frozen_transport(prev, {provider = "claude", provider_profile = "work"}, .User_Start), "")
	testing.expect_value(t, launch_keep_frozen_transport(prev, {provider = "codex"}, .Provider_Failover), "")
	testing.expect_value(t, launch_keep_frozen_transport(prev, {provider = "claude"}, .Reconfiguration), "")
	prev.run_count = 0
	testing.expect_value(t, launch_keep_frozen_transport(prev, {provider = "claude"}, .User_Start), "")
}

// Only classified auth/quota/rate/model faults fail over.
// The cooldown clock of the REQ-AGYQ-8 scenario: real time plus an offset the
// scenario advances (thread-local: tests run in parallel).
@(thread_local, private = "file")
failover_test_clock_offset: time.Duration

@(private = "file")
failover_test_clock :: proc() -> time.Time {return time.time_add(time.now(), failover_test_clock_offset)}

// REQ-AGYQ-8: a user Restart keeps a quota cooldown whose reset the provider
// stated and that has not ended, so the instance starts on the next entry;
// a default-duration quota and an auth fault are still retried at once. With
// every entry cooling down, the restart is refused with the earliest reset;
// once the stated reset has passed, the entry is retried.
failover_restart_keeps_known_reset_scenario :: proc(t: ^testing.T, h: ^Start_Test, f: ^Failover_Test) {
	failover_test_clock_offset = 0
	f.groups.now = failover_test_clock
	failover_test_group(t, h, f, .Ordered, []contracts.Provider_Group_Entry{
		{position = 0, provider = "codex", model = f.codex[0], transport = "pty"},
		{position = 1, provider = "codex", model = f.codex[1], transport = "pty"},
		{position = 2, provider = "pi", model = f.pi},
	})
	inst, ok, err := start_instance(&h.service, start_test_auth(), "inst", .User_Start)
	if !testing.expect(t, ok, err.message) do return
	testing.expect_value(t, inst.model, f.codex[0])
	domain.agent_instance_destroy(&inst)

	// Entry 0: a stated reset two hours out. Entry 1: a quota with no stated
	// reset (the default duration). pi: an auth fault. Exhausted.
	two_hours :: i64(2 * 3600 * 1000)
	failover_test_fault(t, h, "blocked", "quota_exhausted", "entry", "codex_usage_limit", two_hours, reset_known = true)
	failover_test_fault(t, h, "blocked", "quota_exhausted", "entry", "codex_usage_limit")
	failover_test_fault(t, h, "blocked", "auth_required", "profile", "pi_auth")
	row := start_test_row(t, h)
	testing.expect_value(t, row.provider, "pi")
	testing.expect_value(t, row.runtime_status, "blocked")
	domain.agent_instance_destroy(&row)
	c, cooling := providergroup.health_cooling(&f.groups.health, "brg", "codex", "codex", f.codex[0], failover_test_clock())
	testing.expect(t, cooling && c.reset_known, "entry 0 holds the stated reset")

	// The restart skips entry 0 and retries entry 1 (default-duration quota).
	inst, ok, err = restart_instance(&h.service, start_test_auth(), "inst", .User_Restart)
	if !testing.expect(t, ok, err.message) do return
	testing.expect_value(t, inst.provider, "codex")
	testing.expect_value(t, inst.model, f.codex[1])
	domain.agent_instance_destroy(&inst)
	_, cooling = providergroup.health_cooling(&f.groups.health, "brg", "codex", "codex", f.codex[0], failover_test_clock())
	testing.expect(t, cooling, "the stated reset survives the restart")
	_, cooling = providergroup.health_cooling(&f.groups.health, "brg", "pi", "", f.pi, failover_test_clock())
	testing.expect(t, !cooling, "the auth cooldown is cleared: a fixed login is retried")

	// Entry 1 and pi now state resets too (one and three hours): every entry
	// is cooling, so the restart is refused with the earliest reset (entry 1).
	failover_test_fault(t, h, "blocked", "quota_exhausted", "entry", "codex_usage_limit", two_hours / 2, reset_known = true)
	failover_test_fault(t, h, "blocked", "quota_exhausted", "entry", "pi_quota", 3 * two_hours / 2, reset_known = true)
	row = start_test_row(t, h)
	testing.expect_value(t, row.provider, "pi")
	commands := len(h.commands)
	domain.agent_instance_destroy(&row)
	_, ok, err = restart_instance(&h.service, start_test_auth(), "inst", .User_Restart)
	testing.expect(t, !ok, "nothing silently runs on an exhausted provider")
	testing.expect_value(t, err.cause, "provider_group_no_valid_entry")
	retry := jsonx.extract_int(err.details_json, "retry_after_ms", 0)
	testing.expectf(t, retry > int(two_hours / 2) - 60_000 && retry <= int(two_hours / 2), "earliest reset reported: %s", err.details_json)
	testing.expect_value(t, len(h.commands), commands)

	// Past entry 0's stated reset (and entry 1's) a restart retries entry 0.
	failover_test_clock_offset = 2 * time.Hour + time.Second
	inst, ok, err = restart_instance(&h.service, start_test_auth(), "inst", .User_Restart)
	if !testing.expect(t, ok, err.message) do return
	testing.expect_value(t, inst.model, f.codex[0])
	domain.agent_instance_destroy(&inst)
}

@(test)
test_provider_failover_restart_keeps_known_quota_reset :: proc(t: ^testing.T) {failover_test_run(t, failover_restart_keeps_known_reset_scenario)}

// REQ-AGYQ-9: a person picks a group entry to restart on. The pick is one-shot
// (a later plain restart follows the strategy again), wins over a stated-reset
// quota cooldown of its own entry only (other entries keep theirs), and a
// fault on it fails over as usual. A pick that is not in the group, or that
// names a different choice at that position, is refused before any launch; so
// is a pick on a restart a person did not ask for.
failover_preferred_entry_scenario :: proc(t: ^testing.T, h: ^Start_Test, f: ^Failover_Test) {
	failover_test_clock_offset = 0
	f.groups.now = failover_test_clock
	failover_test_group(t, h, f, .Ordered, []contracts.Provider_Group_Entry{
		{position = 0, provider = "codex", model = f.codex[0], transport = "pty"},
		{position = 1, provider = "codex", model = f.codex[1], transport = "pty"},
		{position = 2, provider = "pi", model = f.pi},
	})
	pick :: proc(position: int, provider, model: string) -> contracts.Restart_Instance_Input {
		return {expected_run_count = -1, preferred_entry = contracts.Provider_Group_Entry{position = position, provider = provider, model = model}}
	}
	inst, ok, err := start_instance(&h.service, start_test_auth(), "inst", .User_Start)
	if !testing.expect(t, ok, err.message) do return
	testing.expect_value(t, inst.model, f.codex[0])
	domain.agent_instance_destroy(&inst)

	// A pick over the ordered first entry, then a plain restart: back to entry 0.
	inst, ok, err = restart_instance(&h.service, start_test_auth(), "inst", .User_Restart, pick(2, "pi", f.pi))
	if !testing.expect(t, ok, err.message) do return
	testing.expect_value(t, inst.provider, "pi")
	domain.agent_instance_destroy(&inst)
	inst, ok, err = restart_instance(&h.service, start_test_auth(), "inst", .User_Restart)
	if !testing.expect(t, ok, err.message) do return
	testing.expect_value(t, inst.model, f.codex[0])
	domain.agent_instance_destroy(&inst)

	// Entries 0 and 1 hit quotas with stated resets two hours out: the
	// instance fails over to pi.
	two_hours :: i64(2 * 3600 * 1000)
	failover_test_fault(t, h, "blocked", "quota_exhausted", "entry", "codex_usage_limit", two_hours, reset_known = true)
	failover_test_fault(t, h, "blocked", "quota_exhausted", "entry", "codex_usage_limit", two_hours, reset_known = true)
	row := start_test_row(t, h)
	testing.expect_value(t, row.provider, "pi")
	domain.agent_instance_destroy(&row)

	// Picking entry 1 runs it past its own cooldown and clears only that one.
	inst, ok, err = restart_instance(&h.service, start_test_auth(), "inst", .User_Restart, pick(1, "codex", f.codex[1]))
	if !testing.expect(t, ok, err.message) do return
	testing.expect_value(t, inst.provider, "codex")
	testing.expect_value(t, inst.model, f.codex[1])
	domain.agent_instance_destroy(&inst)
	_, cooling := providergroup.health_cooling(&f.groups.health, "brg", "codex", "codex", f.codex[1], failover_test_clock())
	testing.expect(t, !cooling, "the picked entry's cooldown is cleared")
	c0, cooling0 := providergroup.health_cooling(&f.groups.health, "brg", "codex", "codex", f.codex[0], failover_test_clock())
	testing.expect(t, cooling0 && c0.reset_known, "entry 0 keeps its stated reset")

	// The picked entry faults again: failover skips entry 0 (cooling) to pi.
	failovers := failover_test_has_start(f, "provider_failover")
	failover_test_fault(t, h, "blocked", "quota_exhausted", "entry", "codex_usage_limit", two_hours, reset_known = true)
	row = start_test_row(t, h)
	testing.expect_value(t, row.provider, "pi")
	testing.expect_value(t, failover_test_has_start(f, "provider_failover"), failovers + 1)
	domain.agent_instance_destroy(&row)

	// Refusals: nothing is launched for any of them, and no cooldown is
	// cleared (entry 1 now holds a default-duration quota a plain user retry
	// would drop).
	failover_test_fault(t, h, "blocked", "quota_exhausted", "entry", "pi_quota")
	row = start_test_row(t, h)
	testing.expect_value(t, row.provider, "pi")
	domain.agent_instance_destroy(&row)
	commands := len(h.commands)
	_, ok, err = restart_instance(&h.service, start_test_auth(), "inst", .User_Restart, pick(7, "codex", f.codex[0]))
	testing.expect(t, !ok && err.code == .Conflict, "an unknown position is refused")
	testing.expect_value(t, err.cause, "provider_group_entry_mismatch")
	_, ok, err = restart_instance(&h.service, start_test_auth(), "inst", .User_Restart, pick(0, "codex", f.codex[1]))
	testing.expect(t, !ok && err.cause == "provider_group_entry_mismatch", "a different model at that position is refused")
	_, ok, err = restart_instance(&h.service, start_test_auth(), "inst", .User_Restart, pick(2, "codex", f.pi))
	testing.expect(t, !ok && err.cause == "provider_group_entry_mismatch", "a different provider at that position is refused")
	rollover := pick(0, "codex", f.codex[0])
	_, ok, err = restart_instance(&h.service, start_test_auth(), "inst", .Context_Rollover, rollover)
	testing.expect(t, !ok && err.code == .Validation_Failed, "only a person's restart may pick")
	testing.expect_value(t, len(h.commands), commands)
	_, cooling = providergroup.health_cooling(&f.groups.health, "brg", "pi", "", f.pi, failover_test_clock())
	testing.expect(t, cooling, "a refused pick clears nothing")
	row = start_test_row(t, h)
	testing.expect_value(t, row.provider, "pi")
	domain.agent_instance_destroy(&row)
}

@(test)
test_provider_failover_preferred_entry_pick :: proc(t: ^testing.T) {failover_test_run(t, failover_preferred_entry_scenario)}

@(test)
test_status_report_fault :: proc(t: ^testing.T) {
	fault, ok := status_report_fault(`{"code":"provider_unavailable","cause":"claude_usage_limit","fault_kind":"quota_exhausted","fault_scope":"profile","retry_after_ms":5000}`)
	testing.expect(t, ok && fault.kind == .Quota_Exhausted && fault.scope == .Profile && fault.reason_code == "claude_usage_limit" && fault.retry_after_ms == 5000 && !fault.reset_known)
	fault, ok = status_report_fault(`{"code":"provider_unavailable","cause":"antigravity_quota_exhausted","fault_kind":"quota_exhausted","fault_scope":"entry","retry_after_ms":5000,"reset_known":true}`)
	testing.expect(t, ok && fault.reset_known && fault.retry_after_ms == 5000, "reset_known reaches the Hub's fault")
	fault, ok = status_report_fault(`{"code":"provider_unavailable","cause":"Bad Text!","fault_kind":"auth_required"}`)
	testing.expect(t, ok && fault.kind == .Auth_Required && fault.scope == .Entry && fault.reason_code == "auth_required", "unknown scope is the narrowest; an invalid cause is replaced")
	for body in ([]string{"", `{"code":"internal_error"}`, `{"code":"provider_unavailable","fault_kind":"transient"}`, `{"code":"provider_unavailable","fault_kind":"fatal"}`}) {
		_, ok = status_report_fault(body)
		testing.expectf(t, !ok, "%s does not fail over", body)
	}
}

// REQ-ACP-DEF-4 at launch: codex defaults to ACP, which this bridge cannot run,
// so Pass 1 takes pi (PTY, ready) even though codex comes first; a group of
// only codex falls back to PTY (Pass 2).
failover_acp_pass_scenario :: proc(t: ^testing.T, h: ^Start_Test, f: ^Failover_Test) {
	group := failover_test_group(t, h, f, .Ordered, []contracts.Provider_Group_Entry{
		{position = 0, provider = "codex", model = f.codex[0]},
		{position = 1, provider = "pi", model = f.pi},
	})
	inst, ok, err := start_instance(&h.service, start_test_auth(), "inst", .User_Start)
	if !testing.expect(t, ok, err.message) do return
	testing.expect_value(t, inst.provider, "pi")
	testing.expect_value(t, inst.runtime_transport, "pty")
	domain.agent_instance_destroy(&inst)
	_, uerr := providergroup.update(&f.groups, "owner", group, 1, providergroup.Group_Input{name = "Only codex", strategy = .Ordered, entries = []contracts.Provider_Group_Entry{{position = 0, provider = "codex", model = f.codex[1]}}})
	testing.expect(t, uerr.code == .None, uerr.message)
	inst, ok, err = restart_instance(&h.service, start_test_auth(), "inst", .User_Restart)
	if !testing.expect(t, ok, err.message) do return
	testing.expect_value(t, inst.provider, "codex")
	testing.expect_value(t, inst.model, f.codex[1])
	testing.expect_value(t, inst.runtime_transport, "pty")
	domain.agent_instance_destroy(&inst)
}

@(test)
test_provider_group_launch_acp_passes :: proc(t: ^testing.T) {failover_test_run(t, failover_acp_pass_scenario)}

// REQ-PG-5 adoption outside start: a Fleet runtime naming a group resolves to
// its representative entry and compares by group; a new instance created with
// a group stores it with that entry; a grouped instance whose saved entry is
// no longer launchable stays launchable through the group.
failover_adoption_scenario :: proc(t: ^testing.T, h: ^Start_Test, f: ^Failover_Test) {
	g, gerr := providergroup.create(&f.groups, "owner", providergroup.Group_Input{name = "Adopt", entries = []contracts.Provider_Group_Entry{
		{position = 0, provider = "copilot"}, // absent on brg
		{position = 1, provider = "pi", model = f.pi},
	}})
	if !testing.expect(t, gerr.code == .None, gerr.message) do return
	s := fleet_service(&h.service)
	r, err := fleet_settings.group_runtime_resolve(&s, "owner", "brg", "agt", {provider_group_id = g.provider_group_id, provider_group_strategy = "lru"})
	testing.expect(t, err.code == .None, err.message)
	testing.expect(t, r.provider == "pi" && r.model == f.pi && r.provider_group_id == g.provider_group_id && r.provider_group_strategy == "lru", "representative entry, normalized strategy")
	_, err = fleet_settings.group_runtime_resolve(&s, "owner", "brg", "agt", {provider_group_id = g.provider_group_id, provider_group_strategy = "fastest"})
	testing.expect_value(t, err.cause, "provider_group_invalid_strategy")
	resolved, rerr := fleet_settings.resolve(&s, "owner", "brg", "agt", {provider_group_id = g.provider_group_id})
	testing.expect(t, rerr.code == .None && resolved.runtime.provider == "pi" && resolved.runtime.provider_group_id == g.provider_group_id, "resolve keeps the group")
	domain.fleet_runtime_destroy(resolved.runtime)
	testing.expect(t, domain.fleet_runtime_equal({"pi", "pi", f.pi, g.provider_group_id, "lru"}, {"codex", "codex", "x", g.provider_group_id, "lru"}), "group runtimes compare by group and strategy, not entry")
	testing.expect(t, !domain.fleet_runtime_equal({"pi", "pi", f.pi, g.provider_group_id, ""}, {"pi", "pi", f.pi, g.provider_group_id, "ordered"}), "\"\" (the group's own strategy) is not an override")
	testing.expect(t, !domain.fleet_runtime_equal({"pi", "pi", f.pi, g.provider_group_id, ""}, {"pi", "pi", f.pi, "", ""}), "a group never equals a plain runtime")

	created, ok, cerr := create_instance_stopped(&h.service, start_test_auth(), {agent_id = "agt", bridge_id = "brg", provider_group_id = g.provider_group_id, provider_group_strategy = "round_robin"})
	if testing.expect(t, ok, cerr.message) {
		testing.expect(t, created.provider == "pi" && created.model == f.pi, "the new instance stores the representative entry")
		testing.expect_value(t, created.provider_group_id, g.provider_group_id)
		testing.expect_value(t, created.provider_group_strategy, "round_robin")
		domain.agent_instance_destroy(&created)
	}

	// "inst" runs codex; with codex gone from the bridge its saved entry is
	// not launchable, but a group with pi keeps it launchable.
	_, perr := iface.bridge_provider_status_upsert(&h.pr, {bridge_id = "brg", provider = "codex", state = "absent", checked_at = START_TEST_NOW})
	testing.expect_value(t, perr.code, domain.Error_Code.None)
	row := start_test_row(t, h)
	selection, lerr := launch_selection_launchable(&h.service, row)
	testing.expect(t, lerr.code != .None, "a plain instance pinned to an absent provider is not launchable")
	domain.fleet_runtime_destroy(selection)
	domain.agent_instance_destroy(&row)
	set, serr := iface.agent_set_provider_group(&h.ar, "inst", g.provider_group_id, "")
	testing.expect(t, set, serr.message)
	row = start_test_row(t, h)
	selection, lerr = launch_selection_launchable(&h.service, row)
	testing.expect(t, lerr.code == .None, lerr.message)
	testing.expect(t, selection.provider == "pi" && selection.provider_group_id == g.provider_group_id, "the group's representative stands in")
	domain.fleet_runtime_destroy(selection)
	domain.agent_instance_destroy(&row)
}

@(test)
test_provider_group_adoption_fleet_and_instances :: proc(t: ^testing.T) {failover_test_run(t, failover_adoption_scenario)}

// failover_test_acp_fault reports what the Bridge sends when it closes an ACP
// runtime on a classified fault: stopped, acp_runtime_failed (or, from a
// Bridge that predates it or a child that exited, acp_error_child_closed), the
// current launch_epoch and no PTY exit evidence. Delivers the facts after the
// write.
failover_test_acp_fault :: proc(t: ^testing.T, h: ^Start_Test, kind, scope, cause: string, retry_ms: i64 = 0, reason := "acp_runtime_failed", message := "limit") -> bool {
	// The test bridge has no ACP feature: mark the current run as an ACP one
	// (transport and its explicit launch epoch) as the Bridge would have it.
	start_test_sql(t, h, "UPDATE agent_instances SET runtime_transport='acp', launch_epoch='launch_acp_' || run_count WHERE agent_instance_id='inst';")
	row := start_test_row(t, h)
	defer domain.agent_instance_destroy(&row)
	err_json := fmt.tprintf(`{{"code":"provider_unavailable","class":"recoverable","cause":"%s","message":"%s","fault_kind":"%s","fault_scope":"%s","retry_after_ms":%d}}`, cause, message, kind, scope, retry_ms)
	facts := make([dynamic]Lifecycle_Fact)
	defer lifecycle_facts_destroy(&facts)
	saved, applied, err := apply_bridge_status_report(&h.service, "brg", "inst", row.last_applied_seq + 1, "stopped", "idle", launch_epoch = row.launch_epoch, error_json = err_json, facts = &facts, reason = reason)
	if !testing.expect(t, applied, err.message) do return false
	domain.agent_instance_destroy(&saved)
	notify_facts(&h.service, facts[:])
	return true
}

// Review #1/#3: an ACP runtime closed on a quota fault fails over (no PTY exit
// evidence needed; the lease stays), and when the group is exhausted the
// stopped row names the exhaustion and the earliest retry. A later report of
// the same run keeps it visible; the same fault re-sent is not re-recorded.
failover_acp_stop_scenario :: proc(t: ^testing.T, h: ^Start_Test, f: ^Failover_Test) {
	failover_test_group(t, h, f, .Ordered, []contracts.Provider_Group_Entry{
		{position = 0, provider = "codex", model = f.codex[0], transport = "pty"},
		{position = 1, provider = "codex", model = f.codex[1], transport = "pty"},
	})
	terminal_calls := 0
	h.service.hooks.ctx = &terminal_calls
	h.service.hooks.on_terminal = proc(ctx: rawptr, _: string) {(^int)(ctx)^ += 1}
	inst, ok, err := start_instance(&h.service, start_test_auth(), "inst", .User_Start)
	if !testing.expect(t, ok, err.message) do return
	domain.agent_instance_destroy(&inst)
	if !failover_test_acp_fault(t, h, "quota_exhausted", "entry", "codex_usage_limit", 90_000) do return
	testing.expect_value(t, terminal_calls, 0)
	testing.expect_value(t, failover_test_has_start(f, "provider_failover"), 1)
	row := start_test_row(t, h)
	testing.expect_value(t, row.model, f.codex[1])
	testing.expect_value(t, row.runtime_status, "launching")
	domain.agent_instance_destroy(&row)

	// The second entry hits its limit too: exhausted, the row stays stopped
	// and says so (with the earliest retry), and the terminal notice runs. A
	// Bridge that predates acp_runtime_failed still fails over.
	if !failover_test_acp_fault(t, h, "quota_exhausted", "entry", "codex_usage_limit", 120_000, reason = "acp_error_child_closed") do return
	testing.expect_value(t, failover_test_has_start(f, "provider_failover"), 1)
	testing.expect_value(t, terminal_calls, 1)
	row = start_test_row(t, h)
	testing.expect_value(t, row.runtime_status, "stopped")
	testing.expect(t, strings.contains(row.last_error_json, `"provider_group_exhausted"`), row.last_error_json)
	testing.expect(t, strings.contains(row.last_error_json, `"retry_after_ms":`), row.last_error_json)
	testing.expect(t, !strings.contains(row.last_error_json, `"retry_after_ms":0`), row.last_error_json)
	domain.agent_instance_destroy(&row)

	// Review #5: the same fault on the same run is recorded once.
	row = start_test_row(t, h)
	testing.expect(t, !failover_fault_first(&h.service, "inst", row.run_count, .Quota_Exhausted), "already recorded for this run")
	testing.expect(t, failover_fault_first(&h.service, "inst", row.run_count, .Auth_Required), "another kind is new")
	testing.expect(t, failover_fault_first(&h.service, "inst", row.run_count + 1, .Auth_Required), "a new run is new")
	domain.agent_instance_destroy(&row)
}

// An ACP model the adapter does not offer (acp_model_unavailable) is an
// entry-scoped fault: the runtime the Bridge closed fails over to the next
// entry, and the stopped run names the real cause, not how the child went away.
failover_acp_model_unavailable_scenario :: proc(t: ^testing.T, h: ^Start_Test, f: ^Failover_Test) {
	failover_test_group(t, h, f, .Ordered, []contracts.Provider_Group_Entry{
		{position = 0, provider = "codex", model = f.codex[0], transport = "pty"},
		{position = 1, provider = "codex", model = f.codex[1], transport = "pty"},
	})
	inst, ok, err := start_instance(&h.service, start_test_auth(), "inst", .User_Start)
	if !testing.expect(t, ok, err.message) do return
	domain.agent_instance_destroy(&inst)
	if !failover_test_acp_fault(t, h, "model_unavailable", "entry", "model_unavailable", 60_000, message = "acp_model_unavailable") do return
	testing.expect_value(t, failover_test_has_start(f, "provider_failover"), 1)
	row := start_test_row(t, h)
	testing.expect_value(t, row.model, f.codex[1])
	testing.expect_value(t, row.runtime_status, "launching")
	domain.agent_instance_destroy(&row)
}

// A non-auth ACP runtime error that is not a provider fault (a protocol error)
// still stops the instance on the Hub, with that error as its status and
// last_error, and no failover. A repeated report of the same stop is not
// another attempt; a report without the error stays an observation.
failover_acp_unclassified_stop_scenario :: proc(t: ^testing.T, h: ^Start_Test, f: ^Failover_Test) {
	failover_test_group(t, h, f, .Ordered, []contracts.Provider_Group_Entry{
		{position = 0, provider = "codex", model = f.codex[0], transport = "pty"},
		{position = 1, provider = "codex", model = f.codex[1], transport = "pty"},
	})
	inst, ok, err := start_instance(&h.service, start_test_auth(), "inst", .User_Start)
	if !testing.expect(t, ok, err.message) do return
	domain.agent_instance_destroy(&inst)
	start_test_sql(t, h, "UPDATE agent_instances SET runtime_transport='acp', launch_epoch='launch_acp_' || run_count WHERE agent_instance_id='inst';")
	row := start_test_row(t, h)
	seq := row.last_applied_seq
	epoch := strings.clone(row.launch_epoch, context.temp_allocator)
	domain.agent_instance_destroy(&row)

	_, applied, aerr := apply_bridge_status_report(&h.service, "brg", "inst", seq + 1, "stopped", "idle", launch_epoch = epoch, reason = "acp_runtime_failed")
	testing.expect(t, !applied, "a terminal ACP report without its error is not exit evidence")
	testing.expect_value(t, aerr.code, domain.Error_Code.Conflict)

	err_json := `{"code":"acp_unavailable","class":"recoverable","cause":"acp_protocol_error","message":"acp_protocol_error"}`
	for i in 0..<2 {
		facts := make([dynamic]Lifecycle_Fact)
		defer lifecycle_facts_destroy(&facts)
		saved, sent, serr := apply_bridge_status_report(&h.service, "brg", "inst", seq + 2 + i, "stopped", "idle", launch_epoch = epoch, error_json = err_json, facts = &facts, reason = "acp_runtime_failed")
		if !testing.expect(t, sent, serr.message) do return
		domain.agent_instance_destroy(&saved)
		notify_facts(&h.service, facts[:])
	}
	testing.expect_value(t, failover_test_has_start(f, "provider_failover"), 0)
	row = start_test_row(t, h)
	defer domain.agent_instance_destroy(&row)
	testing.expect_value(t, row.runtime_status, "stopped")
	testing.expect_value(t, row.status_message, "acp_protocol_error")
	testing.expect_value(t, row.model, f.codex[0])
	testing.expect(t, strings.contains(row.last_error_json, `"cause":"acp_protocol_error"`), row.last_error_json)
	testing.expect(t, strings.contains(row.last_error_json, `"attempt":1`), row.last_error_json)
}

// Review #3 for 'blocked': an exhausted auth fault is persisted on a blocked
// row and survives a later blocked report of the same run.
failover_blocked_exhausted_scenario :: proc(t: ^testing.T, h: ^Start_Test, f: ^Failover_Test) {
	failover_test_group(t, h, f, .Ordered, []contracts.Provider_Group_Entry{
		{position = 0, provider = "codex", model = f.codex[0], transport = "pty"},
		{position = 1, provider = "pi", model = f.pi},
	})
	inst, ok, err := start_instance(&h.service, start_test_auth(), "inst", .User_Start)
	if !testing.expect(t, ok, err.message) do return
	domain.agent_instance_destroy(&inst)
	failover_test_fault(t, h, "blocked", "auth_required", "provider", "codex_login_required")
	failover_test_fault(t, h, "blocked", "auth_required", "provider", "pi_login_required")
	row := start_test_row(t, h)
	testing.expect_value(t, row.provider, "pi")
	testing.expect_value(t, row.runtime_status, "blocked")
	testing.expect(t, strings.contains(row.last_error_json, `"provider_group_exhausted"`), row.last_error_json)
	seq := row.last_applied_seq
	epoch := strings.clone(row.launch_epoch, context.temp_allocator)
	domain.agent_instance_destroy(&row)
	saved, applied, aerr := apply_bridge_status_report(&h.service, "brg", "inst", seq + 1, "blocked", "idle", launch_epoch = epoch)
	if testing.expect(t, applied, aerr.message) do domain.agent_instance_destroy(&saved)
	row = start_test_row(t, h)
	testing.expect(t, strings.contains(row.last_error_json, `"provider_group_exhausted"`), "still visible on the same blocked run")
	domain.agent_instance_destroy(&row)
}

// Review #2: a Provider_Failover start refuses an instance a person stopped
// after the fault, though run_count still matches.
failover_user_stop_race_scenario :: proc(t: ^testing.T, h: ^Start_Test, f: ^Failover_Test) {
	failover_test_group(t, h, f, .Ordered, []contracts.Provider_Group_Entry{
		{position = 0, provider = "codex", model = f.codex[0], transport = "pty"},
		{position = 1, provider = "pi", model = f.pi},
	})
	inst, ok, err := start_instance(&h.service, start_test_auth(), "inst", .User_Start)
	if !testing.expect(t, ok, err.message) do return
	run_count := inst.run_count
	domain.agent_instance_destroy(&inst)
	commands := len(h.commands)
	start_test_sql(t, h, "UPDATE agent_instances SET stopped_by='user', stop_reason='user_stop', runtime_status='stopped' WHERE agent_instance_id='inst';")
	_, sent, serr := start_with_launch_context(&h.service, contracts.Auth_Context{kind = .Session, user_id = "owner"}, "inst", Start_Request{if_live = .Relaunch, reason = .Provider_Failover, expected_run_count = &run_count})
	testing.expect(t, !sent, "no relaunch of a user-stopped instance")
	testing.expect_value(t, serr.code, domain.Error_Code.Conflict)
	testing.expect_value(t, len(h.commands), commands)
	row := start_test_row(t, h)
	testing.expect_value(t, row.stopped_by, "user")
	domain.agent_instance_destroy(&row)
}

@(test)
test_provider_failover_acp_stop_and_exhaustion :: proc(t: ^testing.T) {failover_test_run(t, failover_acp_stop_scenario)}

@(test)
test_provider_failover_acp_model_unavailable :: proc(t: ^testing.T) {failover_test_run(t, failover_acp_model_unavailable_scenario)}

@(test)
test_provider_failover_acp_unclassified_stop :: proc(t: ^testing.T) {failover_test_run(t, failover_acp_unclassified_stop_scenario)}

@(test)
test_provider_failover_blocked_exhaustion_persists :: proc(t: ^testing.T) {failover_test_run(t, failover_blocked_exhausted_scenario)}

@(test)
test_provider_failover_refuses_user_stopped :: proc(t: ^testing.T) {failover_test_run(t, failover_user_stop_race_scenario)}
