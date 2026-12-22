package remote_bridge

import "core:testing"
import domain "odin_test:hub/domain"
import platform "odin_test:hub/platform"
import iface "odin_test:hub/repository/iface"
import sqlite "odin_test:hub/repository/sqlite"

OWNER :: domain.User_ID("usr_remote")
T0 :: "2026-12-22T08:00:00Z"

Fixture :: struct {
	conn:  sqlite.Conn,
	impl:  sqlite.Remote_Bridge_Repo_SQLite,
	repo:  iface.Remote_Bridge_Repository,
	now:   string,
	clock: platform.Clock,
	svc:   Service,
}

clock_proc :: proc(ctx: rawptr) -> string { return (^string)(ctx)^ }

fixture :: proc(t: ^testing.T) -> ^Fixture {
	f := new(Fixture, context.temp_allocator)
	conn, ok, _ := sqlite.open(":memory:")
	testing.expect(t, ok)
	f.conn = conn
	mig_ok, _ := sqlite.run_migrations(&f.conn)
	testing.expect(t, mig_ok)
	f.repo = sqlite.new_remote_bridge_repository(&f.impl, &f.conn)
	f.now = T0
	f.clock = platform.Clock{ctx = rawptr(&f.now), now = clock_proc}
	f.svc = new_service(&f.repo, &f.clock)
	return f
}

audit :: proc(f: ^Fixture) -> []domain.Remote_Bridge_Transition {
	rows, _ := iface.remote_bridge_list_transitions(&f.repo, OWNER, 0)
	return rows
}

@(test)
test_remote_bridge_starts_disabled_with_a_creation_audit_row :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	f := fixture(t)
	defer sqlite.close(&f.conn)
	rb, err := get(&f.svc, OWNER)
	testing.expect(t, err.code == .None && rb.state == .Disabled && rb.state_version == 1 && rb.bridge_id == "", "created disabled")
	again, _ := get(&f.svc, OWNER)
	testing.expect_value(t, again.state_version, i64(1))
	a := audit(f)
	testing.expect(t, len(a) == 1 && a[0].from_state == "" && a[0].to_state == "disabled", "one creation row, also after a second get")
}

// Every allowed transition succeeds with exactly one audit row; every other one is
// refused and writes nothing (by the service, and by the SQL guard if bypassed).
@(test)
test_remote_bridge_transitions_allowed_refused_and_audited :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	for from in domain.Remote_Bridge_State {
		for to in domain.Remote_Bridge_State {
			if from == to do continue
			f := fixture(t)
			// Walk the record to `from` along allowed edges.
			path := [domain.Remote_Bridge_State][]domain.Remote_Bridge_State{
				.Disabled = {}, .Sleeping = {.Sleeping}, .Starting = {.Sleeping, .Starting},
				.Connected = {.Sleeping, .Connected}, .Draining = {.Sleeping, .Connected, .Draining},
				.Needs_Reenroll = {.Sleeping, .Needs_Reenroll},
			}
			for step in path[from] {
				_, e := transition(&f.svc, {owner = OWNER, to = step, reason = "setup", actor_kind = .System})
				testing.expect_value(t, e.code, domain.Error_Code.None)
			}
			rb0, _ := get(&f.svc, OWNER) // creates the row (and its creation audit row) first
			before := len(audit(f))
			rb, err := transition(&f.svc, {owner = OWNER, to = to, reason = "test", actor_kind = .User, actor_id = "usr_remote"})
			after := audit(f)
			if transition_allowed(from, to) {
				testing.expectf(t, err.code == .None && rb.state == to && rb.state_version == rb0.state_version + 1, "%v -> %v allowed", from, to)
				testing.expectf(t, len(after) == before + 1, "%v -> %v writes one audit row", from, to)
				last := after[len(after) - 1]
				testing.expectf(t, last.from_state == domain.remote_bridge_state_string(from) && last.to_state == domain.remote_bridge_state_string(to) && last.reason == "test" && last.actor_kind == "user" && last.actor_id == "usr_remote" && last.state_version == rb.state_version, "%v -> %v audit row", from, to)
			} else {
				testing.expectf(t, err.code == .Validation_Failed && rb.state == from, "%v -> %v refused", from, to)
				testing.expectf(t, len(after) == before, "%v -> %v writes nothing", from, to)
				// The SQL guard refuses it too, even past the service.
				_, changed, rerr := iface.remote_bridge_transition(&f.repo, {owner_user_id = OWNER, expected_state = from, expected_version = rb0.state_version, to_state = to, reason = "bypass", actor_kind = .System, now = T0})
				testing.expectf(t, !changed && rerr.code == .Validation_Failed && len(audit(f)) == before, "%v -> %v refused by the SQL guard", from, to)
			}
			sqlite.close(&f.conn)
		}
	}
}

