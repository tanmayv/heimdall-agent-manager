package agent

import "core:testing"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import sqlite "odin_test:hub/repository/sqlite"

// The built-in Conversation project ("without a project" in the UI) has no
// folder and no repository by design. A brand-new account's first message from
// a freshly enrolled bridge launches there and must not be refused for it.
@(test)
test_conversation_project_launches_without_folder_or_repo :: proc(t: ^testing.T) {
	conn, opened, _ := sqlite.open(":memory:")
	defer sqlite.close(&conn)
	if !testing.expect(t, opened) do return
	migrated, merr := sqlite.run_migrations(&conn)
	if !testing.expect(t, migrated, merr.message) do return
	impl: sqlite.Project_Repo_SQLite
	projects := sqlite.new_project_repository(&impl, &conn)
	repos := sqlite.new_delivery_records_repository(&conn)
	service := Agent_Service{projects = &projects, delivery_repos = &repos}
	now := "2026-12-16T00:00:00Z"
	_, saved, serr := iface.project_save(&projects, domain.Project{project_id = "proj_conv", owner_user_id = "alice", name = "Conversation", slug = domain.CONVERSATION_PROJECT_SLUG, state = .Active, created_at = now, updated_at = now})
	if !testing.expect(t, saved, serr.message) do return

	path, ok, err := resolve_project_path_for_launch(&service, "alice", "proj_conv", "brg_new")
	testing.expect(t, ok, err.message)
	testing.expect_value(t, path, "")

	// A per-Bridge folder set on the Conversation project still wins.
	_, _, _ = iface.project_save_bridge_path(&projects, domain.Project_Bridge_Path{project_id = "proj_conv", bridge_id = "brg_new", owner_user_id = "alice", path = "/srv/chat"})
	folder, fok, ferr := resolve_project_path_for_launch(&service, "alice", "proj_conv", "brg_new")
	testing.expect(t, fok, ferr.message)
	testing.expect_value(t, folder, "/srv/chat")
}

// A launch its project cannot host (here: archived) is refused before the chain row (and the
// title counter) exist: a failed first message leaves no orphan chain.
@(test)
test_refused_project_launch_leaves_no_chain :: proc(t: ^testing.T) {
	start_test_run(t, proc(t: ^testing.T, h: ^Start_Test) {
		impl: sqlite.Project_Repo_SQLite
		projects := sqlite.new_project_repository(&impl, &h.db)
		repos := sqlite.new_delivery_records_repository(&h.db)
		h.service.projects = &projects
		h.service.delivery_repos = &repos
		_, saved, serr := iface.project_save(&projects, domain.Project{project_id = "proj_empty", owner_user_id = "owner", name = "Empty", slug = "empty", state = .Archived, created_at = START_TEST_NOW, updated_at = START_TEST_NOW})
		if !testing.expect(t, saved, serr.message) do return

		_, ok, err := create_instance_stopped(&h.service, start_test_auth(), {agent_id = "agt", bridge_id = "brg", provider = "codex", model = "gpt-6.1-sol", project_id = "proj_empty"})
		testing.expect(t, !ok)
		testing.expect_value(t, err.code, domain.Error_Code.Conflict)
		chains, lerr := iface.taskchain_list_chains_by_owner(&h.tr, "owner")
		testing.expect_value(t, lerr.code, domain.Error_Code.None)
		testing.expect_value(t, len(chains), 0)

		// A project with only a name launches its coordinator, with no folder.
		_, nsaved, nerr := iface.project_save(&projects, domain.Project{project_id = "proj_name", owner_user_id = "owner", name = "Name only", slug = "name-only", state = .Active, created_at = START_TEST_NOW, updated_at = START_TEST_NOW})
		if !testing.expect(t, nsaved, nerr.message) do return
		lead, lok, lerr2 := create_instance_stopped(&h.service, start_test_auth(), {agent_id = "agt", bridge_id = "brg", provider = "codex", model = "gpt-6.1-sol", project_id = "proj_name", project_coordinator = true})
		testing.expect(t, lok, lerr2.message)
		testing.expect_value(t, lead.project_path, "")
		named, _, _ := iface.project_get(&projects, "proj_name")
		testing.expect_value(t, named.coordinator_agent_instance_id, lead.agent_instance_id)

		// The Conversation project launches on the same bridge with no folder.
		_, csaved, cerr := iface.project_save(&projects, domain.Project{project_id = "proj_conv", owner_user_id = "owner", name = "Conversation", slug = domain.CONVERSATION_PROJECT_SLUG, state = .Active, created_at = START_TEST_NOW, updated_at = START_TEST_NOW})
		if !testing.expect(t, csaved, cerr.message) do return
		inst, cok, ierr := create_instance_stopped(&h.service, start_test_auth(), {agent_id = "agt", bridge_id = "brg", provider = "codex", model = "gpt-6.1-sol", project_id = "proj_conv"})
		testing.expect(t, cok, ierr.message)
		testing.expect_value(t, inst.project_path, "")
		testing.expect(t, inst.chain_id != "")
	})
}
