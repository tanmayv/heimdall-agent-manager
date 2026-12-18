package agent

import "base:runtime"
import "core:strings"
import "core:testing"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import sqlite "odin_test:hub/repository/sqlite"
import platform "odin_test:hub/platform"
import project_service "odin_test:hub/service/project"

// boundary_access approvals (docs/specs/sandboxed-agents.md §5.12): lease-free
// snapshots, scoped resolve (persists nothing), the bridge's remember (grant_mac,
// chain/project from the instance record, browser at most chain) and lookup
// (chain first, then project, revoked ignored, foreign bridge/owner refused),
// list and revoke with one audit row and the sandbox_access_revoked frame to
// every bridge of the owner.

@(private = "file")
Sba :: struct {
	insts:    [dynamic]domain.Agent_Instance,
	commands: [dynamic]project_service.Runtime_Command,
	conn:     sqlite.Conn,
	impl:     sqlite.Sandbox_Access_Repo_SQLite,
	access:   iface.Sandbox_Access_Repository,
	ev_impl:  sqlite.Sandbox_Event_Repo_SQLite,
	events:   iface.Sandbox_Event_Repository,
	agents:   iface.Agent_Repository,
	bridges:  iface.Bridge_Repository,
	clock:    platform.Clock,
	ids:      platform.ID_Generator,
	svc:      Agent_Service,
}

@(private = "file")
SBA_KEY :: "ab0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcd"
@(private = "file")
SBA_KEY_2 :: "cd0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcd"
@(private = "file")
SBA_MAC :: "ee0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcd"

@(private = "file")
sba_get_instance :: proc(ctx: rawptr, instance_id: string) -> (domain.Agent_Instance, bool, domain.Domain_Error) {
	s := (^Sba)(ctx)
	for inst in s.insts do if inst.agent_instance_id == instance_id {
		c := inst
		c.agent_instance_id = strings.clone(inst.agent_instance_id)
		c.owner_user_id = domain.User_ID(strings.clone(string(inst.owner_user_id)))
		c.bridge_id = strings.clone(inst.bridge_id)
		c.project_id = domain.Project_ID(strings.clone(string(inst.project_id)))
		c.chain_id = strings.clone(inst.chain_id)
		c.runtime_status = strings.clone(inst.runtime_status)
		c.stopped_by = strings.clone(inst.stopped_by)
		return c, true, {}
	}
	return {}, false, domain.domain_error(.Not_Found, "agent instance not found")
}

@(private = "file")
sba_list_bridges :: proc(ctx: rawptr, owner: domain.User_ID) -> ([]domain.Bridge, domain.Domain_Error) {
	if owner != "owner" do return nil, {}
	out := make([]domain.Bridge, 2, context.temp_allocator)
	out[0] = {bridge_id = "brg_1", owner_user_id = "owner"}
	out[1] = {bridge_id = "brg_2", owner_user_id = "owner"}
	return out, {}
}

@(private = "file")
sba_send :: proc(ctx: rawptr, cmd: project_service.Runtime_Command) -> (bool, domain.Domain_Error) {
	s := (^Sba)(ctx)
	append(&s.commands, project_service.Runtime_Command{bridge_id = strings.clone(cmd.bridge_id, runtime.heap_allocator()), command_id = "", body_json = strings.clone(cmd.body_json, runtime.heap_allocator())})
	return true, {}
}

@(private = "file")
sba_now :: proc(ctx: rawptr) -> string { return "2026-12-19T10:00:00Z" }

