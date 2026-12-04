package sqlite

import "core:testing"
import "odin_test:hub/domain"
import "odin_test:hub/repository/iface"

@(test)
test_bootstrap_memory_budget_round_trips_through_repositories :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	defer free_all(context.temp_allocator)
	conn, ok := tmpl_clone_migrated(t)
	if !testing.expect(t, ok, "migrated template db") do return
	defer close(&conn)
	agent_impl: Agent_Repo_SQLite
	agents := new_agent_repository(&agent_impl, &conn)
	content_impl: Content_Repo_SQLite
	content := new_content_repository(&content_impl, &conn)

	template := domain.Template{
		template_id="tmpl_budget", owner_user_id="owner", name="Team",
		created_at="2026-12-01T00:00:00Z", updated_at="2026-12-01T00:00:00Z",
		memory_budget_bytes=5_000,
	}
	_, saved, e := iface.content_save_template(&content, template)
	if !testing.expect(t, saved, e.message) do return
	agent := domain.Agent{
		agent_id="agt_budget", owner_user_id="owner", name="Budget", slug="budget", template_id=template.template_id,
		created_at=template.created_at, updated_at=template.updated_at, state=.Active,
	}
	_, saved, e = iface.agent_save(&agents, agent)
	if !testing.expect(t, saved, e.message) do return
	got, found, get_err := iface.agent_get(&agents, agent.agent_id)
	testing.expect(t, found, get_err.message)
	testing.expect_value(t, got.memory_budget_bytes, 0)
	for bytes in ([]int{3_000, 0}) {
		agent.memory_budget_bytes = bytes
		_, saved, e = iface.agent_save(&agents, agent)
		testing.expect(t, saved, e.message)
		rows, list_err := iface.agent_list_by_owner(&agents, "owner", 10, "")
		if testing.expect(t, list_err.code == .None && len(rows) == 1, list_err.message) {
			testing.expect_value(t, rows[0].memory_budget_bytes, bytes)
		}
	}
	for bytes in ([]int{5_000, 0}) {
		template.memory_budget_bytes = bytes
		_, saved, e = iface.content_save_template(&content, template)
		testing.expect(t, saved, e.message)
		tmpl, tmpl_found, tmpl_err := iface.content_get_template(&content, template.template_id)
		testing.expect(t, tmpl_found, tmpl_err.message)
		testing.expect_value(t, tmpl.memory_budget_bytes, bytes)
	}
}
