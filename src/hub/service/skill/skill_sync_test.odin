package skill

// Live sync: affected-instance selection and the skills_sync frames
// (plan §4.2, ticket T5).

import "core:encoding/json"
import "core:slice"
import "core:strings"
import "core:testing"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import platform "odin_test:hub/platform"
import iface "odin_test:hub/repository/iface"
import sqlite "odin_test:hub/repository/sqlite"
import project_service "odin_test:hub/service/project"

SYNC_OWNER :: "owner_sync"
SYNC_OTHER :: "owner_sync_other"

// ── Pure selection ──────────────────────────────────────────────────────────

@(test)
test_skill_sync_select_per_scope :: proc(t: ^testing.T) {
	instances := []domain.Agent_Instance{
		{agent_instance_id = "i_dev_a", agent_id = "agt_dev", bridge_id = "brg_1", project_id = "proj_a"},
		{agent_instance_id = "i_dev_b", agent_id = "agt_dev", bridge_id = "brg_2", project_id = "proj_b"},
		{agent_instance_id = "i_rev_a", agent_id = "agt_rev", bridge_id = "brg_1", project_id = "proj_a"},
		{agent_instance_id = "i_none", agent_id = "agt_rev", bridge_id = "brg_2"},
		{agent_instance_id = "i_unplaced", agent_id = "agt_dev", project_id = "proj_a"}, // no bridge: never selected
	}
	templates := make(map[string]string, context.temp_allocator)
	templates["agt_dev"] = "tpl_worker"
	templates["agt_rev"] = "tpl_reviewer"
	Case :: struct {
		name:   string,
		scopes: []Skill_Sync_Scope,
		want:   string, // "brg:id,id;brg:id"
	}
	cases := []Case{
		{"global", {{"global", ""}}, "brg_1:i_dev_a,i_rev_a;brg_2:i_dev_b,i_none"},
		{"project", {{"project", "proj_a"}}, "brg_1:i_dev_a,i_rev_a"},
		{"project with no instance", {{"project", "proj_z"}}, ""},
		{"template", {{"template", "tpl_reviewer"}}, "brg_1:i_rev_a;brg_2:i_none"},
		{"agent", {{"agent", "agt_dev"}}, "brg_1:i_dev_a;brg_2:i_dev_b"},
		{"union, each id once", {{"agent", "agt_dev"}, {"project", "proj_a"}, {"global", ""}}, "brg_1:i_dev_a,i_rev_a;brg_2:i_dev_b,i_none"},
		{"empty scope id matches nothing", {{"project", ""}, {"agent", ""}, {"template", ""}}, ""},
		{"unknown scope kind", {{"team", "x"}}, ""},
	}
	for c in cases {
		got := skill_sync_select(instances, templates, c.scopes, context.temp_allocator)
		parts := make([dynamic]string, context.temp_allocator)
		for target in got {
			append(&parts, strings.concatenate({target.bridge_id, ":", strings.join(target.instance_ids, ",", context.temp_allocator)}, context.temp_allocator))
		}
		testing.expectf(t, strings.join(parts[:], ";", context.temp_allocator) == c.want, "%s: got %q, want %q", c.name, strings.join(parts[:], ";", context.temp_allocator), c.want)
	}
}

@(test)
test_skills_sync_frame_carries_ids_only :: proc(t: ^testing.T) {
	body := skills_sync_frame_json({"inst_a", "inst_b"}, context.temp_allocator)
	value, err := json.parse_string(body, allocator = context.temp_allocator)
	if !testing.expectf(t, err == .None, "frame parses: %v", err) do return
	obj := value.(json.Object)
	keys := make([dynamic]string, context.temp_allocator)
	for k in obj do append(&keys, k)
	slice.sort(keys[:])
	testing.expect_value(t, strings.join(keys[:], ",", context.temp_allocator), "agent_instance_ids,protocol_version,type")
	testing.expect_value(t, obj["type"].(json.String), contracts.SKILLS_SYNC_FRAME)
	testing.expect_value(t, len(obj["agent_instance_ids"].(json.Array)), 2)
}

// ── Through the service ─────────────────────────────────────────────────────

