package skill

// Installs and the effective-set resolver (plan §2.4, ticket T2b).

import "core:testing"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import platform "odin_test:hub/platform"
import iface "odin_test:hub/repository/iface"
import sqlite "odin_test:hub/repository/sqlite"

// ── Pure resolver ───────────────────────────────────────────────────────────

@(private = "file")
cand :: proc(skill, scope_kind: string, enabled: bool, revision: i64 = 1) -> domain.Skill_Install_Candidate {
	return domain.Skill_Install_Candidate{
		install = domain.Skill_Install{
			install_id = "ski_" + "x", skill_id = skill, slug = skill, scope_kind = scope_kind,
			scope_id = "" if scope_kind == "global" else "id", enabled = enabled,
		},
		source = "user", current_revision = 3, revision = revision, blob_hash = "sha256:h",
	}
}

@(test)
test_resolve_installs_most_specific_scope_decides :: proc(t: ^testing.T) {
	Case :: struct {
		name:          string,
		candidates:    []domain.Skill_Install_Candidate,
		want_scope:    string,
		want_delivers: bool,
	}
	cases := []Case{
		{"global only", {cand("s", "global", true)}, "global", true},
		{"project only", {cand("s", "project", true)}, "project", true},
		{"template only", {cand("s", "template", true)}, "template", true},
		{"agent only", {cand("s", "agent", true)}, "agent", true},
		{"disabled global alone excludes", {cand("s", "global", false)}, "global", false},
		{"project beats global (exclusion)", {cand("s", "global", true), cand("s", "project", false)}, "project", false},
		{"template beats project", {cand("s", "project", false), cand("s", "template", true)}, "template", true},
		{"template exclusion beats global", {cand("s", "template", false), cand("s", "global", true)}, "template", false},
		{"agent beats template", {cand("s", "template", false), cand("s", "agent", true)}, "agent", true},
		{"agent exclusion beats all", {cand("s", "agent", false), cand("s", "global", true), cand("s", "project", true), cand("s", "template", true)}, "agent", false},
		{"order does not matter", {cand("s", "agent", true), cand("s", "global", false), cand("s", "template", false), cand("s", "project", false)}, "agent", true},
	}
	for c in cases {
		got := resolve_installs(c.candidates, context.temp_allocator)
		if !testing.expectf(t, len(got) == 1, "%s: want 1 entry, got %d", c.name, len(got)) do continue
		testing.expectf(t, got[0].install.scope_kind == c.want_scope, "%s: decided by %s, want %s", c.name, got[0].install.scope_kind, c.want_scope)
		testing.expectf(t, got[0].delivered == c.want_delivers, "%s: delivered=%v, want %v", c.name, got[0].delivered, c.want_delivers)
	}
}

@(test)
test_resolve_installs_pins_and_sorting :: proc(t: ^testing.T) {
	// The winner's revision is delivered: a pinned agent install overrides a
	// global install that follows the current revision.
	got := resolve_installs({cand("zeta", "global", true, 3), cand("alpha", "global", true, 3), cand("alpha", "agent", true, 2)}, context.temp_allocator)
	if !testing.expect_value(t, len(got), 2) do return
	testing.expect_value(t, got[0].slug, "alpha")
	testing.expect_value(t, got[0].revision, i64(2))
	testing.expect_value(t, got[0].install.scope_kind, "agent")
	testing.expect_value(t, got[1].slug, "zeta")
	testing.expect_value(t, got[1].revision, i64(3))
	testing.expect_value(t, len(resolve_installs(nil, context.temp_allocator)), 0)
}

// ── Through the repository ─────────────────────────────────────────────────

@(private = "file")
Install_Fixture :: struct {
	conn:          sqlite.Conn,
	skills_impl:   sqlite.Skill_Repo_SQLite,
	skills:        iface.Skill_Repository,
	content_impl:  sqlite.Content_Repo_SQLite,
	content:       iface.Content_Repository,
	agents_impl:   sqlite.Agent_Repo_SQLite,
	agents:        iface.Agent_Repository,
	projects_impl: sqlite.Project_Repo_SQLite,
	projects:      iface.Project_Repository,
	clock:         platform.Clock,
	ids:           platform.ID_Generator,
	svc:           Skill_Service,
}

INST_OWNER :: "owner_installs"
INST_OTHER :: "owner_other"

