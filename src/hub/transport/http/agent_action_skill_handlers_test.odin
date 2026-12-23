package http

// Agent skill reads (plan §3.4, ticket T7): agent.skill.list/show through the
// bridge relay auth, and agents cannot install (REQ-SKILL-9).

import "core:encoding/json"
import "core:strings"
import "core:testing"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import sqlite "odin_test:hub/repository/sqlite"
import skill_service "odin_test:hub/service/skill"

@(private = "file")
aas_no_vault :: proc(ctx: rawptr, user_id: string) -> (domain.Vault_Directory, bool, domain.Domain_Error) {
	return {}, false, {}
}

@(test)
test_agent_action_skill_list_show_and_no_install :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	f := wire_setup(t, "skill_agent")
	defer wire_teardown(f)
	skills_impl: sqlite.Skill_Repo_SQLite
	content_impl: sqlite.Content_Repo_SQLite
	usage_impl: sqlite.Skill_Usage_Repo_SQLite
	skills_repo := sqlite.new_skill_repository(&skills_impl, &f.conn)
	content_repo := sqlite.new_content_repository(&content_impl, &f.conn)
	usage_repo := sqlite.new_skill_usage_repository(&usage_impl, &f.conn)
	vault_repo := iface.Vault_Directory_Repository{get_directory = aas_no_vault}
	svc := skill_service.new_skill_service(&skills_repo, &content_repo, &vault_repo, &f.clock, &f.ids)
	svc.usage = &usage_repo
	owner := contracts.Auth_Context{kind = .Session, user_id = string(f.owner)}
	_, created, create_err := skill_service.create_skill(&svc, owner, skill_service.Skill_Write_Input{slug = "pdf-tools", title = "PDF", body = "Use pdftotext.", has_body = true})
	if !testing.expect(t, created, create_err.message) do return

	handlers := Agent_Action_Handlers{auth = &f.auth_svc, agents = &f.ag_svc, skills = &svc}
	call :: proc(f: ^wire_fixture, h: ^Agent_Action_Handlers, handler: Handler_Proc, path, body: string, authed := true) -> Response {
		req := wire_agent_request(f, "", body)
		req.path = path
		if !authed do req.headers = nil
		return handler(rawptr(h), req)
	}
	list_path :: "/api/v1/agent-actions/skill/list"
	show_path :: "/api/v1/agent-actions/skill/show"

	testing.expect_value(t, call(f, &handlers, agent_action_skill_list_handler, list_path, `{"params":{}}`, authed = false).status, 401)

	// list: the merged catalog; --installed drops catalog skills with no enabled install.
	slugs :: proc(t: ^testing.T, resp: Response) -> map[string]bool {
		testing.expectf(t, resp.status == 200, "%d %s", resp.status, resp.body)
		env: struct { data: []contracts.Skill_Summary `json:"data"` }
		testing.expect(t, json.unmarshal_string(resp.body, &env, allocator = context.temp_allocator) == nil, resp.body)
		out := make(map[string]bool, allocator = context.temp_allocator)
		for r in env.data do out[r.slug] = true
		return out
	}
	all := slugs(t, call(f, &handlers, agent_action_skill_list_handler, list_path, `{"params":{}}`))
	testing.expect(t, all["pdf-tools"] && all["ham-ctl-reference"])
	installed := slugs(t, call(f, &handlers, agent_action_skill_list_handler, list_path, `{"params":{"installed":true}}`))
	testing.expect(t, !installed["pdf-tools"] && installed["ham-ctl-reference"])
	only_user := slugs(t, call(f, &handlers, agent_action_skill_list_handler, list_path, `{"params":{"source":"user"}}`))
	testing.expect(t, only_user["pdf-tools"] && !only_user["ham-ctl-reference"])
	testing.expect_value(t, call(f, &handlers, agent_action_skill_list_handler, list_path, `{"params":{"source":"nope"}}`).status, 400)

	// show: any source; unknown and missing slugs are refused.
	shown := call(f, &handlers, agent_action_skill_show_handler, show_path, `{"params":{"slug":"pdf-tools"}}`)
	testing.expectf(t, shown.status == 200, "%d %s", shown.status, shown.body)
	detail: struct { data: contracts.Skill_Detail `json:"data"` }
	testing.expect(t, json.unmarshal_string(shown.body, &detail, allocator = context.temp_allocator) == nil)
	testing.expect(t, detail.data.slug == "pdf-tools" && detail.data.body == "Use pdftotext." && detail.data.revision == 1 && detail.data.source == "user")
	builtin := call(f, &handlers, agent_action_skill_show_handler, show_path, `{"params":{"slug":"ham-ctl-reference"}}`)
	testing.expect(t, builtin.status == 200 && strings.contains(builtin.body, "ham-ctl command reference"))
	testing.expect_value(t, call(f, &handlers, agent_action_skill_show_handler, show_path, `{"params":{"slug":"no-such-skill"}}`).status, 404)
	testing.expect_value(t, call(f, &handlers, agent_action_skill_show_handler, show_path, `{"params":{}}`).status, 400)

	// Agents cannot install: the owner install route refuses the agent's credentials.
	install := Skills_Handlers{auth = &f.auth_svc, skills = &svc}
	req := wire_agent_request(f, "", `{"slug":"pdf-tools","scope_kind":"global","scope_id":"","enabled":true,"pinned_revision":0}`)
	req.method = "PUT"
	req.path = "/api/v1/skill-installs"
	refused := put_skill_install_handler(rawptr(&install), req)
	testing.expectf(t, refused.status == 401 || refused.status == 403, "%d %s", refused.status, refused.body)
	installs, list_err := iface.skill_install_list(&skills_repo, domain.Skill_Install_Filter{owner_user_id = f.owner})
	testing.expect(t, list_err.code == .None && len(installs) == 0)
}
