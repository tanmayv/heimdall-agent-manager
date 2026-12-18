package agent

import "core:encoding/json"
import "core:strings"
import "core:time"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import ownership "odin_test:hub/service/ownership"
import platform "odin_test:hub/platform"
import project_service "odin_test:hub/service/project"

// Remembered boundary_access decisions (docs/specs/sandboxed-agents.md §5.12).
//
// The bridge is the minter and verifier of remembered grants: it reads the scope
// from the user's device-sealed answer, computes grant_mac and stores the grant
// here; on lookup it verifies grant_mac itself. The hub stores and serves rows,
// it never creates one from a resolve.
//
//   POST /api/v1/bridge/sandbox-access/remember {agent_instance_id, resource, target_key,
//        target_sealed, scope: chain|project, decision: allow|deny, grant_mac}
//        -> {decision_id, scope, chain_id, project_id}
//   POST /api/v1/bridge/sandbox-access/lookup {agent_instance_id, resource, target_key}
//        -> {decision: allow|deny|"", scope: chain|project|"", decision_id, chain_id,
//            project_id, grant_mac}
//   GET  /api/v1/sandbox-access/decisions?project_id=&include_revoked=1
//        -> {decisions:[{decision_id, project_id, chain_id, scope, resource,
//            target_key, target_sealed, decision, created_at, revoked_at}]}
//   POST /api/v1/sandbox-access/decisions/{id}/revoke -> {revoked:true, decision:{...}}
//        + one sandbox_events row (boundary_access/revoked)
//        + {"type":"sandbox_access_revoked", decision_id, resource, target_key,
//           chain_id, project_id} to every bridge of the owner.
//
// The chain and project always come from the hub's own instance record, never
// from what the bridge sends.

// The hub writes the revocation audit row itself; no bridge reported it.
SANDBOX_ACCESS_REVOKE_EVENT_BRIDGE_ID :: "hub"

SANDBOX_ACCESS_LIST_LIMIT :: 200

@(private = "file")
sandbox_access_user_only :: proc(auth: contracts.Auth_Context) -> domain.Domain_Error {
	if auth.kind == .Instance_Token || auth.kind == .Bridge_Token || auth.kind == .Enrollment_Token || auth.kind == .None {
		return domain.domain_error(.Forbidden, "a user must manage sandbox access decisions")
	}
	return {}
}

// boundary_access_blocker_resource: input.resource of a boundary_access
// blocker's canonical JSON ('' when absent or malformed).
boundary_access_blocker_resource :: proc(blocker_json: string) -> string {
	value, perr := json.parse_string(blocker_json, allocator = context.temp_allocator)
	if perr != .None do return ""
	root, _ := value.(json.Object)
	input, _ := root["input"].(json.Object)
	resource, _ := input["resource"].(json.String)
	return string(resource)
}

// sandbox_access_bridge_instance: the instance, when it runs on the calling
// bridge of the same owner; otherwise Not_Found (never says which part failed).
@(private = "file")
sandbox_access_bridge_instance :: proc(service: ^Agent_Service, owner: domain.User_ID, bridge_id, instance_id: string) -> (domain.Agent_Instance, bool, domain.Domain_Error) {
	inst, found, _ := iface.agent_get_instance(service.agents, instance_id)
	if !found || inst.owner_user_id != owner || inst.bridge_id != bridge_id || owner == "" {
		if found do domain.agent_instance_destroy(&inst)
		return {}, false, domain.domain_error(.Not_Found, "agent instance not found")
	}
	return inst, true, {}
}

