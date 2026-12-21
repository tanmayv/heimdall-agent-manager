// Live sync of skill changes to running instances
// (docs/plans/skills-catalog-and-usage.md §4.2, ticket T5).
//
// After an install change (install, uninstall, enable, disable, pin) or a
// skill change (new revision, archive, restore) is committed, the Hub selects
// the owner's running instances in the affected scopes and sends each bridge
// one skills_sync frame listing their ids. The frame carries ids only; the
// bridge refetches each instance's manifest and applies a skills-only diff.
//
// Delivery is best effort and keeps no Hub state: a bridge that is offline
// misses the frame and converges when it reconnects, because it then syncs
// every instance it hosts. Nothing here fails the request that triggered it,
// and it runs after the repository write committed, with no lock held.
package skill

import "core:encoding/json"
import "core:fmt"
import "core:slice"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import platform "odin_test:hub/platform"
import iface "odin_test:hub/repository/iface"
import placement "odin_test:hub/service/placement"
import project_service "odin_test:hub/service/project"

// Runtime states in which an instance may hold a materialized run directory.
// A bridge without a manifest for an id (still launching) simply skips it.
SKILL_SYNC_RUNTIME_STATUSES := [?]string{"running", "idle", "busy", "launching", "starting", "blocked"}
SKILL_SYNC_PAGE_SIZE :: 200
// Upper bound on the owner's active instances examined per change.
SKILL_SYNC_SCAN_MAX :: 2000

// One install scope touched by a change.
Skill_Sync_Scope :: struct {
	scope_kind: string,
	scope_id:   string,
}

// The instances of one bridge that must sync.
Skill_Sync_Target :: struct {
	bridge_id:    string,
	instance_ids: []string,
}

// skill_sync_instance_in_scope reports whether an instance sits in an install
// scope, the same matching the manifest builders use (§2.4): its agent, its
// agent's template, its project, or everything for global.
skill_sync_instance_in_scope :: proc(inst: domain.Agent_Instance, template_id: string, scope: Skill_Sync_Scope) -> bool {
	kind, ok := contracts.skill_install_scope_parse(scope.scope_kind)
	if !ok do return false
	switch kind {
	case .Global:   return true
	case .Project:  return scope.scope_id != "" && string(inst.project_id) == scope.scope_id
	case .Template: return scope.scope_id != "" && template_id == scope.scope_id
	case .Agent:    return scope.scope_id != "" && inst.agent_id == scope.scope_id
	}
	return false
}

// skill_sync_select groups the instances in any of scopes by bridge, bridges
// and ids sorted, each id once. templates maps agent_id -> template_id. Pure,
// so selection is testable without a database. Allocated with allocator.
skill_sync_select :: proc(instances: []domain.Agent_Instance, templates: map[string]string, scopes: []Skill_Sync_Scope, allocator := context.allocator) -> []Skill_Sync_Target {
	by_bridge := make(map[string][dynamic]string, allocator = context.temp_allocator)
	seen := make(map[string]bool, allocator = context.temp_allocator)
	for inst in instances {
		if inst.bridge_id == "" || inst.agent_instance_id == "" || inst.agent_instance_id in seen do continue
		template_id := templates[inst.agent_id]
		for scope in scopes {
			if !skill_sync_instance_in_scope(inst, template_id, scope) do continue
			seen[inst.agent_instance_id] = true
			ids, has := by_bridge[inst.bridge_id]
			if !has do ids = make([dynamic]string, context.temp_allocator)
			append(&ids, inst.agent_instance_id)
			by_bridge[inst.bridge_id] = ids
			break
		}
	}
	out := make([]Skill_Sync_Target, len(by_bridge), allocator)
	i := 0
	for bridge_id, ids in by_bridge {
		slice.sort(ids[:])
		out[i] = Skill_Sync_Target{bridge_id = bridge_id, instance_ids = slice.clone(ids[:], allocator)}
		i += 1
	}
	slice.sort_by(out, proc(a, b: Skill_Sync_Target) -> bool { return a.bridge_id < b.bridge_id })
	return out
}

// skills_sync_frame_json renders one frame for ids (ids only, §4.2).
skills_sync_frame_json :: proc(ids: []string, allocator := context.allocator) -> string {
	encoded, err := json.marshal(contracts.Skills_Sync_Frame{
		type = contracts.SKILLS_SYNC_FRAME, protocol_version = contracts.SKILLS_SYNC_FRAME_VERSION, agent_instance_ids = ids,
	}, allocator = allocator)
	if err != nil do return ""
	return string(encoded)
}

