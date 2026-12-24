package main

// Agent API v2 (see docs/agent-api-redesign.md).
//
// One flat `agent.<domain>.<verb>` method namespace, routed by a SINGLE pure
// table (`bridge_agent_route`) instead of the old three near-identical relay
// procs (agent-actions envelope / admin raw-REST / instance-lifecycle raw-REST).
//
// Each method resolves to a Bridge_Agent_Route describing HOW the bridge fulfils
// it:
//   .Envelope  POST /api/v1/agent-actions/... with {method, agent_instance_id,
//              params} (the hub reads the caller from the instance token).
//   .Raw       direct REST call (method+path) with the instance token header;
//              params become the body for writes, query already baked into path.
//   .Local     served by the bridge itself with NO hub round-trip (e.g. the
//              bridge.list self row).
//
// Auth invariant (unchanged): agent token in -> bridge authenticates + strips ->
// forwards to hub with the bridge token + X-Heimdall-Instance-Token. Agents
// never see a hub URL or hub token.

import contracts "odin_test:contracts"
import agentroute "odin_test:lib/agentroute"
import "core:strconv"
import "core:strings"
import httpc "odin_test:lib/httpc"
import jsonx "odin_test:lib/jsonx"
import vault "odin_test:lib/vault"

// The route table lives in src/lib/agentroute so ham-ctl direct mode shares
// it (docs/plans/external-agents.md section 11). These names keep the Bridge's
// existing call sites.
Bridge_Agent_Route_Kind :: agentroute.Route_Kind
Bridge_Agent_Route :: agentroute.Route
bridge_agent_route :: agentroute.route
bridge_agent_method_allowed :: agentroute.method_allowed
route_path :: agentroute.route_path
route_query :: agentroute.route_query
bridge_agent_route_target :: agentroute.route_target
bridge_agent_params_bool :: agentroute.params_bool
bridge_agent_instance_id :: agentroute.instance_id
bridge_agent_task_id :: agentroute.task_id
bridge_agent_rewrite_params :: agentroute.rewrite_params

// ---- local op handlers (bridge-served, no hub) --------------------------