@(private = "file")
sba_open :: proc(t: ^testing.T, s: ^Sba) -> bool {
	conn, opened, _ := sqlite.open(":memory:")
	if !testing.expect(t, opened) do return false
	s.conn = conn
	ok, err := sqlite.run_migrations(&s.conn)
	if !testing.expect(t, ok, err.message) do return false
	s.access = sqlite.new_sandbox_access_repository(&s.impl, &s.conn)
	s.events = sqlite.new_sandbox_event_repository(&s.ev_impl, &s.conn)
	append(&s.insts, domain.Agent_Instance{agent_instance_id = "inst_a", owner_user_id = "owner", bridge_id = "brg_1", project_id = "prj_1", chain_id = "chn_1", runtime_status = "running"})
	append(&s.insts, domain.Agent_Instance{agent_instance_id = "inst_b", owner_user_id = "owner", bridge_id = "brg_1", project_id = "prj_1", chain_id = "chn_2", runtime_status = "running"})
	append(&s.insts, domain.Agent_Instance{agent_instance_id = "inst_c", owner_user_id = "owner", bridge_id = "brg_2", project_id = "prj_1", chain_id = "chn_1", runtime_status = "running"})
	append(&s.insts, domain.Agent_Instance{agent_instance_id = "inst_x", owner_user_id = "stranger", bridge_id = "brg_x", project_id = "prj_1", chain_id = "chn_1", runtime_status = "running"})
	append(&s.insts, domain.Agent_Instance{agent_instance_id = "inst_np", owner_user_id = "owner", bridge_id = "brg_1", project_id = "", chain_id = "", runtime_status = "running"})
	append(&s.insts, domain.Agent_Instance{agent_instance_id = "inst_nc", owner_user_id = "owner", bridge_id = "brg_1", project_id = "prj_1", chain_id = "", runtime_status = "running"})
	s.agents = iface.Agent_Repository{ctx = s, get_instance = sba_get_instance}
	s.bridges = iface.Bridge_Repository{ctx = s, list_by_owner = sba_list_bridges}
	s.clock = platform.Clock{ctx = s, now = sba_now}
	s.ids = platform.real_id_generator()
	s.svc = new_agent_service(&s.agents, &s.bridges, &s.clock, &s.ids)
	s.svc.bridge_command_sink = project_service.Bridge_Command_Sink{ctx = s, send_runtime_command = sba_send}
	s.svc.sandbox_access = &s.access
	s.svc.sandbox_events = &s.events
	return true
}

@(private = "file")
sba_close :: proc(s: ^Sba) {
	sqlite.close(&s.conn)
	for c in s.commands { delete(c.bridge_id, runtime.heap_allocator()); delete(c.body_json, runtime.heap_allocator()) }
	delete(s.commands)
	delete(s.insts)
}

@(private = "file")
sba_user :: proc(user := "owner") -> contracts.Auth_Context {
	return contracts.Auth_Context{kind = .Session, user_id = user}
}

// A boundary_access snapshot for `instance` with one blocker (target_key `key`).
@(private = "file")
sba_snapshot :: proc(instance, blocker_id, key: string, revision: int, lease_free := true) -> string {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, `{"type":"agent_blockers","agent_instance_id":"`); strings.write_string(&b, instance)
	strings.write_string(&b, `","revision":`); strings.write_int(&b, revision)
	if lease_free do strings.write_string(&b, `,"lease_free":true`)
	strings.write_string(&b, `,"blockers":[{"blocker_id":"`); strings.write_string(&b, blocker_id)
	strings.write_string(&b, `","kind":"boundary_access","tool_name":"host","summary":"Sandbox asks to reach a host","input":{"resource":"host","target_sealed":"vault:v2:sealedtarget","target_key":"`)
	strings.write_string(&b, key)
	strings.write_string(&b, `","chain_id":"chn_forged","project_id":"prj_forged"},"created_at":"2026-12-19T09:59:00Z","expires_at":"2026-12-19T10:01:00Z"}]}`)
	return strings.to_string(b)
}

@(private = "file")
sba_lookup :: proc(t: ^testing.T, s: ^Sba, bridge_id, instance_id: string, key := SBA_KEY, owner: domain.User_ID = "owner") -> (string, domain.Domain_Error) {
	body, ok, err := sandbox_access_lookup_for_bridge(&s.svc, owner, bridge_id, instance_id, "host", key)
	if !ok do return "", err
	out := strings.clone(body, context.temp_allocator)
	delete(body)
	return out, {}
}

// The bridge stores a grant it minted (scope chain|project) for `instance`.
@(private = "file")
sba_remember :: proc(s: ^Sba, bridge_id, instance_id, scope, decision: string, key := SBA_KEY, resource := "host", mac := SBA_MAC, owner: domain.User_ID = "owner") -> (string, domain.Domain_Error) {
	body, ok, err := sandbox_access_remember_for_bridge(&s.svc, owner, bridge_id, instance_id, resource, key, "vault:v2:sealedtarget", scope, decision, mac)
	if !ok do return "", err
	out := strings.clone(body, context.temp_allocator)
	delete(body)
	return out, {}
}

