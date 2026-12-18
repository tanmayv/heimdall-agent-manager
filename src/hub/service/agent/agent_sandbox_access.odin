package agent

import "core:encoding/json"
import "core:strings"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import ownership "odin_test:hub/service/ownership"
import platform "odin_test:hub/platform"
import project_service "odin_test:hub/service/project"

// Remembered boundary_access decisions (docs/specs/sandboxed-agents.md §5.12).
//
//   resolve (agent_blockers.odin) with scope chain|project -> sandbox_access_remember
//   POST /api/v1/bridge/sandbox-access/lookup {agent_instance_id, resource, target_key}
//        -> {decision: allow|deny|"", scope: chain|project|"", decision_id}
//   GET  /api/v1/sandbox-access/decisions?project_id=&include_revoked=1
//        -> {decisions:[{decision_id, project_id, chain_id, scope, resource,
//            target_key, target_sealed, decision, created_at, revoked_at}]}
//   POST /api/v1/sandbox-access/decisions/{id}/revoke -> {revoked:true, decision:{...}}
//        + {"type":"sandbox_access_revoked", decision_id, resource, target_key,
//           chain_id, project_id} to every bridge of the owner.
//
// The chain and project always come from the hub's own instance record, never
// from what the bridge put in the blocker input.

SANDBOX_ACCESS_LIST_LIMIT :: 200

@(private = "file")
sandbox_access_user_only :: proc(auth: contracts.Auth_Context) -> domain.Domain_Error {
	if auth.kind == .Instance_Token || auth.kind == .Bridge_Token || auth.kind == .Enrollment_Token || auth.kind == .None {
		return domain.domain_error(.Forbidden, "a user must manage sandbox access decisions")
	}
	return {}
}

// sandbox_access_remember stores a chain- or project-scoped answer to a
// boundary_access blocker (blocker_json is its canonical API object). Returns
// the new decision_id (temp).
sandbox_access_remember :: proc(service: ^Agent_Service, inst: domain.Agent_Instance, blocker_json, decision, scope: string) -> (string, bool, domain.Domain_Error) {
	if service.sandbox_access == nil do return "", false, domain.domain_error(.Internal_Error, "sandbox access decisions are not configured")
	value, perr := json.parse_string(blocker_json, allocator = context.temp_allocator)
	root, _ := value.(json.Object)
	input, has_input := root["input"].(json.Object)
	if perr != .None || !has_input do return "", false, domain.domain_error(.Validation_Failed, "boundary_access blocker has no input")
	resource, _ := input["resource"].(json.String)
	target_key, _ := input["target_key"].(json.String)
	target_sealed, _ := input["target_sealed"].(json.String)
	if !domain.sandbox_access_resource_valid(string(resource)) || !domain.sandbox_access_target_key_valid(string(target_key)) || !domain.sandbox_access_target_sealed_valid(string(target_sealed)) {
		return "", false, domain.domain_error(.Validation_Failed, "boundary_access blocker input is malformed")
	}
	project_id := string(inst.project_id)
	if project_id == "" do return "", false, domain.domain_error(.Validation_Failed, "this agent has no project to remember the decision for")
	chain_id := ""
	if scope == "chain" {
		if inst.chain_id == "" do return "", false, domain.domain_error(.Validation_Failed, "this agent is not in a task chain")
		chain_id = inst.chain_id
	}
	id := platform.generate_id(service.ids, "sad_")
	err := iface.sandbox_access_insert(service.sandbox_access, domain.Sandbox_Access_Decision{
		decision_id = id, owner_user_id = inst.owner_user_id, project_id = project_id, chain_id = chain_id,
		resource = string(resource), target_key = string(target_key), target_sealed = string(target_sealed),
		decision = decision, created_at = platform.clock_now(service.clock),
	})
	if err.code != .None do return "", false, err
	return id, true, {}
}

