package sqlite

import "core:encoding/json"
import "core:strings"
import "core:testing"
import "odin_test:contracts"
import iface "odin_test:hub/repository/iface"
import taskseal "odin_test:lib/taskseal"
import vault "odin_test:lib/vault"

@(test)
test_task_prose_reseal_owner_isolation_cas_and_idempotence :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	conn, opened := tmpl_clone_migrated(t)
	if !opened do return
	defer close(&conn)
	impl: Taskchain_Repo_SQLite
	repo := new_taskchain_repository(&impl, &conn)
	testing.expect(t, exec(&conn, `INSERT INTO task_chains (chain_id,owner_user_id,title,created_at,updated_at) VALUES ('chain_prose','owner','test','',''),('chain_other','other','test','','');`))
	testing.expect(t, exec(&conn, `INSERT INTO tasks (task_id,chain_id,owner_user_id,title,brief_json,created_at,updated_at) VALUES
		('task_prose','chain_prose','owner','test','{"goal":"legacy goal","acceptance":["legacy item"],"assignee":"agt_keep"}','',''),
		('task_generated','chain_prose','owner','test','{"goal":"system goal"}','',''),
		('task_other','chain_other','other','test','{"goal":"other user goal"}','','');`))
	testing.expect(t, exec(&conn, `UPDATE tasks SET generated_by_json='{"kind":"attention_recommendation"}' WHERE task_id='task_generated';`))
	testing.expect(t, exec(&conn, `INSERT INTO task_attempt_facets (task_id,attempt_no,chain_id,owner_user_id,kind,body_json,writer,written_at) VALUES
		('task_prose',1,'chain_prose','owner','handoff','{"summary":"legacy wrapup","dead_ends":["legacy pitfall"],"meta":"keep"}','agent','');`))
	testing.expect(t, exec(&conn, `UPDATE task_chains SET defaults_json='{"proposal":{"tasks":[{"title":"pending","brief":{"goal":"legacy proposal goal","assignee":"agt_keep"}}]}}' WHERE chain_id='chain_prose';`))
	testing.expect(t, exec(&conn, `INSERT INTO task_events (task_id,chain_id,owner_user_id,ts_ms,actor_kind,kind,payload_json) VALUES
		('task_prose','chain_prose','owner',1,'agent','submitted','{"attempt_no":1,"requirements":{"goal":"legacy snapshot","acceptance":null}}');`))
	key: [32]byte
	key[0] = 9
	kr, key_ok := vault.keyring_from_single_key("owner", vault.Vault_Id{1,2,3,4,5,6,7,8}, 1, key[:])
	defer vault.keyring_wipe(&kr)
	if !testing.expect(t, key_ok) do return

	for kind in ([]taskseal.Kind{.Brief,.Handoff,.Proposal,.Task_Event}) {
		rows, cursor, err := task_prose_page(&conn, "owner", kind, 0)
		if !testing.expect(t, err.code == .None && len(rows) == 1, "exactly one owner-authored row per kind") do return
		empty, _, _ := task_prose_page(&conn, "owner", kind, cursor)
		testing.expect_value(t, len(empty), 0)
		row := rows[0]
		testing.expect(t, strings.contains(row.fields,"legacy") && !strings.contains(row.fields,"keep"))
		projection, ok := taskseal.object(row.fields)
		if !testing.expect(t, ok) do return
		n, sealed := taskseal.transform(&projection, kind, &kr)
		if !testing.expectf(t, sealed && n > 0, "%v: %s (sealed=%v count=%d)", kind, row.fields, sealed, n) do return
		wire, enc_err := json.marshal(projection, allocator=context.temp_allocator)
		testing.expect(t, enc_err == nil && !strings.contains(string(wire),"legacy"))
		patch := contracts.Task_Prose_Patch{row.row,row.version,string(wire)}
		other, cross_err := task_prose_apply(&conn, "other", kind, patch)
		testing.expect(t, !other && cross_err.code == .None)
		plain, plain_err := task_prose_apply(&conn, "owner", kind, {row.row,row.version,row.fields})
		testing.expect(t, !plain && plain_err.code == .Validation_Failed)
		changed, write_err := task_prose_apply(&conn, "owner", kind, patch)
		testing.expect(t, changed && write_err.code == .None, write_err.message)
		repeat, replay_err := task_prose_apply(&conn, "owner", kind, patch)
		testing.expect(t, !repeat && replay_err.code == .None)
		fresh, _, _ := task_prose_page(&conn, "owner", kind, 0)
		if !testing.expect(t, len(fresh) == 1) do return
		now, _ := taskseal.object(fresh[0].fields)
		n, sealed = taskseal.transform(&now, kind, &kr)
		testing.expect(t, sealed && n == 0, "rerun finds no eligible fields")
	}
	task, exists, _ := iface.taskchain_get_task(&repo, "task_prose")
	testing.expect(t, exists && strings.contains(task.brief_json,"agt_keep") && !strings.contains(task.brief_json, "legacy"))
	generated, exists_generated, _ := iface.taskchain_get_task(&repo, "task_generated")
	testing.expect(t, exists_generated && strings.contains(generated.brief_json,"system goal"))
	other, exists_other, _ := iface.taskchain_get_task(&repo, "task_other")
	testing.expect(t, exists_other && strings.contains(other.brief_json,"other user goal"))
}
