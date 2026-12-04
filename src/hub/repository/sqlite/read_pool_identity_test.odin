package sqlite

import "core:sync"
import "core:testing"
import "core:thread"
import domain "odin_test:hub/domain"

identity_pool_fixture :: proc(f: ^Pool_Fixture, identity_conn: ^Conn, t: ^testing.T) -> bool {
	if !pool_fixture_init(f, t, 1) do return false
	if !testing.expect(t, exec(&f.main, `CREATE TABLE users(user_id TEXT PRIMARY KEY, name TEXT, display_name TEXT, email TEXT, status TEXT, created_at TEXT, updated_at TEXT);
		CREATE TABLE user_external_identities(issuer TEXT, subject TEXT, user_id TEXT UNIQUE, created_at TEXT, PRIMARY KEY(issuer,subject));`)) {
		return false
	}
	conn, ok, err := open(f.path)
	if !testing.expect(t, ok, err.message) do return false
	identity_conn^ = conn
	return true
}

@(test)
test_read_pool_first_identity_login_does_not_escalate_under_mutex :: proc(t: ^testing.T) {
	f: Pool_Fixture
	defer pool_fixture_destroy(&f)
	identity_conn: Conn
	defer close(&identity_conn)
	if !identity_pool_fixture(&f, &identity_conn, t) do return
	impl := User_Repo_SQLite{conn = &f.main, identity_conn = &identity_conn}
	sqlite_escalation_test_site = {}
	_, ok, err := user_resolve_external_sqlite(&impl, "issuer", "alice-sub", "alice", "Alice", "", "now", true, false)
	testing.expect(t, ok && err.code == .None)
	site := sqlite_escalation_test_site
	testing.expectf(t, site.file_path == "", "first login escalated after acquiring identity_mutex at %s:%d", site.file_path, site.line)
}

@(test)
test_read_pool_two_first_identity_logins_complete :: proc(t: ^testing.T) {
	f: Pool_Fixture
	defer pool_fixture_destroy(&f)
	identity_conn: Conn
	defer close(&identity_conn)
	if !identity_pool_fixture(&f, &identity_conn, t) do return
	impl := User_Repo_SQLite{conn = &f.main, identity_conn = &identity_conn}
	start, ready: sync.Sema
	Job :: struct {
		repo: ^User_Repo_SQLite,
		start, ready: ^sync.Sema,
		subject, username: string,
		ok: bool,
	}
	jobs := [2]Job{
		{repo = &impl, start = &start, ready = &ready, subject = "alice-sub", username = "alice"},
		{repo = &impl, start = &start, ready = &ready, subject = "bob-sub", username = "bob"},
	}
	workers: [2]^thread.Thread
	for &job, i in jobs {
		workers[i] = thread.create_and_start_with_poly_data(&job, proc(j: ^Job) {
			sync.sema_post(j.ready)
			sync.sema_wait(j.start)
			user, ok, err := user_resolve_external_sqlite(j.repo, "issuer", j.subject, j.username, j.username, "", "now", true, false)
			j.ok = ok && err.code == .None && user.user_id == domain.User_ID(j.username)
		})
	}
	for _ in jobs do sync.sema_wait(&ready)
	for _ in jobs do sync.sema_post(&start)
	for worker in workers {
		thread.join(worker)
		thread.destroy(worker)
	}
	for job in jobs do testing.expectf(t, job.ok, "first login for %s did not complete", job.username)
	n, ok := pool_test_query(f.main.db, "SELECT count(*) FROM user_external_identities;")
	testing.expect(t, ok && n == 2, "both identity links must commit")
}