@(private = "file")
sba_count :: proc(s: ^Sba, query: string) -> int {
	n, _ := sqlite.scalar_count(&s.conn, query)
	return n
}

@(private = "file")
SBA_NONE :: `{"decision":"","scope":"","decision_id":"","chain_id":"","project_id":"","grant_mac":""}`

@(test)
test_boundary_access_snapshot_is_lease_free_but_permission_is_not :: proc(t: ^testing.T) {
	// Fixture instances are cloned per read, as the real repository does; the
	// service frees only some of them, so the test runs on the temp allocator.
	context.allocator = context.temp_allocator
	s: Sba
	if !sba_open(t, &s) do return
	defer sba_close(&s)
	defer clear_instance_blockers(&s.svc, "inst_a")
	// Without a viewer lease a plain snapshot is refused, with or without a subscription.
	permission := `{"type":"agent_blockers","agent_instance_id":"inst_a","revision":1,"blockers":[{"blocker_id":"blk_p","kind":"permission","tool_name":"Bash"}]}`
	testing.expect(t, !apply_bridge_blockers_leased(&s.svc, "brg_1", permission), "permission snapshot needs a viewer lease")
	testing.expect(t, !apply_bridge_blockers_leased(&s.svc, "brg_1", sba_snapshot("inst_a", "bac_1", SBA_KEY, 2, lease_free = false)), "unmarked boundary_access frame keeps the lease requirement")
	testing.expect_value(t, instance_blocker_count(&s.svc, "inst_a"), 0)
	// lease_free: accepted for the calling bridge's own instance only.
	testing.expect(t, !apply_bridge_blockers_leased(&s.svc, "brg_2", sba_snapshot("inst_a", "bac_1", SBA_KEY, 3)), "another bridge cannot speak for the instance")
	testing.expect(t, !apply_bridge_blockers_leased(&s.svc, "brg_1", sba_snapshot("inst_nope", "bac_1", SBA_KEY, 3)), "unknown instance")
	testing.expect(t, apply_bridge_blockers_leased(&s.svc, "brg_1", sba_snapshot("inst_a", "bac_1", SBA_KEY, 3)), "lease_free boundary_access accepted")
	testing.expect_value(t, instance_blocker_count(&s.svc, "inst_a"), 1)
	body, ok, _ := list_instance_blockers(&s.svc, sba_user(), "inst_a")
	testing.expect(t, ok && strings.contains(body, `"kind":"boundary_access"`) && strings.contains(body, `"target_key":"`+SBA_KEY+`"`), body)
	delete(body)
	// The empty follow-up snapshot (after the decision or timeout) clears the card.
	testing.expect(t, apply_bridge_blockers_leased(&s.svc, "brg_1", `{"type":"agent_blockers","agent_instance_id":"inst_a","revision":4,"lease_free":true,"blockers":[]}`))
	testing.expect_value(t, instance_blocker_count(&s.svc, "inst_a"), 0)
	// A stopped instance takes nothing.
	s.insts[1].stopped_by = "user"
	testing.expect(t, !apply_bridge_blockers_leased(&s.svc, "brg_1", sba_snapshot("inst_b", "bac_2", SBA_KEY, 1)))
}

