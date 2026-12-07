package content

import "core:testing"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import sqlite "odin_test:hub/repository/sqlite"

// REQ-AS-1: agent_id is one optional narrowing field next to project and role.
@(test)
test_memory_scope_targets_accepts_optional_agent :: proc(t: ^testing.T) {
	Case :: struct {
		name:      string,
		input:     contracts.Memory_Scope_Input,
		current:   domain.Project_ID,
		projects:  int,
		templates: int,
	}
	cases := []Case{
		{"explicit project", {project_id = "proj_a", agent_id = "agt_a"}, "", 1, 0},
		{"current project", {agent_id = "agt_a"}, "proj_current", 1, 0},
		{"project with role", {scope = "project", project_id = "proj_a", template_id = "tmpl_reviewer", agent_id = "agt_a"}, "", 1, 1},
		{"global", {scope = "global", agent_id = "agt_a"}, "", 0, 0},
		{"global with role", {scope = "global", template_id = "tmpl_reviewer", agent_id = "agt_a"}, "", 0, 1},
	}
	for c in cases {
		projects, templates, agents, err := memory_scope_targets(c.input, c.current)
		testing.expectf(t, err.code == .None, "%s: %s", c.name, err.message)
		testing.expectf(t, len(projects) == c.projects, "%s: projects %v", c.name, projects)
		testing.expectf(t, len(templates) == c.templates, "%s: templates %v", c.name, templates)
		testing.expectf(t, len(agents) == 1 && agents[0] == "agt_a", "%s: agents %v", c.name, agents)
	}
	_, _, agents, err := memory_scope_targets({scope = "global"})
	testing.expect(t, err.code == .None && len(agents) == 0, "no agent_id means any agent")
	_, _, agents, err = memory_scope_targets({agent_id = "agt_a"})
	testing.expect_value(t, err.code, domain.Error_Code.Validation_Failed)
	testing.expect_value(t, len(agents), 0)
}

// REQ-AS-4 (decided): at most one agent, project and role and no bridge is a
// simplified scope; anything broader stays legacy.
@(test)
test_memory_scope_is_legacy_decision_table :: proc(t: ^testing.T) {
	Case :: struct {
		name:   string,
		memory: domain.Memory,
		legacy: bool,
	}
	cases := []Case{
		{"global", {}, false},
		{"one project", {project_ids = {"proj_a"}}, false},
		{"one agent", {agent_ids = {"agt_a"}}, false},
		{"one of each", {agent_ids = {"agt_a"}, project_ids = {"proj_a"}, template_ids = {"tmpl_a"}}, false},
		{"two agents", {agent_ids = {"agt_a", "agt_b"}}, true},
		{"two projects", {project_ids = {"proj_a", "proj_b"}}, true},
		{"two roles", {template_ids = {"tmpl_a", "tmpl_b"}}, true},
		{"one bridge", {bridge_ids = {"brg_a"}}, true},
		{"agent and bridge", {agent_ids = {"agt_a"}, bridge_ids = {"brg_a"}}, true},
	}
	for c in cases do testing.expectf(t, memory_scope_is_legacy(c.memory) == c.legacy, "%s: want legacy=%v", c.name, c.legacy)
}

memory_scope_seed_agents :: proc(t: ^testing.T, f: ^Memory_Event_Test) -> bool {
	return testing.expect(t, sqlite.exec(&f.db, `
INSERT INTO agents (agent_id, owner_user_id, name, slug, template_id, state, created_at, updated_at)
  VALUES ('agt_mine', 'owner', 'mine', 'mine', 'tmpl_reviewer', 'active', '2026-12-01T00:00:00Z', '2026-12-01T00:00:00Z'),
         ('agt_other', 'owner', 'other', 'other', 'tmpl_reviewer', 'active', '2026-12-01T00:00:00Z', '2026-12-01T00:00:00Z'),
         ('agt_foreign', 'another-owner', 'foreign', 'foreign', 'tmpl_reviewer', 'active', '2026-12-01T00:00:00Z', '2026-12-01T00:00:00Z');`), "seed agents")
}