// skill_sync_active_instances reads the owner's instances in a sync state,
// page by page, up to SKILL_SYNC_SCAN_MAX. Scratch on the temp allocator.
@(private = "file")
skill_sync_active_instances :: proc(s: ^Skill_Service, owner: domain.User_ID) -> []domain.Agent_Instance {
	out := make([dynamic]domain.Agent_Instance, context.temp_allocator)
	cursor := ""
	for len(out) < SKILL_SYNC_SCAN_MAX {
		page, err := iface.agent_list_instances_filtered(s.agents, owner, iface.Agent_Instance_Filter{runtime_statuses = SKILL_SYNC_RUNTIME_STATUSES[:]}, SKILL_SYNC_PAGE_SIZE, cursor)
		if err.code != .None {
			fmt.eprintln("skills sync: listing running instances failed:", err.message)
			break
		}
		append(&out, ..page)
		if len(page) < SKILL_SYNC_PAGE_SIZE || page[len(page) - 1].created_at == cursor do break
		cursor = page[len(page) - 1].created_at
	}
	return out[:]
}

// notify_skill_sync sends skills_sync for every running instance of owner in
// one of scopes. Returns the number of frames sent (tests).
notify_skill_sync :: proc(s: ^Skill_Service, owner: domain.User_ID, scopes: []Skill_Sync_Scope) -> (frames: int) {
	if s == nil || s.agents == nil || owner == "" || len(scopes) == 0 do return 0
	if s.bridge_command_sink.send_runtime_command == nil do return 0
	// Selection scratch lives on the temp allocator; the sink runs with the
	// caller's allocator, as every other runtime command sender does.
	caller_allocator := context.allocator
	context.allocator = context.temp_allocator
	instances := skill_sync_active_instances(s, owner)
	if len(instances) == 0 do return 0
	needs_templates := false
	for scope in scopes do if scope.scope_kind == contracts.SKILL_INSTALL_SCOPE_WIRE[.Template] do needs_templates = true
	templates := make(map[string]string)
	if needs_templates {
		for inst in instances {
			if inst.agent_id == "" || inst.agent_id in templates do continue
			a, ok, _ := iface.agent_get(s.agents, inst.agent_id)
			templates[inst.agent_id] = a.template_id if ok && a.owner_user_id == owner else ""
		}
	}
	for target in skill_sync_select(instances, templates, scopes) {
		if s.bridges != nil {
			bridge, found, _ := iface.bridge_get_bridge(s.bridges, target.bridge_id)
			// An older bridge has no catalog skills to sync.
			if !found || bridge.owner_user_id != owner || !placement.bridge_has_feature(bridge, contracts.BRIDGE_FEATURE_CATALOG_SKILL_V1) do continue
		}
		for start := 0; start < len(target.instance_ids); start += contracts.SKILLS_SYNC_FRAME_IDS_MAX {
			ids := target.instance_ids[start:min(start + contracts.SKILLS_SYNC_FRAME_IDS_MAX, len(target.instance_ids))]
			body := skills_sync_frame_json(ids)
			if body == "" do continue
			command := project_service.Runtime_Command{bridge_id = target.bridge_id, command_id = platform.generate_id(s.ids, "cmd_"), body_json = body}
			sent: bool
			err: domain.Domain_Error
			{
				context.allocator = caller_allocator
				sent, err = project_service.bridge_command_send_runtime(s.bridge_command_sink, command)
			}
			// Offline bridges converge on reconnect (§4.2); nothing to retry.
			if sent {
				frames += 1
				fmt.println("skills sync: bridge", target.bridge_id, "told to sync", len(ids), "instance(s)")
			} else {
				fmt.eprintln("skills sync: frame to bridge", target.bridge_id, "not sent (it syncs on reconnect):", err.message)
			}
		}
	}
	return frames
}

// notify_skill_sync_install syncs the scope of one install (created, updated
// or deleted).
notify_skill_sync_install :: proc(s: ^Skill_Service, owner: domain.User_ID, install: contracts.Skill_Install) -> int {
	scopes := [1]Skill_Sync_Scope{{scope_kind = install.scope_kind, scope_id = install.scope_id}}
	return notify_skill_sync(s, owner, scopes[:])
}

// notify_skill_sync_skill syncs every scope the skill is installed at (a new
// revision, archive or restore changes what each of them delivers).
notify_skill_sync_skill :: proc(s: ^Skill_Service, owner: domain.User_ID, skill_id: string) -> int {
	if s == nil || s.skills == nil || skill_id == "" do return 0
	rows: []domain.Skill_Install
	err: domain.Domain_Error
	{
		// The rows are scratch; notify_skill_sync keeps nothing of them.
		context.allocator = context.temp_allocator
		rows, err = iface.skill_install_list(s.skills, domain.Skill_Install_Filter{owner_user_id = owner, skill_id = skill_id})
	}
	if err.code != .None || len(rows) == 0 do return 0
	scopes := make([]Skill_Sync_Scope, len(rows), context.temp_allocator)
	for r, i in rows do scopes[i] = Skill_Sync_Scope{scope_kind = r.scope_kind, scope_id = r.scope_id}
	return notify_skill_sync(s, owner, scopes)
}
