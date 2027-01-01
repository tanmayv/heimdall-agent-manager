package agent

import "core:strings"
import "core:testing"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import sqlite "odin_test:hub/repository/sqlite"

// A project has one coordinator: the coordinator of its home chain. It is named
// by the launch that starts the chain, and stops counting when the chain ends.
@(test)
test_project_coordinator_launch :: proc(t: ^testing.T) {
	start_test_run(t, proc(t: ^testing.T, h: ^Start_Test) {
		impl: sqlite.Project_Repo_SQLite
		projects := sqlite.new_project_repository(&impl, &h.db)
		repos := sqlite.new_delivery_records_repository(&h.db)
		h.service.projects = &projects
		h.service.delivery_repos = &repos
		seed :: proc(t: ^testing.T, projects: ^iface.Project_Repository, id, slug: string) {
			_, saved, serr := iface.project_save(projects, domain.Project{project_id = domain.Project_ID(id), owner_user_id = "owner", name = slug, slug = slug, state = .Active, created_at = START_TEST_NOW, updated_at = START_TEST_NOW})
			testing.expect(t, saved, serr.message)
			_, _, _ = iface.project_save_bridge_path(projects, domain.Project_Bridge_Path{project_id = domain.Project_ID(id), bridge_id = "brg", owner_user_id = "owner", path = "/srv/app"})
		}
		seed(t, &projects, "proj_app", "app")
		seed(t, &projects, "proj_conv", domain.CONVERSATION_PROJECT_SLUG)
		input := Create_Instance_Input{agent_id = "agt", bridge_id = "brg", provider = "codex", model = "gpt-6.1-sol", project_id = "proj_app", project_coordinator = true}

		// Chats without a project have no coordinator, and nothing is saved for a refusal.
		conv := input
		conv.project_id = "proj_conv"
		_, ok, err := create_instance_stopped(&h.service, start_test_auth(), conv)
		testing.expect(t, !ok)
		testing.expect_value(t, err.code, domain.Error_Code.Validation_Failed)
		chains, _ := iface.taskchain_list_chains_by_owner(&h.tr, "owner")
		testing.expect_value(t, len(chains), 0)

		inst, created, cerr := create_instance_stopped(&h.service, start_test_auth(), input)
		if !testing.expect(t, created, cerr.message) do return
		project, _, _ := iface.project_get(&projects, "proj_app")
		testing.expect_value(t, project.coordinator_agent_instance_id, inst.agent_instance_id)
		testing.expect_value(t, project.coordinator_chain_id, inst.chain_id)
		testing.expect(t, instance_coordinates_project(&h.service, inst))
		testing.expect(t, strings.contains(launch_command_json_full(&h.service, "cmd", inst), `","project_coordinator":true,"bootstrap_url":"/api/v1/`))

		// Saving the project (a rename) keeps its coordinator.
		project.name = "App 2"
		_, _, _ = iface.project_save(&projects, project)
		// A second one is refused, and starts no chain.
		_, ok, err = create_instance_stopped(&h.service, start_test_auth(), input)
		testing.expect(t, !ok)
		testing.expect_value(t, err.code, domain.Error_Code.Conflict)
		testing.expect(t, strings.contains(err.details_json, "project_has_coordinator"))
		named, _ := iface.project_set_coordinator(&projects, "proj_app", "owner", "chain_other")
		testing.expect(t, !named, "a live coordinator is never replaced")

		// The home chain ended: the project can start a new coordinator.
		chain, _, _ := iface.taskchain_get_chain(&h.tr, domain.Task_Chain_ID(inst.chain_id))
		chain.status = .Archived
		_, csaved, cserr := iface.taskchain_save_chain(&h.tr, chain); testing.expect(t, csaved, cserr.message)
		project, _, _ = iface.project_get(&projects, "proj_app")
		testing.expect_value(t, project.coordinator_agent_instance_id, "")
		testing.expect_value(t, project.coordinator_chain_id, "")
		testing.expect(t, !instance_coordinates_project(&h.service, inst))
		testing.expect(t, !strings.contains(launch_command_json_full(&h.service, "cmd", inst), "project_coordinator"))
		again := check_project_coordinator_launch(&h.service, "owner", input)
		testing.expect(t, again.code == .None, again.message)
	})
}
