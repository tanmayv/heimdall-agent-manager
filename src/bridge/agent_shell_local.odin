package main

import "core:crypto"
import "core:strings"
import httpc "odin_test:lib/httpc"
import vault "odin_test:lib/vault"

// ── agent.shell.start (bridge-local) ────────────────────────────────────────
// `ham-ctl shell start` / `shell serve` from an agent. The agent sends cmd/cwd to
// its own bridge, which builds the start spec bound to the target (bridge id, a
// fresh session id, kind, the target's boot id, timestamp, nonce), seals it as a
// command and creates the session through the Hub with the agent's instance token.
// Agents never seal command specs and never hold the key. The target may be another
// bridge of the account (by user decision, like cross-bridge agent runs; agent
// roles and permissions will narrow this later).

Agent_Shell_Start_Params :: struct {
	bridge_id:         string,
	kind:              string,
	cmd:               string,
	cwd:               string,
	label:             string,
	server_port:       Maybe(u64),
	project_id:        string,
	chain_id:          string,
	agent_instance_id: string,
}

// Agent_Shell_Start_Spec is the sealed start spec (decoded by bridge_shell_parse_enc_spec).
Agent_Shell_Start_Spec :: struct {
	cmd:        string,
	cwd:        string,
	timestamp:  i64,
	nonce:      string,
	bridge_id:  string,
	session_id: string,
	kind:       string,
	boot_id:    string,
}

// Agent_Shell_Create_Body is POST /api/v1/bridges/<self>/shells; cmd and cwd travel
// only inside enc_spec.
Agent_Shell_Create_Body :: struct {
	kind:              string     `json:"kind"`,
	label:             string     `json:"label,omitempty"`,
	server_port:       Maybe(u64) `json:"server_port,omitempty"`,
	project_id:        string     `json:"project_id,omitempty"`,
	chain_id:          string     `json:"chain_id,omitempty"`,
	agent_instance_id: string     `json:"agent_instance_id,omitempty"`,
	session_id:        string     `json:"session_id"`,
	enc_spec:          string     `json:"enc_spec"`,
}

bridge_agent_shell_start_rpc :: proc(request_id, params: string, rec: Bridge_Local_Agent_Token_Record) -> string {
	in_: Agent_Shell_Start_Params
	if !vault.wire_decode(params, &in_) do return bridge_local_response_error(request_id, "bad_request", "invalid shell start params")
	target := in_.bridge_id if in_.bridge_id != "" else bridge_config.daemon_id
	if !agent_run_bridge_id_valid(target) do return bridge_local_response_error(request_id, "bad_request", "invalid bridge_id")
	if strings.trim_space(in_.kind) == "" do return bridge_local_response_error(request_id, "bad_request", "shell start requires a kind")
	boot, boot_error := agent_shell_target_boot_id(request_id, target, rec)
	if boot_error != "" do return boot_error
	random_bytes: [32]byte
	crypto.rand_bytes(random_bytes[:])
	session_id := strings.concatenate({"sh_", vault.hex_encode_lower(random_bytes[16:], context.temp_allocator)}, context.temp_allocator)
	spec_json, spec_ok := vault.wire_encode(Agent_Shell_Start_Spec{
		cmd = in_.cmd, cwd = in_.cwd, timestamp = agent_run_remote_backend.now_ms(),
		nonce = vault.hex_encode_lower(random_bytes[:16], context.temp_allocator),
		bridge_id = target, session_id = session_id, kind = in_.kind, boot_id = boot,
	}, context.temp_allocator)
	if !spec_ok do return bridge_local_response_error(request_id, "internal", "could not encode the start spec")
	defer crypto.zero_explicit(raw_data(spec_json), len(spec_json))
	sealed, sealed_ok := agent_run_remote_backend.seal(spec_json)
	if !sealed_ok do return bridge_local_response_error(request_id, "vault_locked", "vault is locked on this bridge; the session cannot be started")
	body := httpc.json_body(Agent_Shell_Create_Body{
		kind = in_.kind, label = in_.label, server_port = in_.server_port, project_id = in_.project_id,
		chain_id = in_.chain_id, agent_instance_id = in_.agent_instance_id, session_id = session_id, enc_spec = sealed,
	})
	path := [?]string{"api", "v1", "bridges", target, "shells"}
	reply := agent_run_remote_request(rec.instance_token, .POST, path[:], body = body)
	if !agent_run_remote_reply_ok(reply) do return agent_run_remote_error(request_id, reply)
	return bridge_local_response_data(request_id, reply.data)
}