@(private = "file")
install_setup :: proc(t: ^testing.T) -> ^Install_Fixture {
	f := new(Install_Fixture)
	conn, open_ok, _ := sqlite.open(":memory:")
	testing.expect(t, open_ok, "sqlite open")
	f.conn = conn
	mig_ok, _ := sqlite.run_migrations(&f.conn)
	testing.expect(t, mig_ok, "migrations")
	f.skills = sqlite.new_skill_repository(&f.skills_impl, &f.conn)
	f.content = sqlite.new_content_repository(&f.content_impl, &f.conn)
	f.agents = sqlite.new_agent_repository(&f.agents_impl, &f.conn)
	f.projects = sqlite.new_project_repository(&f.projects_impl, &f.conn)
	f.clock = platform.real_clock()
	f.ids = platform.real_id_generator()
	// nil vault directory: sealing enforced; tests send sealed text.
	f.svc = new_skill_service(&f.skills, &f.content, nil, &f.clock, &f.ids)
	f.svc.agents = &f.agents
	f.svc.projects = &f.projects

	agents := [?]domain.Agent{
		{agent_id = "agt_dev", owner_user_id = INST_OWNER, name = "Dev", slug = "dev", template_id = domain.TEMPLATE_WORKER_ID, state = .Active},
		{agent_id = "agt_rev", owner_user_id = INST_OWNER, name = "Rev", slug = "rev", template_id = domain.TEMPLATE_REVIEWER_ID, state = .Active},
		{agent_id = "agt_foreign", owner_user_id = INST_OTHER, name = "Foreign", slug = "foreign", template_id = domain.TEMPLATE_WORKER_ID, state = .Active},
	}
	for a in agents {
		_, ok, err := iface.agent_save(&f.agents, a)
		testing.expectf(t, ok, "agent save %s: %v", a.agent_id, err)
	}
	projects := [?]domain.Project{
		{project_id = "proj_a", owner_user_id = INST_OWNER, name = "A", slug = "a"},
		{project_id = "proj_b", owner_user_id = INST_OWNER, name = "B", slug = "b"},
		{project_id = "proj_foreign", owner_user_id = INST_OTHER, name = "F", slug = "f"},
	}
	for p in projects {
		_, ok, err := iface.project_save(&f.projects, p)
		testing.expectf(t, ok, "project save %s: %v", p.project_id, err)
	}
	_, tpl_ok, tpl_err := iface.content_save_template(&f.content, domain.Template{template_id = "tpl_foreign", owner_user_id = INST_OTHER, name = "Foreign"})
	testing.expectf(t, tpl_ok, "template save: %v", tpl_err)
	return f
}

@(private = "file")
install_teardown :: proc(f: ^Install_Fixture) {
	sqlite.close(&f.conn)
	free(f)
}

@(private = "file")
owner_auth :: proc(id: string = INST_OWNER) -> contracts.Auth_Context {
	return contracts.Auth_Context{kind = .Session, user_id = id}
}

@(private = "file")
make_skill :: proc(t: ^testing.T, f: ^Install_Fixture, slug: string) {
	_, ok, err := create_skill(&f.svc, owner_auth(), Skill_Write_Input{slug = slug, body = sealed("# " + "b"), has_body = true})
	testing.expectf(t, ok, "create %s: %v", slug, err)
}

@(private = "file")
put :: proc(t: ^testing.T, f: ^Install_Fixture, slug, scope_kind, scope_id: string, enabled: bool, pin: i64 = 0, loc := #caller_location) -> contracts.Skill_Install {
	inst, _, err := put_skill_install(&f.svc, owner_auth(), Skill_Install_Input{
		slug = slug, scope_kind = scope_kind, scope_id = scope_id, enabled = enabled, has_enabled = true, pinned_revision = pin,
	})
	testing.expectf(t, err.code == .None, "put %s %s/%s: %v", slug, scope_kind, scope_id, err, loc = loc)
	return inst
}

@(private = "file")
effective_of :: proc(t: ^testing.T, f: ^Install_Fixture, agent_id, project_id: string) -> map[string]contracts.Skill_Effective_Entry {
	eff, err := get_skill_effective(&f.svc, owner_auth(), agent_id, project_id)
	testing.expectf(t, err.code == .None, "effective %s/%s: %v", agent_id, project_id, err)
	out := make(map[string]contracts.Skill_Effective_Entry, context.temp_allocator)
	for e in eff.skills do if e.source != contracts.SKILL_SOURCE_WIRE[.Builtin] do out[e.slug] = e
	return out
}