// bridge_local_handle_agent_local_op fulfils .Local routes: bridge.list (merges
// Hub-registered bridges + this bridge's self row; direct bridge<->bridge peers
// were removed in favor of the star topology), Bridge-local recall and search,
// and the shell/vault/telemetry ops below.
bridge_local_handle_agent_local_op :: proc(request_id, op, params: string, rec: Bridge_Local_Agent_Token_Record, fetch: Bridge_Hub_Fetch = bridge_hub_http_send, timing: ^Recall_Timing = nil) -> string {
	if strings.has_prefix(op, "agent.topic.") do return bridge_topic_rpc(request_id, op, params, rec, fetch)
	if op == "bridge.list" {
		scope := strings.trim_space(bridge_local_extract_json_string(params, "scope", "all"))
		if scope == "" do scope = "all"

		b := strings.builder_make()
		strings.write_string(&b, "{\"scope\":\"")
		bridge_local_write_json_string(&b, scope)
		strings.write_string(&b, "\",\"bridges\":[")
		first := true

		// Hub-registered bridges (scope hub|all): relay GET /api/v1/bridges and
		// splice each row through, tagged origin=hub.
		if (scope == "hub" || scope == "all") && strings.trim_space(rec.instance_token) != "" {
			relay := bridge_local_relay_raw(.GET, route_path("api", "v1", "bridges"), nil, "", rec)
			if relay.ok && relay.status >= 200 && relay.status < 300 {
				for obj in bridge_agent_json_array_objects(bridge_agent_json_data_array(relay.body)) {
					if !first do strings.write_byte(&b, ',')
					first = false
					strings.write_string(&b, "{\"origin\":\"hub\",\"bridge\":")
					strings.write_string(&b, obj)
					strings.write_byte(&b, '}')
				}
			}
		}

		// Self (scope configured|all): served locally. Direct bridge<->bridge
		// peering was removed (star topology), so "configured" now returns just
		// this bridge's self row; hub-registered bridges come from the hub above.
		if scope == "configured" || scope == "all" {
			// self row
			if !first do strings.write_byte(&b, ',')
			first = false
			strings.write_string(&b, "{\"origin\":\"self\",\"daemon_id\":\"")
			bridge_local_write_json_string(&b, string(bridge_config.daemon_id))
			strings.write_string(&b, "\",\"local_endpoint_port\":")
			bridge_agent_write_int(&b, int(bridge_config.local_endpoint_port))
			strings.write_string(&b, "}")
		}

		strings.write_string(&b, "]}")
		return bridge_local_response_data(request_id, strings.to_string(b))
	}
	if strings.has_prefix(op, "run.") do return agent_run_rpc(request_id, op, params, rec)
	if op == "recall" do return bridge_agent_recall_rpc(request_id, params, rec, fetch, timing)
	if op == "search" do return bridge_agent_search_rpc(request_id, params, rec, fetch, timing)
	// Task System v2 lease verbs: enrich with git state, then relay to the hub
	// path the route table names (agent_taskv2_vcs.odin).
	if op == "lease.claim" do return bridge_agent_lease_local_rpc(request_id, "agent.lease.claim", route_path("api", "v1", "agent-actions", "lease", "claim"), params, rec, fetch)
	if op == "lease.next" do return bridge_agent_lease_local_rpc(request_id, "agent.lease.next", route_path("api", "v1", "agent-actions", "lease", "next"), params, rec, fetch)
	if op == "lease.submit" do return bridge_agent_lease_local_rpc(request_id, "agent.lease.submit", route_path("api", "v1", "agent-actions", "lease", "submit"), params, rec, fetch)
	if op == "lease.handoff" do return bridge_agent_lease_local_rpc(request_id, "agent.lease.handoff", route_path("api", "v1", "agent-actions", "lease", "handoff"), params, rec, fetch)
	if op == "lease.switch" do return bridge_agent_lease_local_rpc(request_id, "agent.lease.switch", route_path("api", "v1", "agent-actions", "lease", "switch"), params, rec, fetch)
	if op == "lease.withdraw" do return bridge_agent_lease_local_rpc(request_id, "agent.lease.withdraw", route_path("api", "v1", "agent-actions", "lease", "withdraw"), params, rec, fetch)
	if op == "vault.status" {
		status := bridge_vault_status()
		status_str := bridge_vault_status_string(status)
		_, permissions_valid, key_length := bridge_vault_key_status()
		out := Bridge_Agent_Vault_Status{
			status = status_str, vault_status = status_str, configured = status != .Not_Enrolled,
			permissions_valid = permissions_valid, key_length = key_length,
		}
		bridge_agent_vault_status_metadata(&out)
		data, _ := vault.wire_encode(out, context.temp_allocator)
		return bridge_local_response_data(request_id, data)
	}
	if op == "vault.seal" || op == "vault.open" || op == "vault.call" do return bridge_agent_vault_rpc(request_id, op, params, rec)
	if op == "shell.start" do return bridge_agent_shell_start_rpc(request_id, params, rec)
	if op == "shell.set_port" do return bridge_agent_shell_set_port_rpc(request_id, params, rec)
	if op == "app.seal" do return bridge_agent_app_seal_rpc(request_id, params)
	if op == "telemetry.agents_count" {
		json := bridge_telemetry_agents_count_json()
		defer delete(json)
		return bridge_local_response_data(request_id, json)
	}
	return bridge_local_response_error(request_id, "bad_request", strings.concatenate({"unknown local op: ", op}))
}

// bridge_agent_write_int formats n straight into the builder. Allocates nothing:
// the digits land in a stack buffer that dies with the call, so there is no
// ownership question for a caller to get wrong. This is the right helper for the
// overwhelmingly common case of splicing an int into JSON being built.
//
// It replaces the old bridge_agent_itoa, whose ownership depended on its VALUE
// (the literal "0" for n == 0, a strings.clone otherwise), which made every
// possible caller wrong: dropping the result leaked for n != 0, and deleting it
// was a bad free for n == 0 -- and n == 0 is the most common exit code there is.
bridge_agent_write_int :: proc(b: ^strings.Builder, n: int) {
	buf: [24]byte
	strings.write_string(b, strconv.write_int(buf[:], i64(n), 10))
}

// bridge_agent_itoa_buf formats n into the CALLER-SUPPLIED buffer and returns a
// slice of it. The result is never owned by the callee and must never be freed by
// the caller; it stays valid exactly as long as buf does. Use this when the digits
// are needed as a string rather than written to a builder. buf should be >= 24
// bytes to hold any i64 with sign.
bridge_agent_itoa_buf :: proc(buf: []byte, n: int) -> string {
	return strconv.write_int(buf, i64(n), 10)
}