// REQ-AS-2: the agent must exist and belong to the memory owner, on create,
// on a simplified scope edit and on a migration.
@(test)
test_memory_agent_scope_requires_owned_agent :: proc(t: ^testing.T) { memory_event_case(t, memory_agent_scope_owned) }
memory_agent_scope_owned :: proc(t: ^testing.T, f: ^Memory_Event_Test) {
	if !memory_scope_seed_agents(t, f) do return
	auth := memory_event_auth()
	for agent in ([]string{"agt_missing", "agt_foreign"}) {
		_, _, agents, _ := memory_scope_targets({scope = "global", agent_id = agent})
		_, ok, err := create_memory(&f.svc, auth, {type = .Fact, body = "fixture", agent_ids = agents})
		testing.expectf(t, !ok && err.code == .Not_Found, "%s must be rejected: %v", agent, err.code)
	}
	_, _, agents, _ := memory_scope_targets({scope = "global", agent_id = "agt_mine"})
	m, ok, err := create_memory(&f.svc, auth, {type = .Fact, body = "fixture", agent_ids = agents})
	if !testing.expectf(t, ok, "owned agent: %s", err.message) do return
	testing.expect(t, len(m.agent_ids) == 1 && m.agent_ids[0] == "agt_mine")
	testing.expect(t, !memory_scope_is_legacy(m), "an agent-scoped memory is editable through the simplified scope")

	// A simplified scope edit replaces the agent, and omitting it clears it.
	_, _, agents, _ = memory_scope_targets({scope = "global", agent_id = "agt_foreign"})
	_, ok, err = update_memory(&f.svc, auth, m.memory_id, {agent_ids = agents, has_agent_ids = true, has_project_ids = true, has_template_ids = true, simplified_scope = true})
	testing.expect(t, !ok && err.code == .Not_Found, "edit to a foreign agent is rejected")
	_, _, agents, _ = memory_scope_targets({scope = "global", agent_id = "agt_other"})
	m, ok, err = update_memory(&f.svc, auth, m.memory_id, {agent_ids = agents, has_agent_ids = true, has_project_ids = true, has_template_ids = true, simplified_scope = true})
	if !testing.expectf(t, ok, "edit to another owned agent: %s", err.message) do return
	testing.expect(t, len(m.agent_ids) == 1 && m.agent_ids[0] == "agt_other")
	m, ok, err = update_memory(&f.svc, auth, m.memory_id, {has_agent_ids = true, has_project_ids = true, has_template_ids = true, simplified_scope = true})
	testing.expect(t, ok && len(m.agent_ids) == 0, "scope edit without agent_id clears the agent")
}

// REQ-AS-3: a legacy memory can migrate to global + role + one agent.
@(test)
test_memory_migrate_scope_to_agent :: proc(t: ^testing.T) { memory_event_case(t, memory_migrate_to_agent) }
memory_migrate_to_agent :: proc(t: ^testing.T, f: ^Memory_Event_Test) {
	if !memory_scope_seed_agents(t, f) do return
	auth := memory_event_auth()
	legacy, ok, err := save_memory(&f.svc, {memory_id = "mem_legacy", owner_user_id = "owner", status = "active", type = .Fact, body = "fixture", agent_ids = {"agt_mine", "agt_other"}, bridge_ids = {"brg_old"}, updated_at = "2026-12-01T00:00:00Z"}, auth)
	if !testing.expectf(t, ok, "seed legacy: %s", err.message) do return
	testing.expect(t, memory_scope_is_legacy(legacy))
	_, ok, err = update_memory(&f.svc, auth, legacy.memory_id, {has_agent_ids = true, has_project_ids = true, has_template_ids = true, simplified_scope = true})
	testing.expect(t, !ok && err.code == .Conflict, "a legacy memory needs migration first")
	_, ok, err = migrate_memory_scope(&f.svc, auth, legacy.memory_id, legacy.updated_at, {scope = "global", agent_id = "agt_foreign"})
	testing.expect(t, !ok && err.code == .Not_Found, "migration to a foreign agent is rejected")
	moved, moved_ok, moved_err := migrate_memory_scope(&f.svc, auth, legacy.memory_id, legacy.updated_at, {scope = "global", template_id = "tmpl_reviewer", agent_id = "agt_mine"})
	if !testing.expectf(t, moved_ok, "migrate: %s", moved_err.message) do return
	testing.expect(t, len(moved.agent_ids) == 1 && moved.agent_ids[0] == "agt_mine")
	testing.expect(t, len(moved.bridge_ids) == 0 && len(moved.project_ids) == 0)
	testing.expect(t, len(moved.template_ids) == 1 && moved.template_ids[0] == "tmpl_reviewer")
	testing.expect(t, !memory_scope_is_legacy(moved))
}
