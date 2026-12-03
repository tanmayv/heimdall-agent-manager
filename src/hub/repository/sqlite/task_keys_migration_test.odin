package sqlite

import "core:testing"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"

// An upgrade keeps legacy references intact. A key is unique per chain, not
// globally, and normal task edits must preserve it.
@(test)
test_task_keys_upgrade_and_isolation :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	conn, open_ok, _ := open(":memory:")
	if !testing.expect(t, open_ok) do return
	defer close(&conn)
	migrated, err := run_migrations(&conn, stop_before = "304_task_keys.sql")
	if !testing.expect(t, migrated, err.message) do return
	seed :: `
INSERT INTO users(user_id,name,display_name,status,created_at,updated_at) VALUES
 ('key_u1','One','One','active','t','t'), ('key_u2','Two','Two','active','t','t');
INSERT INTO task_chains(chain_id,owner_user_id,title,created_at,updated_at) VALUES
 ('key_c1','key_u1','One','t','t'), ('key_c2','key_u2','Two','t','t'), ('key_c3','key_u1','Three','t','t');
INSERT INTO tasks(task_id,chain_id,owner_user_id,title,publish_state,state,kind,created_at,updated_at) VALUES
 ('legacy','key_c1','key_u1','Legacy','published','backlog','task','t','t'),
 ('task_old','key_c1','key_u1','Generated','published','backlog','task','t','t'),
 ('taskXliteral','key_c1','key_u1','Literal prefix','published','backlog','task','t','t');
`
	if !testing.expect(t, exec(&conn, seed), "seed pre-upgrade rows") do return
	migrated, err = run_migrations(&conn)
	if !testing.expect(t, migrated, err.message) do return

	impl: Taskchain_Repo_SQLite
	repo := new_taskchain_repository(&impl, &conn)
	legacy, found, _ := iface.taskchain_get_task(&repo, "legacy")
	testing.expect(t, found && legacy.task_id == "legacy" && legacy.task_key == "legacy", "old references still use the unchanged ID")
	generated, generated_ok, _ := iface.taskchain_get_task(&repo, "task_old")
	testing.expect(t, generated_ok && generated.task_key == "", "Hub IDs do not become keys")
	literal, literal_ok, _ := iface.taskchain_get_task(&repo, "taskXliteral")
	testing.expect(t, literal_ok && literal.task_key == "taskXliteral", "the underscore in task_ is literal")

	// A pre-existing key competes only with keys in its own chain.
	duplicate := domain.Task{task_id = "task_new_1", task_key = "legacy", chain_id = "key_c1", owner_user_id = "key_u1", title = "New"}
	_, dup_ok, dup_err := iface.taskchain_insert_task(&repo, duplicate)
	testing.expect(t, !dup_ok && dup_err.code == .Conflict)
	other_owner := domain.Task{task_id = "task_new_2", task_key = "legacy", chain_id = "key_c2", owner_user_id = "key_u2", title = "Other owner"}
	_, other_ok, _ := iface.taskchain_insert_task(&repo, other_owner)
	testing.expect(t, other_ok)
	same_owner := domain.Task{task_id = "task_new_3", task_key = "legacy", chain_id = "key_c3", owner_user_id = "key_u1", title = "Other chain"}
	_, same_ok, _ := iface.taskchain_insert_task(&repo, same_owner)
	testing.expect(t, same_ok)


	// A generator collision at the insert boundary must not become an update,
	// no matter which chain or owner already holds the generated ID.
	for candidate in ([2]domain.Task{other_owner, same_owner}) {
		colliding := candidate
		colliding.task_id = generated.task_id
		colliding.task_key = "unrelated"
		_, inserted, insert_err := iface.taskchain_insert_task(&repo, colliding)
		testing.expect(t, !inserted && insert_err.code == .Conflict)
	}
	unchanged, unchanged_ok, _ := iface.taskchain_get_task(&repo, generated.task_id)
	testing.expect(t, unchanged_ok && unchanged.chain_id == "key_c1" && unchanged.owner_user_id == "key_u1" && unchanged.title == "Generated" && unchanged.task_key == "")

	legacy.title = "Renamed"
	_, updated, _ := iface.taskchain_save_task(&repo, legacy)
	after, after_ok, _ := iface.taskchain_get_task(&repo, legacy.task_id)
	testing.expect(t, updated && after_ok && after.title == "Renamed" && after.task_key == "legacy")
}