// bridge_agent_json_data_array returns the raw text of the top-level "data"
// array from a hub list response ({"data":[...],...}); "" if absent.
bridge_agent_json_data_array :: proc(body: string) -> string {
	key := "\"data\""
	idx := strings.index(body, key)
	if idx < 0 do return ""
	rest := body[idx + len(key):]
	lb := strings.index_byte(rest, '[')
	if lb < 0 do return ""
	depth := 0
	in_str := false
	esc := false
	for i := lb; i < len(rest); i += 1 {
		ch := rest[i]
		if in_str {
			if esc { esc = false; continue }
			if ch == '\\' { esc = true; continue }
			if ch == '"' do in_str = false
			continue
		}
		if ch == '"' { in_str = true; continue }
		if ch == '[' do depth += 1
		if ch == ']' { depth -= 1; if depth == 0 do return rest[lb:i + 1] }
	}
	return ""
}

// bridge_agent_json_array_objects splits a JSON array's top-level object elements
// into a slice of their raw {..} texts.
bridge_agent_json_array_objects :: proc(array: string) -> []string {
	out := make([dynamic]string)
	depth := 0
	in_str := false
	esc := false
	start := -1
	for i := 0; i < len(array); i += 1 {
		ch := array[i]
		if in_str {
			if esc { esc = false; continue }
			if ch == '\\' { esc = true; continue }
			if ch == '"' do in_str = false
			continue
		}
		if ch == '"' { in_str = true; continue }
		if ch == '{' { if depth == 0 do start = i; depth += 1; continue }
		if ch == '}' { depth -= 1; if depth == 0 && start >= 0 { append(&out, array[start:i + 1]); start = -1 } }
	}
	return out[:]
}

// bridge_vault_reset_response performs a vault reset for `ham-bridge vault reset`
// (the user, on this machine; no agent or Hub path reaches it): it purges the
// keyring and deletes the identity key, so the bridge reports not_enrolled and must
// be enrolled (approved by a human) again before it is trusted with a keyring. The
// hub learns the new state from the next heartbeat.
bridge_vault_reset_response :: proc(request_id: string, purge_cache := bridge_vault_purge_dir) -> string {
	if !bridge_vault_reset(purge_cache) {
		return bridge_local_response_error(request_id, "cache_cleanup_failed",
			"vault reset could not remove the sealed recall cache. Retry after fixing local storage access.")
	}
	data, _ := vault.wire_encode(Bridge_Agent_Vault_Op_Result{ok = true, status = bridge_vault_status_string()}, context.temp_allocator)
	return bridge_local_response_data(request_id, data)
}

// Typed agent.vault.* answers (json.marshal).
Bridge_Agent_Vault_Status :: struct {
	status:            string,
	vault_status:      string,
	configured:        bool,
	permissions_valid: bool,
	key_length:        int,
	// Public keyring metadata, present while the bridge holds a keyring. ham-ctl
	// builds its delegated keyring from these; they are not secret (every token
	// carries vault_id and epoch).
	user_id:           string `json:"user_id,omitempty"`,
	vault_id:          string `json:"vault_id,omitempty"`,
	current_epoch:     u32 `json:"current_epoch,omitempty"`,
}

// bridge_agent_vault_status_metadata fills the public keyring metadata, or leaves
// it empty when no keyring is held.
bridge_agent_vault_status_metadata :: proc(out: ^Bridge_Agent_Vault_Status, read_keyring: Agent_Vault_Keyring_Reader = bridge_read_vault_keyring) {
	kr, ok := read_keyring()
	defer vault.keyring_wipe(&kr)
	if !ok || !vault.keyring_validate(&kr) do return
	buf: [vault.VAULT_ID_HEX_CHARS]byte
	out.user_id = strings.clone(vault.keyring_user_id(&kr), context.temp_allocator)
	out.vault_id = strings.clone(vault.vault_id_hex(kr.vault_id, buf[:]), context.temp_allocator)
	out.current_epoch = kr.current_epoch
}

Bridge_Agent_Vault_Op_Result :: struct {
	ok:     bool,
	status: string,
}