// ── agent.shell.set_port (bridge-local) ─────────────────────────────────────
// `ham-ctl shell set-port` from an agent. The bridge that owns the session takes
// the port only from a sealed shell_set_port op (sealed_op.odin); the agent's own
// bridge builds and seals that op (bound to the session's bridge, its boot, a
// timestamp and nonce) and posts it with the agent's instance token.

Agent_Shell_Set_Port_Params :: struct {
	bridge_id:   string,
	session_id:  string,
	server_port: u64,
}

// Agent_Shell_Set_Port_Op is the sealed document bridge_sealed_op_open accepts.
Agent_Shell_Set_Port_Op :: struct {
	bridge_id:  string,
	session_id: string,
	kind:       string,
	boot_id:    string,
	nonce:      string,
	timestamp:  i64,
	params:     struct {
		server_port: u64,
	},
}

Agent_Shell_Set_Port_Body :: struct {
	server_port: u64    `json:"server_port"`,
	sealed_op:   string `json:"sealed_op"`,
}

bridge_agent_shell_set_port_rpc :: proc(request_id, params: string, rec: Bridge_Local_Agent_Token_Record) -> string {
	in_: Agent_Shell_Set_Port_Params
	if !vault.wire_decode(params, &in_) do return bridge_local_response_error(request_id, "bad_request", "invalid set-port params")
	target := in_.bridge_id if in_.bridge_id != "" else bridge_config.daemon_id
	if !agent_run_bridge_id_valid(target) do return bridge_local_response_error(request_id, "bad_request", "invalid bridge_id")
	if !agent_run_bridge_id_valid(in_.session_id) do return bridge_local_response_error(request_id, "bad_request", "invalid session_id")
	if in_.server_port == 0 || in_.server_port > 65535 do return bridge_local_response_error(request_id, "bad_request", "server_port must be 1-65535")
	boot, boot_error := agent_shell_target_boot_id(request_id, target, rec)
	if boot_error != "" do return boot_error
	random_bytes: [16]byte
	crypto.rand_bytes(random_bytes[:])
	op := Agent_Shell_Set_Port_Op{
		bridge_id = target, session_id = in_.session_id, kind = "shell_set_port", boot_id = boot,
		nonce = vault.hex_encode_lower(random_bytes[:], context.temp_allocator), timestamp = agent_run_remote_backend.now_ms(),
	}
	op.params.server_port = in_.server_port
	op_json, ok := vault.wire_encode(op, context.temp_allocator)
	if !ok do return bridge_local_response_error(request_id, "internal", "could not encode the set-port op")
	sealed, sealed_ok := agent_run_remote_backend.seal(op_json)
	if !sealed_ok do return bridge_local_response_error(request_id, "vault_locked", "vault is locked on this bridge; the port cannot be set")
	path := [?]string{"api", "v1", "shells", in_.session_id, "port"}
	reply := agent_run_remote_request(rec.instance_token, .POST, path[:], body = httpc.json_body(Agent_Shell_Set_Port_Body{server_port = in_.server_port, sealed_op = sealed}))
	if !agent_run_remote_reply_ok(reply) do return agent_run_remote_error(request_id, reply)
	return bridge_local_response_data(request_id, reply.data)
}

// agent_shell_target_boot_id returns the target bridge's boot id, or "" and a
// ready error response.
@(private = "file")
agent_shell_target_boot_id :: proc(request_id, target: string, rec: Bridge_Local_Agent_Token_Record) -> (boot: string, error_response: string) {
	if target == bridge_config.daemon_id {
		boot = bridge_unseal_boot_id()
		if boot == "" do return "", bridge_local_response_error(request_id, "vault_locked", "this bridge has no boot id yet; retry once it is unsealed")
		return boot, ""
	}
	boot_reply: Agent_Run_Remote_Reply
	boot, boot_reply = agent_run_remote_boot_id(rec.instance_token, target, true)
	if boot == "" do return "", agent_run_remote_error(request_id, boot_reply)
	return boot, ""
}