// sandbox_access_remember_for_bridge stores a grant the bridge minted from the
// user's device-sealed answer. Chain and project come from the hub's instance
// record (chain scope needs both, project scope needs the project; chain_id is ''
// for project scope). A newer decision for the same key supersedes the live one.
sandbox_access_remember_for_bridge :: proc(service: ^Agent_Service, owner: domain.User_ID, bridge_id, instance_id, resource, target_key, target_sealed, scope, decision, grant_mac: string) -> (string, bool, domain.Domain_Error) {
	if service == nil || service.agents == nil || service.sandbox_access == nil do return "", false, domain.domain_error(.Internal_Error, "sandbox access decisions are not configured")
	if instance_id == "" do return "", false, domain.domain_error(.Validation_Failed, "agent_instance_id is required")
	if !domain.sandbox_access_resource_valid(resource) do return "", false, domain.domain_error(.Validation_Failed, "resource must be host, service or browser")
	if !domain.sandbox_access_target_key_valid(target_key) do return "", false, domain.domain_error(.Validation_Failed, "target_key must be 64 lowercase hex characters")
	if !domain.sandbox_access_target_sealed_valid(target_sealed) do return "", false, domain.domain_error(.Validation_Failed, "target_sealed must be vault text or empty")
	if !domain.sandbox_access_remembered_scope_valid(scope) do return "", false, domain.domain_error(.Validation_Failed, "scope must be chain or project")
	if !domain.sandbox_access_decision_valid(decision) do return "", false, domain.domain_error(.Validation_Failed, "decision must be allow or deny")
	if !domain.sandbox_access_grant_mac_valid(decision, grant_mac) do return "", false, domain.domain_error(.Validation_Failed, "grant_mac must be 64 lowercase hex characters (required for allow)")
	if !domain.sandbox_access_scope_allowed(resource, scope) do return "", false, domain.domain_error(.Unprocessable_Entity, "the shared browser can be remembered for a chain at most")
	inst, ok, err := sandbox_access_bridge_instance(service, owner, bridge_id, instance_id)
	if !ok do return "", false, err
	defer domain.agent_instance_destroy(&inst)
	project_id := string(inst.project_id)
	if project_id == "" do return "", false, domain.domain_error(.Unprocessable_Entity, "this agent has no project to remember the decision for")
	chain_id := ""
	if scope == "chain" {
		if inst.chain_id == "" do return "", false, domain.domain_error(.Unprocessable_Entity, "this agent is not in a task chain")
		chain_id = inst.chain_id
	}
	id := platform.generate_id(service.ids, "sad_")
	if ierr := iface.sandbox_access_insert(service.sandbox_access, domain.Sandbox_Access_Decision{
		decision_id = id, owner_user_id = owner, project_id = project_id, chain_id = chain_id,
		resource = resource, target_key = target_key, target_sealed = target_sealed,
		decision = decision, grant_mac = grant_mac, created_at = platform.clock_now(service.clock),
	}); ierr.code != .None {
		return "", false, ierr
	}
	b := strings.builder_make()
	strings.write_string(&b, `{"decision_id":"`); contracts.write_json_string(&b, id)
	strings.write_string(&b, `","scope":"`); contracts.write_json_string(&b, scope)
	strings.write_string(&b, `","chain_id":"`); contracts.write_json_string(&b, chain_id)
	strings.write_string(&b, `","project_id":"`); contracts.write_json_string(&b, project_id)
	strings.write_string(&b, `"}`)
	return strings.to_string(b), true, {}
}

// sandbox_access_lookup_for_bridge answers the bridge's remembered-decision
// lookup: the instance must run on the calling bridge of the same owner; the
// chain-scoped decision wins over the project-scoped one; revoked ones never match.
// The bridge verifies grant_mac against the row's scope, chain and project.
sandbox_access_lookup_for_bridge :: proc(service: ^Agent_Service, owner: domain.User_ID, bridge_id, instance_id, resource, target_key: string) -> (string, bool, domain.Domain_Error) {
	if service == nil || service.agents == nil || service.sandbox_access == nil do return "", false, domain.domain_error(.Internal_Error, "sandbox access decisions are not configured")
	if !domain.sandbox_access_resource_valid(resource) do return "", false, domain.domain_error(.Validation_Failed, "resource must be host, service or browser")
	if !domain.sandbox_access_target_key_valid(target_key) do return "", false, domain.domain_error(.Validation_Failed, "target_key must be 64 lowercase hex characters")
	if instance_id == "" do return "", false, domain.domain_error(.Validation_Failed, "agent_instance_id is required")
	inst, found, ierr := sandbox_access_bridge_instance(service, owner, bridge_id, instance_id)
	if !found do return "", false, ierr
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
	strings.write_string(&b, `","chain_id":"`); contracts.write_json_string(&b, hit.chain_id if got else "")
	strings.write_string(&b, `","project_id":"`); contracts.write_json_string(&b, hit.project_id if got else "")
	strings.write_string(&b, `","grant_mac":"`); contracts.write_json_string(&b, hit.grant_mac if got else "")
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

// sandbox_access_write_revoke_event records ONE boundary_access/revoked audit
// row for a user revocation (no detail: the hub has no sealed target to write,
// and it never sees the plaintext). The bridge still emits its own `revoked`
// event for every open stream it resets. A failed write is not fatal: the
// revocation itself is already committed.
@(private = "file")
sandbox_access_write_revoke_event :: proc(service: ^Agent_Service, d: domain.Sandbox_Access_Decision) {
	if service.sandbox_events == nil do return
	ms, ok := platform.rfc3339_to_unix_ms(d.revoked_at)
	if !ok do ms = time.time_to_unix_nano(time.now()) / 1_000_000
	_, _ = iface.sandbox_event_insert_batch(service.sandbox_events, []domain.Sandbox_Event{{
		bridge_id = SANDBOX_ACCESS_REVOKE_EVENT_BRIDGE_ID, agent_instance_id = "",
		chain_id = d.chain_id, project_id = d.project_id,
		kind = "boundary_access", decision = "revoked", detail_sealed = "", count = 1,
		ts_ms = ms, received_at = ms,
	}})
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
	sandbox_access_write_revoke_event(service, d)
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
