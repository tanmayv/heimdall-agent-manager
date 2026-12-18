package project

import "core:strings"
import "core:testing"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import platform "odin_test:hub/platform"

@(private = "file")
Mode_Repo :: struct { row: domain.Project }

@(private = "file")
mode_get :: proc(ctx: rawptr, id: domain.Project_ID) -> (domain.Project, bool, domain.Domain_Error) {
	repo := cast(^Mode_Repo)ctx
	if repo.row.project_id != id do return {}, false, domain.domain_error(.Not_Found, "project not found")
	return repo.row, true, {}
}

@(private = "file")
mode_update :: proc(ctx: rawptr, p: domain.Project) -> (domain.Project, bool, domain.Domain_Error) {
	repo := cast(^Mode_Repo)ctx
	repo.row = p
	return p, true, {}
}

// REQ-SBX-1: only the user's own session sets a project's execution mode.
@(test)
test_project_execution_mode_user_only :: proc(t: ^testing.T) {
	repo := Mode_Repo{row = domain.Project{project_id = "proj_mode", owner_user_id = "usr_mode", name = "p", execution_mode = "host"}}
	projects := iface.Project_Repository{ctx = rawptr(&repo), get = mode_get, update = mode_update}
	clock := platform.real_clock()
	service := Project_Service{projects = &projects, clock = &clock}

	agent_auth := contracts.Auth_Context{kind = .Instance_Token, user_id = "usr_mode", agent_instance_id = "inst_x"}
	_, aok, aerr := update(&service, agent_auth, "proj_mode", Update_Project_Input{execution_mode = "sandbox", has_execution_mode = true})
	testing.expect(t, !aok && aerr.code == .Forbidden && strings.contains(aerr.details_json, `"code":"user_only"`), "an agent cannot change the project's execution mode")
	testing.expect_value(t, repo.row.execution_mode, "host")

	connector := contracts.Auth_Context{kind = .Internal_User, user_id = "usr_mode", mcp_grant_id = "grant_x"}
	_, cok, _ := update(&service, connector, "proj_mode", Update_Project_Input{execution_mode = "sandbox", has_execution_mode = true})
	testing.expect(t, !cok, "an AI connector cannot change it")

	user := contracts.Auth_Context{kind = .Session, user_id = "usr_mode"}
	_, eok, eerr := update(&service, user, "proj_mode", Update_Project_Input{execution_mode = "", has_execution_mode = true})
	testing.expect(t, !eok && eerr.code == .Validation_Failed, "a project has no inherit value")

	p, ok, err := update(&service, user, "proj_mode", Update_Project_Input{execution_mode = "sandbox", has_execution_mode = true})
	testing.expectf(t, ok, "user sets sandbox: %s", err.message)
	testing.expect_value(t, p.execution_mode, "sandbox")

	// An unrelated edit keeps the mode.
	q, qok, _ := update(&service, user, "proj_mode", Update_Project_Input{description = "d"})
	testing.expect(t, qok && q.execution_mode == "sandbox", "other edits keep the mode")
}