@(test)
test_remote_bridge_stale_version_is_refused :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	f := fixture(t)
	defer sqlite.close(&f.conn)
	rb, _ := get(&f.svc, OWNER)
	_, _ = transition(&f.svc, {owner = OWNER, to = .Sleeping, reason = "enrolled", actor_kind = .Hub, bridge_id = "brg_cloud"})
	_, stale := transition(&f.svc, {owner = OWNER, to = .Starting, reason = "x", actor_kind = .Hub, expected_version = rb.state_version})
	testing.expect_value(t, stale.code, domain.Error_Code.Conflict)
	// A raced compare-and-set at the repository changes nothing and writes no audit row.
	cur, _ := get(&f.svc, OWNER)
	before := len(audit(f))
	_, changed, err := iface.remote_bridge_transition(&f.repo, {owner_user_id = OWNER, expected_state = .Sleeping, expected_version = cur.state_version - 1, to_state = .Starting, reason = "race", actor_kind = .Hub, now = T0})
	testing.expect(t, err.code == .None && !changed && len(audit(f)) == before, "stale CAS is a no-op")
	testing.expect_value(t, cur.bridge_id, "brg_cloud")
	// The bridge id survives later transitions that do not set it.
	next, _ := transition(&f.svc, {owner = OWNER, to = .Starting, reason = "work", actor_kind = .Hub})
	testing.expect_value(t, next.bridge_id, "brg_cloud")
}

// The Odin list and the SQL guard table are the same list.
@(test)
test_remote_bridge_allowed_transitions_match_migration :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	f := fixture(t)
	defer sqlite.close(&f.conn)
	rows, err := iface.remote_bridge_allowed(&f.repo)
	testing.expect_value(t, err.code, domain.Error_Code.None)
	testing.expect_value(t, len(rows), len(ALLOWED_TRANSITIONS))
	for r in rows {
		from, f_ok := domain.remote_bridge_state_from_string(r[0])
		to, t_ok := domain.remote_bridge_state_from_string(r[1])
		testing.expectf(t, f_ok && t_ok && transition_allowed(from, to), "SQL allows %s -> %s; Odin must too", r[0], r[1])
	}
}

// bridges.kind is new and defaults to local for every existing and new row.
@(test)
test_bridges_kind_defaults_to_local :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	f := fixture(t)
	defer sqlite.close(&f.conn)
	testing.expect(t, sqlite.exec(&f.conn, "INSERT INTO bridges (bridge_id, owner_user_id, label, hub_url, status, bridge_token_hash, created_at, updated_at) VALUES ('brg_local', 'usr_remote', 'box', 'https://hub', 'offline', 'h', 't', 't');"), "insert a bridge without a kind")
	stmt: sqlite.sqlite3_stmt
	q :: "SELECT kind FROM bridges WHERE bridge_id = 'brg_local';"
	testing.expect(t, sqlite.sqlite3_prepare_v2(f.conn.db, q, -1, &stmt, nil) == sqlite.SQLITE_OK)
	defer sqlite.sqlite3_finalize(stmt)
	testing.expect(t, sqlite.sqlite3_step(stmt) == sqlite.SQLITE_ROW)
	testing.expect_value(t, sqlite.column_text(stmt, 0), "local")
	testing.expect(t, !sqlite.exec(&f.conn, "UPDATE bridges SET kind = 'cloud' WHERE bridge_id = 'brg_local';"), "an unknown kind is refused")
	testing.expect(t, sqlite.exec(&f.conn, "UPDATE bridges SET kind = 'remote' WHERE bridge_id = 'brg_local';"), "remote is accepted")
}