@(test)
test_effective_set_resolves_four_scopes_archive_and_pins :: proc(t: ^testing.T) {
	f := install_setup(t)
	defer install_teardown(f)
	for slug in ([]string{"everywhere", "proj-only", "not-reviewers", "dev-only", "pinned", "archived-one"}) do make_skill(t, f, slug)

	put(t, f, "everywhere", "global", "", true)
	put(t, f, "proj-only", "project", "proj_a", true)
	put(t, f, "not-reviewers", "global", "", true)
	put(t, f, "not-reviewers", "template", domain.TEMPLATE_REVIEWER_ID, false) // exclusion
	put(t, f, "dev-only", "agent", "agt_dev", true)
	put(t, f, "archived-one", "global", "", true)

	// "pinned": revision 2 exists, global follows current (3), dev pins 2.
	for i in 0 ..< 2 {
		d, _, _ := get_skill(&f.svc, owner_auth(), "pinned")
		_, ok, err := update_skill(&f.svc, owner_auth(), "pinned", Skill_Write_Input{body = sealed("# two" if i == 0 else "# three"), has_body = true, expected_revision = d.current_revision, has_expected_revision = true})
		testing.expectf(t, ok, "revise pinned: %v", err)
	}
	put(t, f, "pinned", "global", "", true)
	put(t, f, "pinned", "agent", "agt_dev", true, 2)
	_, archived, arch_err := archive_skill(&f.svc, owner_auth(), "archived-one")
	testing.expectf(t, archived, "archive: %v", arch_err)

	// Dev (worker template) in project A.
	dev := effective_of(t, f, "agt_dev", "proj_a")
	testing.expect(t, dev["everywhere"].delivered && dev["everywhere"].install.scope_kind == "global", "global reaches dev")
	testing.expect(t, dev["proj-only"].delivered && dev["proj-only"].install.scope_kind == "project", "project install reaches dev in proj_a")
	testing.expect(t, dev["not-reviewers"].delivered, "the reviewer exclusion does not apply to a worker")
	testing.expect(t, dev["dev-only"].delivered && dev["dev-only"].install.scope_kind == "agent", "agent install reaches dev")
	testing.expect_value(t, dev["pinned"].revision, i64(2))
	testing.expect(t, dev["pinned"].blob_hash != "" && dev["pinned"].install.scope_kind == "agent", "pinned entry carries the pinned revision's hash")
	_, has_archived := dev["archived-one"]
	testing.expect(t, !has_archived, "an archived skill never resolves")

	// Reviewer in project B: no project install, excluded by template.
	rev := effective_of(t, f, "agt_rev", "proj_b")
	_, has_proj := rev["proj-only"]
	testing.expect(t, !has_proj, "a project install does not reach another project")
	testing.expect(t, !rev["not-reviewers"].delivered && rev["not-reviewers"].install.scope_kind == "template", "a disabled template install excludes")
	_, has_dev_only := rev["dev-only"]
	testing.expect(t, !has_dev_only, "an agent install reaches only that agent")
	testing.expect_value(t, rev["pinned"].revision, i64(3)) // follows current
	testing.expect(t, rev["pinned"].blob_hash != dev["pinned"].blob_hash, "different revisions have different hashes")

	// Without a project only global/template/agent installs apply.
	none := effective_of(t, f, "agt_dev", "")
	_, has_proj = none["proj-only"]
	testing.expect(t, !has_proj, "no project, no project install")

	// Restore brings the archived skill back; built-ins always lead the list.
	_, _, _ = restore_skill(&f.svc, owner_auth(), "archived-one")
	testing.expect(t, effective_of(t, f, "agt_dev", "")["archived-one"].delivered, "restored skill resolves again")
	eff, _ := get_skill_effective(&f.svc, owner_auth(), "agt_dev", "")
	testing.expect_value(t, eff.template_id, domain.TEMPLATE_WORKER_ID)
	testing.expect(t, len(eff.skills) > len(contracts.AGENT_SCAFFOLD_SKILLS) && eff.skills[0].source == contracts.SKILL_SOURCE_WIRE[.Builtin] && eff.skills[0].delivered, "built-ins are always delivered")
}