@(private = "file")
Sync_Frame :: struct {
	bridge_id: string,
	ids:       string, // comma-joined
}

@(private = "file")
Sync_Fixture :: struct {
	conn:          sqlite.Conn,
	skills_impl:   sqlite.Skill_Repo_SQLite,
	skills:        iface.Skill_Repository,
	content_impl:  sqlite.Content_Repo_SQLite,
	content:       iface.Content_Repository,
	agents_impl:   sqlite.Agent_Repo_SQLite,
	agents:        iface.Agent_Repository,
	projects_impl: sqlite.Project_Repo_SQLite,
	projects:      iface.Project_Repository,
	bridges:       iface.Bridge_Repository,
	clock:         platform.Clock,
	ids:           platform.ID_Generator,
	svc:           Skill_Service,
	frames:        [dynamic]Sync_Frame,
}

// Bridges "brg_sync_*" advertise catalog_skill_v1 and belong to SYNC_OWNER;
// "brg_legacy" does not advertise it.
@(private = "file")
sync_get_bridge :: proc(ctx: rawptr, id: string) -> (domain.Bridge, bool, domain.Domain_Error) {
	features := `{"features":["catalog_skill_v1"]}` if strings.has_prefix(id, "brg_sync_") else `{"features":["dynamic_skill_v2"]}`
	return domain.Bridge{bridge_id = strings.clone(id), owner_user_id = SYNC_OWNER, capabilities_json = strings.clone(features)}, true, {}
}

@(private = "file")
sync_record_frame :: proc(ctx: rawptr, command: project_service.Runtime_Command) -> (bool, domain.Domain_Error) {
	f := (^Sync_Fixture)(ctx)
	value, err := json.parse_string(command.body_json, allocator = context.temp_allocator)
	if err != .None do return false, domain.domain_error(.Validation_Failed, "frame is not JSON")
	obj := value.(json.Object)
	ids := make([dynamic]string, context.temp_allocator)
	for v in obj["agent_instance_ids"].(json.Array) do append(&ids, v.(json.String))
	append(&f.frames, Sync_Frame{bridge_id = strings.clone(command.bridge_id), ids = strings.join(ids[:], ",")})
	return true, {}
}