// sandbox_access_lookup_for_bridge answers the bridge's remembered-decision
// lookup: the instance must run on the calling bridge of the same owner; the
// chain-scoped decision wins over the project-scoped one; revoked ones never match.
sandbox_access_lookup_for_bridge :: proc(service: ^Agent_Service, owner: domain.User_ID, bridge_id, instance_id, resource, target_key: string) -> (string, bool, domain.Domain_Error) {
	if service == nil || service.agents == nil || service.sandbox_access == nil do return "", false, domain.domain_error(.Internal_Error, "sandbox access decisions are not configured")
	if !domain.sandbox_access_resource_valid(resource) do return "", false, domain.domain_error(.Validation_Failed, "resource must be host, service or browser")
	if !domain.sandbox_access_target_key_valid(target_key) do return "", false, domain.domain_error(.Validation_Failed, "target_key must be 64 lowercase hex characters")
	if instance_id == "" do return "", false, domain.domain_error(.Validation_Failed, "agent_instance_id is required")
	inst, found, _ := iface.agent_get_instance(service.agents, instance_id)
	if !found || inst.owner_user_id != owner || inst.bridge_id != bridge_id || owner == "" {
		if found do domain.agent_instance_destroy(&inst)
		return "", false, domain.domain_error(.Not_Found, "agent instance not found")
	}
	defer domain.agent_instance_destroy(&inst)
	hit: domain.Sandbox_Access_Decision
	got := false
	scope := ""
	project_id := string(inst.project_id)
	if project_id != "" && inst.chain_id != "" {
		d, ok, err := iface.sandbox_access_lookup(service.sandbox_access, owner, project_id, inst.chain_id, resource, target_key)
		if err.code != .None do return "", false, err
		if ok { hit, got, scope = d, true, "chain" }
	}
	if !got && project_id != "" {
		d, ok, err := iface.sandbox_access_lookup(service.sandbox_access, owner, project_id, "", resource, target_key)
		if err.code != .None do return "", false, err
		if ok { hit, got, scope = d, true, "project" }
	}
	defer if got do domain.sandbox_access_decision_destroy(&hit)
	b := strings.builder_make()
	strings.write_string(&b, `{"decision":"`); contracts.write_json_string(&b, hit.decision if got else "")
	strings.write_string(&b, `","scope":"`); contracts.write_json_string(&b, scope)
	strings.write_string(&b, `","decision_id":"`); contracts.write_json_string(&b, hit.decision_id if got else "")
	strings.write_string(&b, `"}`)
	return strings.to_string(b), true, {}
}

@(private = "file")
sandbox_access_write_decision :: proc(b: ^strings.Builder, d: domain.Sandbox_Access_Decision) {
	strings.write_string(b, `{"decision_id":"`); contracts.write_json_string(b, d.decision_id)
	strings.write_string(b, `","project_id":"`); contracts.write_json_string(b, d.project_id)
	strings.write_string(b, `","chain_id":"`); contracts.write_json_string(b, d.chain_id)
	strings.write_string(b, `","scope":"`); strings.write_string(b, "chain" if d.chain_id != "" else "project")
	strings.write_string(b, `","resource":"`); contracts.write_json_string(b, d.resource)
	strings.write_string(b, `","target_key":"`); contracts.write_json_string(b, d.target_key)
	strings.write_string(b, `","target_sealed":"`); contracts.write_json_string(b, d.target_sealed)
	strings.write_string(b, `","decision":"`); contracts.write_json_string(b, d.decision)
	strings.write_string(b, `","created_at":"`); contracts.write_json_string(b, d.created_at)
	strings.write_string(b, `","revoked_at":"`); contracts.write_json_string(b, d.revoked_at)
	strings.write_string(b, `"}`)
}