@(test)
test_boundary_access_resolve_scopes_persist_nothing :: proc(t: ^testing.T) {
	// Fixture instances are cloned per read, as the real repository does; the
	// service frees only some of them, so the test runs on the temp allocator.
	context.allocator = context.temp_allocator
	s: Sba
	if !sba_open(t, &s) do return
	defer sba_close(&s)
	defer clear_instance_blockers(&s.svc, "inst_a")
	testing.expect(t, apply_bridge_blockers_snapshot(&s.svc, "brg_1", sba_snapshot("inst_a", "bac_a", SBA_KEY, 1)))

	// Bad scope.
	_, ok, err := resolve_instance_blocker(&s.svc, sba_user(), "inst_a", "bac_a", "allow", "", "vault:v2:op", "forever")
	testing.expect(t, !ok)
	testing.expect_value(t, err.code, domain.Error_Code.Validation_Failed)

	// once (the default), chain and project: each delivered with its scope, none stored,
	// no decision_id in the answer.
	for scope, i in ([]string{"", "chain", "project"}) {
		body, ok2, err2 := resolve_instance_blocker(&s.svc, sba_user(), "inst_a", "bac_a", "allow", "", "vault:v2:op", scope)
		testing.expect(t, ok2, err2.message)
		want_scope := scope if scope != "" else "once"
		testing.expectf(t, strings.contains(body, strings.concatenate({`"scope":"`, want_scope, `"`}, context.temp_allocator)) && !strings.contains(body, `"decision_id"`), "%s: %s", scope, body)
		delete(body)
		if !testing.expect_value(t, len(s.commands), i + 1) do continue
		for want in ([]string{`"type":"permission_decision"`, `"request_id":"bac_a"`, `"decision":"allow"`, `"sealed_op":"vault:v2:op"`}) {
			testing.expectf(t, strings.contains(s.commands[i].body_json, want), "missing %s in %s", want, s.commands[i].body_json)
		}
		testing.expect(t, strings.contains(s.commands[i].body_json, strings.concatenate({`"scope":"`, want_scope, `"`}, context.temp_allocator)), s.commands[i].body_json)
	}
	rows, _ := iface.sandbox_access_list_by_project(&s.access, "owner", "prj_1", true, 50)
	testing.expect_value(t, len(rows), 0)
	got, _ := sba_lookup(t, &s, "brg_1", "inst_a")
	testing.expect_value(t, got, SBA_NONE)

	// The shared browser is never answerable for a whole project.
	browser := `{"agent_instance_id":"inst_a","revision":2,"blockers":[{"blocker_id":"bac_br","kind":"boundary_access","tool_name":"browser","input":{"resource":"browser","target_sealed":"vault:v2:b","target_key":"` + SBA_KEY + `"}}]}`
	testing.expect(t, apply_bridge_blockers_snapshot(&s.svc, "brg_1", browser))
	before := len(s.commands)
	_, ok, err = resolve_instance_blocker(&s.svc, sba_user(), "inst_a", "bac_br", "allow", "", "vault:v2:op", "project")
	testing.expect(t, !ok)
	testing.expect_value(t, err.code, domain.Error_Code.Unprocessable_Entity)
	testing.expect_value(t, len(s.commands), before)
	body, ok3, err3 := resolve_instance_blocker(&s.svc, sba_user(), "inst_a", "bac_br", "allow", "", "vault:v2:op", "chain")
	testing.expect(t, ok3, err3.message)
	delete(body)
}