@(private = "file")
sync_setup :: proc(t: ^testing.T) -> ^Sync_Fixture {
	f := new(Sync_Fixture)
	conn, open_ok, _ := sqlite.open(":memory:")
	testing.expect(t, open_ok, "sqlite open")
	f.conn = conn
	mig_ok, _ := sqlite.run_migrations(&f.conn)
	testing.expect(t, mig_ok, "migrations")
	f.skills = sqlite.new_skill_repository(&f.skills_impl, &f.conn)
	f.content = sqlite.new_content_repository(&f.content_impl, &f.conn)
	f.agents = sqlite.new_agent_repository(&f.agents_impl, &f.conn)
	f.projects = sqlite.new_project_repository(&f.projects_impl, &f.conn)
	f.bridges = iface.Bridge_Repository{get_bridge = sync_get_bridge}
	f.clock = platform.real_clock()
	f.ids = platform.real_id_generator()
	f.svc = new_skill_service(&f.skills, &f.content, nil, &f.clock, &f.ids)
	f.svc.agents = &f.agents
	f.svc.projects = &f.projects
	f.svc.bridges = &f.bridges
	f.svc.bridge_command_sink = project_service.Bridge_Command_Sink{ctx = f, send_runtime_command = sync_record_frame}
	f.frames = make([dynamic]Sync_Frame)

	agents := [?]domain.Agent{
		{agent_id = "agt_sdev", owner_user_id = SYNC_OWNER, name = "Dev", slug = "sdev", template_id = domain.TEMPLATE_WORKER_ID, state = .Active},
		{agent_id = "agt_srev", owner_user_id = SYNC_OWNER, name = "Rev", slug = "srev", template_id = domain.TEMPLATE_REVIEWER_ID, state = .Active},
		{agent_id = "agt_sforeign", owner_user_id = SYNC_OTHER, name = "F", slug = "sforeign", template_id = domain.TEMPLATE_WORKER_ID, state = .Active},
	}
	for a in agents {
		_, ok, err := iface.agent_save(&f.agents, a)
		testing.expectf(t, ok, "agent save %s: %v", a.agent_id, err)
	}
	for p in ([]string{"proj_sa", "proj_sb"}) {
		_, ok, err := iface.project_save(&f.projects, domain.Project{project_id = domain.Project_ID(p), owner_user_id = SYNC_OWNER, name = p, slug = p})
		testing.expectf(t, ok, "project save %s: %v", p, err)
	}
	// The saved rows returned below are not kept.
	saved_allocator := context.allocator
	context.allocator = context.temp_allocator
	defer context.allocator = saved_allocator
	Inst :: struct { id, agent, owner, bridge, project, status: string }
	instances := [?]Inst{
		{"inst_dev_a", "agt_sdev", SYNC_OWNER, "brg_sync_1", "proj_sa", "running"},
		{"inst_dev_b", "agt_sdev", SYNC_OWNER, "brg_sync_2", "proj_sb", "idle"},
		{"inst_rev_a", "agt_srev", SYNC_OWNER, "brg_sync_1", "proj_sa", "busy"},
		{"inst_stopped", "agt_sdev", SYNC_OWNER, "brg_sync_1", "proj_sa", "stopped"},
		{"inst_legacy", "agt_sdev", SYNC_OWNER, "brg_legacy", "proj_sa", "running"},
		{"inst_foreign", "agt_sforeign", SYNC_OTHER, "brg_sync_1", "proj_sa", "running"},
	}
	for i, n in instances {
		created := strings.concatenate({"2026-12-21T00:00:0", string([]u8{u8('0' + n)}), "Z"}, context.temp_allocator)
		_, ok, err := iface.agent_save_instance(&f.agents, domain.Agent_Instance{
			agent_instance_id = i.id, agent_id = i.agent, owner_user_id = domain.User_ID(i.owner), bridge_id = i.bridge,
			project_id = domain.Project_ID(i.project), runtime_status = i.status, kind = "agent", created_at = created, updated_at = created,
		})
		testing.expectf(t, ok, "instance save %s: %v", i.id, err)
	}
	return f
}

@(private = "file")
sync_teardown :: proc(f: ^Sync_Fixture) {
	for fr in f.frames { delete(fr.bridge_id); delete(fr.ids) }
	delete(f.frames)
	sqlite.close(&f.conn)
	free(f)
}

// sync_take returns the frames recorded since the last call as
// "brg:ids;brg:ids" in bridge order, and clears them.
@(private = "file")
sync_take :: proc(f: ^Sync_Fixture) -> string {
	slice.sort_by(f.frames[:], proc(a, b: Sync_Frame) -> bool { return a.bridge_id < b.bridge_id })
	parts := make([dynamic]string, context.temp_allocator)
	for fr in f.frames {
		append(&parts, strings.concatenate({fr.bridge_id, ":", fr.ids}, context.temp_allocator))
		delete(fr.bridge_id)
		delete(fr.ids)
	}
	clear(&f.frames)
	return strings.join(parts[:], ";", context.temp_allocator)
}

@(private = "file")
sync_auth :: proc() -> contracts.Auth_Context {
	return contracts.Auth_Context{kind = .Session, user_id = SYNC_OWNER}
}

@(private = "file")
sync_put :: proc(t: ^testing.T, f: ^Sync_Fixture, slug, scope_kind, scope_id: string, enabled: bool, pin: i64 = 0, loc := #caller_location) -> contracts.Skill_Install {
	inst, _, err := put_skill_install(&f.svc, sync_auth(), Skill_Install_Input{
		slug = slug, scope_kind = scope_kind, scope_id = scope_id, enabled = enabled, has_enabled = true, pinned_revision = pin,
	})
	testing.expectf(t, err.code == .None, "put %s %s/%s: %v", slug, scope_kind, scope_id, err, loc = loc)
	return inst
}