// list_sandbox_access_decisions: the user's decisions for one project, newest first.
list_sandbox_access_decisions :: proc(service: ^Agent_Service, auth: contracts.Auth_Context, project_id: string, include_revoked: bool) -> (string, bool, domain.Domain_Error) {
	if service == nil || service.sandbox_access == nil do return "", false, domain.domain_error(.Internal_Error, "sandbox access decisions are not configured")
	if err := sandbox_access_user_only(auth); err.code != .None do return "", false, err
	owner, ok, owner_err := ownership.owner_from_auth(auth)
	if !ok do return "", false, owner_err
	if project_id == "" do return "", false, domain.domain_error(.Validation_Failed, "project_id is required")
	rows, err := iface.sandbox_access_list_by_project(service.sandbox_access, owner, project_id, include_revoked, SANDBOX_ACCESS_LIST_LIMIT)
	if err.code != .None do return "", false, err
	defer { for &d in rows do domain.sandbox_access_decision_destroy(&d); delete(rows) }
	b := strings.builder_make()
	strings.write_string(&b, `{"decisions":[`)
	for d, i in rows {
		if i > 0 do strings.write_byte(&b, ',')
		sandbox_access_write_decision(&b, d)
	}
	strings.write_string(&b, "]}")
	return strings.to_string(b), true, {}
}

// sandbox_access_revoked_frame_json is the hub -> bridge revocation notice.
sandbox_access_revoked_frame_json :: proc(d: domain.Sandbox_Access_Decision, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	strings.write_string(&b, `{"type":"`); strings.write_string(&b, contracts.SANDBOX_ACCESS_REVOKED_FRAME_TYPE)
	strings.write_string(&b, `","decision_id":"`); contracts.write_json_string(&b, d.decision_id)
	strings.write_string(&b, `","resource":"`); contracts.write_json_string(&b, d.resource)
	strings.write_string(&b, `","target_key":"`); contracts.write_json_string(&b, d.target_key)
	strings.write_string(&b, `","chain_id":"`); contracts.write_json_string(&b, d.chain_id)
	strings.write_string(&b, `","project_id":"`); contracts.write_json_string(&b, d.project_id)
	strings.write_string(&b, `"}`)
	return strings.to_string(b)
}

// revoke_sandbox_access_decision revokes the user's live decision and tells every
// bridge of the owner (offline bridges miss it harmlessly: bridges never cache
// decisions, so the next lookup already sees the revocation).
revoke_sandbox_access_decision :: proc(service: ^Agent_Service, auth: contracts.Auth_Context, decision_id: string) -> (string, bool, domain.Domain_Error) {
	if service == nil || service.sandbox_access == nil do return "", false, domain.domain_error(.Internal_Error, "sandbox access decisions are not configured")
	if err := sandbox_access_user_only(auth); err.code != .None do return "", false, err
	owner, ok, owner_err := ownership.owner_from_auth(auth)
	if !ok do return "", false, owner_err
	if decision_id == "" do return "", false, domain.domain_error(.Not_Found, "sandbox access decision not found")
	d, revoked, err := iface.sandbox_access_revoke(service.sandbox_access, owner, decision_id, platform.clock_now(service.clock))
	if err.code != .None do return "", false, err
	if !revoked do return "", false, domain.domain_error(.Not_Found, "sandbox access decision not found")
	defer domain.sandbox_access_decision_destroy(&d)
	notified := 0
	if service.bridges != nil {
		if bridges, list_err := iface.bridge_list_by_owner(service.bridges, owner); list_err.code == .None {
			frame := sandbox_access_revoked_frame_json(d, context.temp_allocator)
			for br in bridges {
				command_id := platform.generate_id(service.ids, "cmd_")
				if sent, _ := project_service.bridge_command_send_runtime(service.bridge_command_sink, project_service.Runtime_Command{bridge_id = br.bridge_id, command_id = command_id, body_json = frame}); sent do notified += 1
			}
		}
	}
	b := strings.builder_make()
	strings.write_string(&b, `{"revoked":true,"decision":`)
	sandbox_access_write_decision(&b, d)
	strings.write_string(&b, `,"bridges_notified":`)
	strings.write_int(&b, notified)
	strings.write_string(&b, "}")
	return strings.to_string(b), true, {}
}