@(test)
test_boundary_access_bridge_remember_and_lookup :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	s: Sba
	if !sba_open(t, &s) do return
	defer sba_close(&s)

	got, _ := sba_lookup(t, &s, "brg_1", "inst_a")
	testing.expect_value(t, got, SBA_NONE)

	// Validation (400): scope once/unknown, decision, key, sealed, grant_mac (allow needs one).
	_, rerr := sba_remember(&s, "brg_1", "inst_a", "once", "allow")
	testing.expect_value(t, rerr.code, domain.Error_Code.Validation_Failed)
	_, rerr = sba_remember(&s, "brg_1", "inst_a", "chain", "maybe")
	testing.expect_value(t, rerr.code, domain.Error_Code.Validation_Failed)
	_, rerr = sba_remember(&s, "brg_1", "inst_a", "chain", "allow", key = "NOTHEX")
	testing.expect_value(t, rerr.code, domain.Error_Code.Validation_Failed)
	_, rerr = sba_remember(&s, "brg_1", "inst_a", "chain", "allow", resource = "ssh")
	testing.expect_value(t, rerr.code, domain.Error_Code.Validation_Failed)
	_, rerr = sba_remember(&s, "brg_1", "inst_a", "chain", "allow", mac = "")
	testing.expect_value(t, rerr.code, domain.Error_Code.Validation_Failed)
	_, rerr = sba_remember(&s, "brg_1", "inst_a", "chain", "allow", mac = "ABCDEF")
	testing.expect_value(t, rerr.code, domain.Error_Code.Validation_Failed)
	_, bad_sealed, bad_sealed_err := sandbox_access_remember_for_bridge(&s.svc, "owner", "brg_1", "inst_a", "host", SBA_KEY, "api.example.com", "chain", "allow", SBA_MAC)
	testing.expect(t, !bad_sealed)
	testing.expect_value(t, bad_sealed_err.code, domain.Error_Code.Validation_Failed)
	// Browser + project: 422; browser + chain is fine.
	_, rerr = sba_remember(&s, "brg_1", "inst_a", "project", "allow", resource = "browser")
	testing.expect_value(t, rerr.code, domain.Error_Code.Unprocessable_Entity)
	// The instance record must carry the project (and the chain for chain scope).
	_, rerr = sba_remember(&s, "brg_1", "inst_np", "project", "allow")
	testing.expect_value(t, rerr.code, domain.Error_Code.Unprocessable_Entity)
	_, rerr = sba_remember(&s, "brg_1", "inst_nc", "chain", "allow")
	testing.expect_value(t, rerr.code, domain.Error_Code.Unprocessable_Entity)
	// Foreign bridge, foreign owner, foreign instance, unknown instance: 404.
	_, rerr = sba_remember(&s, "brg_2", "inst_a", "chain", "allow")
	testing.expect_value(t, rerr.code, domain.Error_Code.Not_Found)
	_, rerr = sba_remember(&s, "brg_1", "inst_a", "chain", "allow", owner = "stranger")
	testing.expect_value(t, rerr.code, domain.Error_Code.Not_Found)
	_, rerr = sba_remember(&s, "brg_x", "inst_x", "chain", "allow")
	testing.expect_value(t, rerr.code, domain.Error_Code.Not_Found)
	_, rerr = sba_remember(&s, "brg_1", "inst_nope", "chain", "allow")
	testing.expect_value(t, rerr.code, domain.Error_Code.Not_Found)
	rows, _ := iface.sandbox_access_list_by_project(&s.access, "owner", "prj_1", true, 50)
	testing.expect_value(t, len(rows), 0)

	// Chain allow: stored under the instance's chain/project.
	body, rerr2 := sba_remember(&s, "brg_1", "inst_a", "chain", "allow")
	testing.expect_value(t, rerr2.code, domain.Error_Code.None)
	testing.expect(t, strings.has_prefix(body, `{"decision_id":"sad_`) && strings.has_suffix(body, `","scope":"chain","chain_id":"chn_1","project_id":"prj_1"}`), body)
	chain_id := body[len(`{"decision_id":"`):][:strings.index(body[len(`{"decision_id":"`):], `"`)]
	got, _ = sba_lookup(t, &s, "brg_1", "inst_a")
	testing.expect_value(t, got, strings.concatenate({`{"decision":"allow","scope":"chain","decision_id":"`, chain_id, `","chain_id":"chn_1","project_id":"prj_1","grant_mac":"`, SBA_MAC, `"}`}, context.temp_allocator))
	// Same chain on another instance (other bridge, same owner) sees it via its own bridge.
	got, _ = sba_lookup(t, &s, "brg_2", "inst_c")
	testing.expect(t, strings.has_prefix(got, `{"decision":"allow","scope":"chain"`), got)
	// Another chain of the project does not; another target does not.
	got, _ = sba_lookup(t, &s, "brg_1", "inst_b")
	testing.expect_value(t, got, SBA_NONE)
	got, _ = sba_lookup(t, &s, "brg_1", "inst_a", SBA_KEY_2)
	testing.expect_value(t, got, SBA_NONE)

	// Project deny from inst_b (no grant_mac needed): chain_id '' in the row and the lookup.
	body, rerr2 = sba_remember(&s, "brg_1", "inst_b", "project", "deny", mac = "")
	testing.expect_value(t, rerr2.code, domain.Error_Code.None)
	testing.expect(t, strings.has_suffix(body, `","scope":"project","chain_id":"","project_id":"prj_1"}`), body)
	got, _ = sba_lookup(t, &s, "brg_1", "inst_b")
	testing.expect(t, strings.has_prefix(got, `{"decision":"deny","scope":"project"`) && strings.has_suffix(got, `","chain_id":"","project_id":"prj_1","grant_mac":""}`), got)
	got, _ = sba_lookup(t, &s, "brg_1", "inst_a")
	testing.expect(t, strings.has_prefix(got, `{"decision":"allow","scope":"chain"`), got)

	// Supersede: a newer chain decision for the same key replaces the older one.
	body, rerr2 = sba_remember(&s, "brg_1", "inst_a", "chain", "deny", mac = "")
	testing.expect_value(t, rerr2.code, domain.Error_Code.None)
	got, _ = sba_lookup(t, &s, "brg_1", "inst_a")
	testing.expect(t, strings.has_prefix(got, `{"decision":"deny","scope":"chain"`), got)
	all, _ := iface.sandbox_access_list_by_project(&s.access, "owner", "prj_1", true, 50)
	live := 0
	for d in all do if d.revoked_at == "" do live += 1
	testing.expect_value(t, len(all), 3)
	testing.expect_value(t, live, 2)
	for &d in all do domain.sandbox_access_decision_destroy(&d)
	delete(all)
	// A browser grant for a chain is fine.
	_, rerr2 = sba_remember(&s, "brg_1", "inst_a", "chain", "allow", resource = "browser")
	testing.expect_value(t, rerr2.code, domain.Error_Code.None)

	// Lookup refusals: a foreign bridge, a foreign owner, a malformed key.
	_, lerr := sba_lookup(t, &s, "brg_2", "inst_a")
	testing.expect_value(t, lerr.code, domain.Error_Code.Not_Found)
	_, lerr = sba_lookup(t, &s, "brg_1", "inst_a", owner = "stranger")
	testing.expect_value(t, lerr.code, domain.Error_Code.Not_Found)
	_, lerr = sba_lookup(t, &s, "brg_x", "inst_x", owner = "owner")
	testing.expect_value(t, lerr.code, domain.Error_Code.Not_Found)
	_, lerr = sba_lookup(t, &s, "brg_1", "inst_a", "NOTHEX")
	testing.expect_value(t, lerr.code, domain.Error_Code.Validation_Failed)
}