@(test)
test_skill_sync_affected_instances_per_change :: proc(t: ^testing.T) {
	f := sync_setup(t)
	defer sync_teardown(f)

	// Creating a skill without an install touches nobody.
	_, created, create_err := create_skill(&f.svc, sync_auth(), Skill_Write_Input{slug = "release-checklist", body = sealed("# one"), has_body = true})
	testing.expectf(t, created, "create: %v", create_err)
	testing.expect_value(t, sync_take(f), "")

	// Install at each scope: running/idle/busy instances in scope only; the
	// stopped instance, the other owner's and the legacy bridge never get one.
	sync_put(t, f, "release-checklist", "global", "", true)
	testing.expect_value(t, sync_take(f), "brg_sync_1:inst_dev_a,inst_rev_a;brg_sync_2:inst_dev_b")
	sync_put(t, f, "release-checklist", "project", "proj_sb", true)
	testing.expect_value(t, sync_take(f), "brg_sync_2:inst_dev_b")
	sync_put(t, f, "release-checklist", "template", domain.TEMPLATE_REVIEWER_ID, false) // disable for reviewers
	testing.expect_value(t, sync_take(f), "brg_sync_1:inst_rev_a")
	agent_install := sync_put(t, f, "release-checklist", "agent", "agt_sdev", true)
	testing.expect_value(t, sync_take(f), "brg_sync_1:inst_dev_a;brg_sync_2:inst_dev_b")

	// Pin change on an existing install: its scope again.
	sync_put(t, f, "release-checklist", "agent", "agt_sdev", true, 1)
	testing.expect_value(t, sync_take(f), "brg_sync_1:inst_dev_a;brg_sync_2:inst_dev_b")

	// A new revision and archive/restore reach every scope the skill is installed at.
	d: contracts.Skill_Detail
	{
		context.allocator = context.temp_allocator // the detail is scratch
		d, _, _ = get_skill(&f.svc, sync_auth(), "release-checklist")
	}
	_, revised, rev_err := update_skill(&f.svc, sync_auth(), "release-checklist", Skill_Write_Input{body = sealed("# two"), has_body = true, expected_revision = d.current_revision, has_expected_revision = true})
	testing.expectf(t, revised, "revise: %v", rev_err)
	testing.expect_value(t, sync_take(f), "brg_sync_1:inst_dev_a,inst_rev_a;brg_sync_2:inst_dev_b")
	_, archived, arch_err := archive_skill(&f.svc, sync_auth(), "release-checklist")
	testing.expectf(t, archived, "archive: %v", arch_err)
	testing.expect_value(t, sync_take(f), "brg_sync_1:inst_dev_a,inst_rev_a;brg_sync_2:inst_dev_b")
	// Archiving again changes nothing and sends nothing.
	archive_skill(&f.svc, sync_auth(), "release-checklist")
	testing.expect_value(t, sync_take(f), "")
	restore_skill(&f.svc, sync_auth(), "release-checklist")
	testing.expect_value(t, sync_take(f), "brg_sync_1:inst_dev_a,inst_rev_a;brg_sync_2:inst_dev_b")

	// Uninstall: the deleted install's scope.
	_, deleted, del_err := delete_skill_install(&f.svc, sync_auth(), agent_install.install_id)
	testing.expectf(t, deleted, "delete: %v", del_err)
	testing.expect_value(t, sync_take(f), "brg_sync_1:inst_dev_a;brg_sync_2:inst_dev_b")

	// Refused writes send nothing.
	_, _, refused := put_skill_install(&f.svc, contracts.Auth_Context{kind = .Session, user_id = SYNC_OTHER}, Skill_Install_Input{slug = "release-checklist", scope_kind = "global"})
	testing.expect(t, refused.code != .None, "another owner cannot install")
	testing.expect_value(t, sync_take(f), "")
}

@(test)
test_skill_sync_without_sink_or_instances_is_a_no_op :: proc(t: ^testing.T) {
	f := sync_setup(t)
	defer sync_teardown(f)
	scopes := [1]Skill_Sync_Scope{{scope_kind = "global"}}
	testing.expect_value(t, notify_skill_sync(&f.svc, SYNC_OWNER, scopes[:]), 2)
	testing.expect_value(t, notify_skill_sync(&f.svc, "owner_nobody", scopes[:]), 0)
	f.svc.bridge_command_sink = {}
	testing.expect_value(t, notify_skill_sync(&f.svc, SYNC_OWNER, scopes[:]), 0)
	_ = sync_take(f)
}
