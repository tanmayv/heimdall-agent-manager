package http

import "core:fmt"
import "core:strings"
import "core:testing"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"

// REQ-SBX-1 at the HTTP layer: execution_mode on PATCH /task-chains/{id} and on
// the project update is accepted only from the user's own session.
@(test)
test_execution_mode_patch_routes_user_only :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	f := cap_setup(t); defer cap_destroy(f)

	// Project route.
	id := cap_project(t, f)
	ppath := fmt.tprintf("/api/v1/projects/%s", id)
	agent_resp := update_project_handler(&f.ph, cap_req(f, "PATCH", ppath, `{"execution_mode":"host"}`))
	cap_status(t, agent_resp, 403)
	testing.expect(t, strings.contains(agent_resp.body, "user_only"), "agent refused with user_only")
	user_resp := update_project_handler(&f.ph, cap_req(f, "PATCH", ppath, `{"execution_mode":"sandbox"}`, user = true))
	cap_status(t, user_resp, 200)
	testing.expect(t, strings.contains(user_resp.body, `"execution_mode":"sandbox"`), "response carries the mode")
	p, _, _ := iface.project_get(&f.project_repo, domain.Project_ID(id))
	testing.expect_value(t, p.execution_mode, "sandbox")

	// Chain route.
	cpath := fmt.tprintf("/api/v1/task-chains/%s", f.wire.chain_id)
	c_agent := patch_task_chain_handler(&f.wire.th, cap_req(f, "PATCH", cpath, `{"execution_mode":"sandbox"}`))
	cap_status(t, c_agent, 403)
	testing.expect(t, strings.contains(c_agent.body, "user_only"), "agent refused with user_only")
	c_user := patch_task_chain_handler(&f.wire.th, cap_req(f, "PATCH", cpath, `{"execution_mode":"sandbox"}`, user = true))
	cap_status(t, c_user, 200)
	testing.expect(t, strings.contains(c_user.body, `"execution_mode":"sandbox"`), "response carries the mode")
}