@(test)
test_boundary_access_scope_only_for_boundary_blockers :: proc(t: ^testing.T) {
	// Fixture instances are cloned per read, as the real repository does; the
	// service frees only some of them, so the test runs on the temp allocator.
	context.allocator = context.temp_allocator
	s: Sba
	if !sba_open(t, &s) do return
	defer sba_close(&s)
	defer clear_instance_blockers(&s.svc, "inst_a")
	testing.expect(t, apply_bridge_blockers_snapshot(&s.svc, "brg_1", `{"agent_instance_id":"inst_a","revision":1,"blockers":[{"blocker_id":"blk_p","kind":"permission","tool_name":"Bash"}]}`))
	_, ok, err := resolve_instance_blocker(&s.svc, sba_user(), "inst_a", "blk_p", "allow", "", "vault:v2:op", "chain")
	testing.expect(t, !ok)
	testing.expect_value(t, err.code, domain.Error_Code.Validation_Failed)
	body, ok2, err2 := resolve_instance_blocker(&s.svc, sba_user(), "inst_a", "blk_p", "allow", "", "vault:v2:op")
	testing.expect(t, ok2, err2.message)
	testing.expect(t, !strings.contains(body, `"scope"`), body)
	delete(body)
	if len(s.commands) == 1 do testing.expect(t, !strings.contains(s.commands[0].body_json, `"scope"`), s.commands[0].body_json)
}