@(test)
test_skill_install_upsert_delete_and_validation :: proc(t: ^testing.T) {
	f := install_setup(t)
	defer install_teardown(f)
	make_skill(t, f, "tool")

	first, created, err := put_skill_install(&f.svc, owner_auth(), Skill_Install_Input{slug = "tool", scope_kind = "project", scope_id = "proj_a"})
	testing.expectf(t, created && err.code == .None, "first put creates: %v", err)
	testing.expect(t, first.enabled, "enabled defaults to true")
	again, created_again, _ := put_skill_install(&f.svc, owner_auth(), Skill_Install_Input{slug = "tool", scope_kind = "project", scope_id = "proj_a", enabled = false, has_enabled = true})
	testing.expect(t, !created_again && again.install_id == first.install_id && !again.enabled, "second put updates the same row")
	listed, _ := list_skill_installs(&f.svc, owner_auth(), "tool", "", "")
	testing.expect_value(t, len(listed), 1)
	detail, _, _ := get_skill(&f.svc, owner_auth(), "tool")
	testing.expect_value(t, len(detail.installs), 1) // detail carries installs

	expect_code :: proc(t: ^testing.T, err: domain.Domain_Error, code: domain.Error_Code, what: string, loc := #caller_location) {
		testing.expectf(t, err.code == code, "%s: want %v, got %v (%s)", what, code, err.code, err.message, loc = loc)
	}
	put_err :: proc(f: ^Install_Fixture, input: Skill_Install_Input, auth := contracts.Auth_Context{kind = .Session, user_id = INST_OWNER}) -> domain.Domain_Error {
		_, _, err := put_skill_install(&f.svc, auth, input)
		return err
	}
	builtin_slug := contracts.AGENT_SCAFFOLD_SKILLS[0].slug
	err = put_err(f, {slug = builtin_slug, scope_kind = "global"})
	expect_code(t, err, .Forbidden, "built-in install")
	testing.expect(t, err.details_json == `{"code":"skill_read_only"}`, "built-in answers skill_read_only")
	err = put_err(f, {slug = "mem-abc", scope_kind = "global"})
	testing.expect(t, err.code == .Forbidden && err.details_json == `{"code":"skill_read_only"}`, "memory skill answers skill_read_only")
	expect_code(t, put_err(f, {slug = "nope", scope_kind = "global"}), .Not_Found, "unknown slug")
	expect_code(t, put_err(f, {slug = "tool", scope_kind = "bridge", scope_id = "x"}), .Validation_Failed, "bad scope kind")
	expect_code(t, put_err(f, {slug = "tool", scope_kind = "global", scope_id = "x"}), .Validation_Failed, "global with scope_id")
	expect_code(t, put_err(f, {slug = "tool", scope_kind = "agent"}), .Validation_Failed, "agent without scope_id")
	expect_code(t, put_err(f, {slug = "tool", scope_kind = "agent", scope_id = "agt_foreign"}), .Not_Found, "another owner's agent")
	expect_code(t, put_err(f, {slug = "tool", scope_kind = "project", scope_id = "proj_foreign"}), .Not_Found, "another owner's project")
	expect_code(t, put_err(f, {slug = "tool", scope_kind = "template", scope_id = "tpl_foreign"}), .Not_Found, "another owner's template")
	expect_code(t, put_err(f, {slug = "tool", scope_kind = "template", scope_id = "tpl_missing"}), .Not_Found, "unknown template")
	expect_code(t, put_err(f, {slug = "tool", scope_kind = "global", pinned_revision = 2}), .Validation_Failed, "pin past the current revision")
	expect_code(t, put_err(f, {slug = "tool", scope_kind = "global"}, contracts.Auth_Context{kind = .Instance_Token, user_id = INST_OWNER}), .Forbidden, "agent token")
	expect_code(t, put_err(f, {slug = "tool", scope_kind = "global"}, contracts.Auth_Context{kind = .Session, user_id = INST_OTHER}), .Not_Found, "another owner's skill")
	_, err = get_skill_effective(&f.svc, owner_auth(), "agt_foreign", "")
	expect_code(t, err, .Not_Found, "effective set of another owner's agent")
	_, err = get_skill_effective(&f.svc, owner_auth(), "agt_dev", "proj_foreign")
	expect_code(t, err, .Not_Found, "effective set in another owner's project")

	// Delete is owner-scoped and returns the removed row.
	_, found, del_err := delete_skill_install(&f.svc, owner_auth(INST_OTHER), first.install_id)
	testing.expect(t, !found && del_err.code == .Not_Found, "another owner cannot delete")
	deleted, found_del, _ := delete_skill_install(&f.svc, owner_auth(), first.install_id)
	testing.expect(t, found_del && deleted.install_id == first.install_id, "owner deletes")
	listed, _ = list_skill_installs(&f.svc, owner_auth(), "tool", "", "")
	testing.expect_value(t, len(listed), 0)
}

@(test)
test_create_skill_with_install :: proc(t: ^testing.T) {
	f := install_setup(t)
	defer install_teardown(f)
	input := Skill_Write_Input{slug = "bundle", body = sealed("# b"), has_body = true}
	// A bad install creates nothing.
	_, ok, err := create_skill_with_install(&f.svc, owner_auth(), input, Skill_Install_Input{scope_kind = "agent", scope_id = "agt_foreign"})
	testing.expect(t, !ok && err.code == .Not_Found, "bad target refused")
	_, found, _ := iface.skill_get_by_slug(&f.skills, INST_OWNER, "bundle")
	testing.expect(t, !found, "no skill created when the install is invalid")

	detail, created, create_err := create_skill_with_install(&f.svc, owner_auth(), input, Skill_Install_Input{scope_kind = "agent", scope_id = "agt_dev"})
	testing.expectf(t, created, "create with install: %v", create_err)
	if !testing.expect_value(t, len(detail.installs), 1) do return
	testing.expect(t, detail.installs[0].scope_id == "agt_dev" && detail.installs[0].enabled && detail.installs[0].slug == "bundle", "install returned")
	testing.expect(t, effective_of(t, f, "agt_dev", "")["bundle"].delivered, "installed on create")
}