@(test)
test_boundary_access_list_and_revoke_notifies_bridges :: proc(t: ^testing.T) {
	// Fixture instances are cloned per read, as the real repository does; the
	// service frees only some of them, so the test runs on the temp allocator.
	context.allocator = context.temp_allocator
	s: Sba
	if !sba_open(t, &s) do return
	defer sba_close(&s)
	_, e1 := sba_remember(&s, "brg_1", "inst_a", "project", "deny", mac = "")
	testing.expect_value(t, e1.code, domain.Error_Code.None)
	_, e2 := sba_remember(&s, "brg_1", "inst_a", "chain", "allow")
	testing.expect_value(t, e2.code, domain.Error_Code.None)
	clear(&s.commands)

	listing, ok, err := list_sandbox_access_decisions(&s.svc, sba_user(), "prj_1", false)
	testing.expect(t, ok, err.message)
	testing.expect(t, strings.count(listing, `"decision_id"`) == 2, listing)
	// Newest first: the chain allow, then the project deny.
	ci := strings.index(listing, `"scope":"chain"`)
	pi := strings.index(listing, `"scope":"project"`)
	testing.expect(t, ci >= 0 && pi > ci, listing)
	testing.expect(t, strings.contains(listing, `"target_sealed":"vault:v2:sealedtarget"`) && strings.contains(listing, `"revoked_at":""`), listing)
	chain_id_start := strings.index(listing, `"decision_id":"`) + len(`"decision_id":"`)
	chain_decision := strings.clone(listing[chain_id_start:][:strings.index(listing[chain_id_start:], `"`)], context.temp_allocator)
	delete(listing)

	// Users only; strangers see nothing and cannot revoke.
	_, ok, err = list_sandbox_access_decisions(&s.svc, contracts.Auth_Context{kind = .Bridge_Token, user_id = "owner"}, "prj_1", false)
	testing.expect_value(t, err.code, domain.Error_Code.Forbidden)
	_, ok, err = list_sandbox_access_decisions(&s.svc, sba_user(), "", false)
	testing.expect_value(t, err.code, domain.Error_Code.Validation_Failed)
	other, _, _ := list_sandbox_access_decisions(&s.svc, sba_user("stranger"), "prj_1", true)
	testing.expect_value(t, other, `{"decisions":[]}`)
	delete(other)
	_, ok, err = revoke_sandbox_access_decision(&s.svc, sba_user("stranger"), chain_decision)
	testing.expect_value(t, err.code, domain.Error_Code.Not_Found)
	testing.expect_value(t, len(s.commands), 0)

	revoked, rok, rerr := revoke_sandbox_access_decision(&s.svc, sba_user(), chain_decision)
	testing.expect(t, rok, rerr.message)
	testing.expect(t, strings.contains(revoked, `"revoked":true`) && strings.contains(revoked, `"revoked_at":"2026-12-19T10:00:00Z"`) && strings.contains(revoked, `"bridges_notified":2`), revoked)
	delete(revoked)
	testing.expect_value(t, len(s.commands), 2)
	// Exactly one audit row: boundary_access/revoked, the decision's chain and
	// project, no instance, no detail, written by the hub.
	if testing.expect_value(t, sba_count(&s, "SELECT count(*) FROM sandbox_events;"), 1) {
		testing.expect_value(t, sba_count(&s, "SELECT count(*) FROM sandbox_events WHERE bridge_id = 'hub' AND agent_instance_id = '' AND chain_id = 'chn_1' AND project_id = 'prj_1' AND kind = 'boundary_access' AND decision = 'revoked' AND detail_sealed = '' AND count = 1 AND ts_ms = 1797674400000 AND received_at = ts_ms;"), 1)
	}
	want := strings.concatenate({`{"type":"sandbox_access_revoked","decision_id":"`, chain_decision, `","resource":"host","target_key":"`, SBA_KEY, `","chain_id":"chn_1","project_id":"prj_1"}`}, context.temp_allocator)
	for c in s.commands do testing.expect_value(t, c.body_json, want)
	if len(s.commands) == 2 {
		testing.expect_value(t, s.commands[0].bridge_id, "brg_1")
		testing.expect_value(t, s.commands[1].bridge_id, "brg_2")
	}
	// The lookup falls back to the project deny; a second revoke is a 404.
	got, _ := sba_lookup(t, &s, "brg_1", "inst_a")
	testing.expect(t, strings.has_prefix(got, `{"decision":"deny","scope":"project"`), got)
	_, ok, err = revoke_sandbox_access_decision(&s.svc, sba_user(), chain_decision)
	testing.expect_value(t, err.code, domain.Error_Code.Not_Found)
	testing.expect_value(t, sba_count(&s, "SELECT count(*) FROM sandbox_events;"), 1)

	live, _, _ := list_sandbox_access_decisions(&s.svc, sba_user(), "prj_1", false)
	testing.expect(t, strings.count(live, `"decision_id"`) == 1 && !strings.contains(live, chain_decision), live)
	delete(live)
	withrevoked, _, _ := list_sandbox_access_decisions(&s.svc, sba_user(), "prj_1", true)
	testing.expect(t, strings.count(withrevoked, `"decision_id"`) == 2, withrevoked)
	delete(withrevoked)
}
