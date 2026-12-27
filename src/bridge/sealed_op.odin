package main

// Sealed operations: a Hub command that runs, writes, deletes or approves something on
// this machine carries `sealed_op`, a vault-sealed document the user's unlocked device
// made for exactly this bridge process, operation and target:
//
//   {"bridge_id","session_id","kind","boot_id","nonce","timestamp","params":{...}}
//
// It gets the checks every enc_spec gets (current epoch, bridge_enc_spec_check_binding,
// bridge_enc_spec_check_fresh). `kind` is the command type and `session_id` the target
// the command names (a session, a blocker, a root), so a seal for one operation is never
// another. Handlers read their parameters from `params` only, never from the cleartext
// frame: the Hub relays the seal but cannot choose what it authorizes.
//
// bridge_command_authority is the audit surface: every Hub command type says whether it
// is read-only, sealed, or exempt (with the reason and the follow-up that owns it).

import "core:crypto"
import "core:encoding/json"
import "core:strings"
import contracts "odin_test:contracts"
import vault "odin_test:lib/vault"

SEALED_OP_FIELD :: contracts.SEALED_OP_FIELD
SEALED_OP_MAX :: contracts.SEALED_OP_MAX_BYTES

// bridge_sealed_op_open authenticates one sealed operation. On success params is the
// sealed `params` object (temp allocator); otherwise cause and message say why.
//
// same_target, when set, decides whether the sealed target names `target` (a directory
// sealed under another spelling of the same real path); otherwise they must be equal.
bridge_sealed_op_open :: proc(sealed, kind, target: string, kr: ^vault.Vault_Keyring, bridge_id, boot_id: string, now_ms: i64, same_target: proc(sealed_target, target: string) -> bool = nil) -> (params: json.Object, cause, message: string) {
	if sealed == "" do return nil, "invalid_vault_key", "unauthorized: this request must be sealed by your unlocked device"
	if kr == nil do return nil, "vault_locked", "unauthorized: vault locked"
	if len(sealed) > SEALED_OP_MAX || !vault.is_armored(sealed) do return nil, "invalid_vault_key", SEALED_MALFORMED
	if _, epoch, _, res := vault.envelope_header(sealed); res == .Ok && epoch < kr.current_epoch {
		return nil, "invalid_vault_key", "unauthorized: sealed with an old vault key; reload and retry"
	}
	text, opened := bridge_open_current_epoch_token(sealed, kr, context.temp_allocator)
	if !opened do return nil, "invalid_vault_key", "unauthorized: invalid vault seal"
	defer crypto.zero_explicit(raw_data(text), len(text))

	if strings.index_byte(text, 0) >= 0 do return nil, "invalid_vault_key", SEALED_MALFORMED
	parser := json.make_parser(transmute([]byte)text, .JSON, true, context.temp_allocator)
	value, parse_err := json.parse_value(&parser)
	if parse_err != nil || parser.curr_token.kind != .EOF do return nil, "invalid_vault_key", SEALED_MALFORMED
	doc, is_object := value.(json.Object)
	if !is_object || len(doc) != 7 do return nil, "invalid_vault_key", SEALED_MALFORMED
	text_of :: proc(o: json.Object, name: string) -> (string, bool) {
		s, ok := o[name].(json.String)
		return string(s), ok
	}
	spec: Bridge_Shell_Enc_Spec
	nonce: string
	ok1, ok2, ok3, ok4, ok5: bool
	spec.bridge_id, ok1 = text_of(doc, "bridge_id")
	spec.session_id, ok2 = text_of(doc, "session_id")
	spec.kind, ok3 = text_of(doc, "kind")
	spec.boot_id, ok4 = text_of(doc, "boot_id")
	nonce, ok5 = text_of(doc, "nonce")
	timestamp, has_ts := doc["timestamp"].(json.Integer)
	params, is_object = doc["params"].(json.Object)
	if !(ok1 && ok2 && ok3 && ok4 && ok5 && has_ts && is_object) do return nil, "invalid_vault_key", SEALED_MALFORMED

	if same_target != nil && spec.session_id != "" && spec.session_id != target && same_target(spec.session_id, target) do spec.session_id = target
	if bind_err := bridge_enc_spec_check_binding(spec, bridge_id, target, kind, boot_id); bind_err != "" do return nil, "invalid_vault_key", bind_err
	if fresh_err := bridge_enc_spec_check_fresh(i64(timestamp), nonce, now_ms); fresh_err != "" do return nil, "invalid_vault_key", fresh_err
	return params, "", ""
}

// bridge_sealed_op_from_frame opens the frame's sealed_op against this bridge's live
// keyring, id and boot id.
bridge_sealed_op_from_frame :: proc(text, kind, target: string, same_target: proc(sealed_target, target: string) -> bool = nil) -> (params: json.Object, cause, message: string) {
	sealed := extract_json_string(text, SEALED_OP_FIELD, "", context.temp_allocator)
	if sealed == "" do return bridge_sealed_op_open("", kind, target, nil, "", "", 0)
	status, kr := bridge_vault_status_and_key()
	defer vault.keyring_wipe(&kr)
	return bridge_sealed_op_open(sealed, kind, target, &kr if status == .Unlocked else nil, bridge_config.daemon_id, bridge_unseal_boot_id(), bridge_now_unix_ms(), same_target)
}

// bridge_sealed_same_dir: a sealed directory names the canonical `target` when its
// real path (symlinks resolved, as bridge_fs_effective_root does) is that target.
bridge_sealed_same_dir :: proc(sealed_target, target: string) -> bool {
	canonical := bridge_fs_canonicalize_existing(sealed_target)
	defer delete(canonical)
	return canonical != "" && canonical == target
}

// SEALED_MALFORMED is the refusal for a seal that opens but lacks a required parameter.
SEALED_MALFORMED :: "unauthorized: malformed sealed request"

// bridge_sealed_has reports whether every named parameter is present in the seal.
bridge_sealed_has :: proc(params: json.Object, names: ..string) -> bool {
	if params == nil do return false
	for name in names do if name not_in params do return false
	return true
}

sealed_text :: proc(params: json.Object, name: string) -> (string, bool) {
	s, ok := params[name].(json.String)
	return string(s), ok
}

sealed_bool :: proc(params: json.Object, name: string) -> (bool, bool) {
	b, ok := params[name].(json.Boolean)
	return bool(b), ok
}

sealed_int :: proc(params: json.Object, name: string) -> (i64, bool) {
	n, ok := params[name].(json.Integer)
	return i64(n), ok
}

// sealed_texts reads an array of strings; ok is false when any element is not a string.
sealed_texts :: proc(params: json.Object, name: string) -> (out: []string, ok: bool) {
	arr, is_array := params[name].(json.Array)
	if !is_array do return nil, false
	list := make([]string, len(arr), context.temp_allocator)
	for v, i in arr {
		s, is_text := v.(json.String)
		if !is_text do return nil, false
		list[i] = string(s)
	}
	return list, true
}

// The reason a read-only command may still spawn: the bridge's own fixed git read.
READ_ONLY_GIT :: "fixed read-only git invocation"

Bridge_Command_Authority :: enum {
	Unknown,
	Read_Only, // reads, acks, stream plumbing or in-memory signals; no spawn, write, delete or approval
	Sealed,    // requires sealed_op (or its own enc_spec / sealed field) from the user's device
	Pinned,    // spawns only a program, package and arguments compiled or bundled into this bridge; the frame picks only which registered provider
	Exempt,    // spawns or writes without a device seal today; the reason names its owner
}

// SEALED_OP_COMMANDS need a sealed_op (this file); sealed_op_test.odin sends each one
// unsealed through the real dispatcher and expects a refusal.
SEALED_OP_COMMANDS :: [?]string{
	"permission_decision", "browser_config", "bridge_uninstall", "bridge_restart",
	"fs_make_dir", "fs_create_file", "fs_write_file", "fs_batch_write", "fs_move", "fs_delete",
	"vcs_stage", "vcs_unstage", "vcs_revert", "vcs_save_file", "vcs_commit", "vcs_upload", "vcs_push", "vcs_sync", "vcs_pull",
	"lsp_start", "shell_set_port", "auto_update_config",
}

// bridge_command_authority classifies every Hub command type. A new command must be
// added here (test_hub_command_authority_covers_every_command in sealed_op_test.odin fails otherwise); a command that spawns,
// writes, deletes or approves must be Sealed, or Exempt with a reason and an owner.
bridge_command_authority :: proc(command_type: string) -> (authority: Bridge_Command_Authority, reason: string) {
	for c in SEALED_OP_COMMANDS do if c == command_type do return .Sealed, "sealed_op"
	switch command_type {
	// F1: sealed_op (this file).
	// Earlier seals: shell enc_spec, sealed PTY input, app grants and inputs, provider
	// profiles, voice secrets, relayed agent runs, the unseal key exchange.
	case "shell_start", "shell_pty_input", "agent_pty_input", "app_grant_op", "app_prepare", "app_start", "app_run_input",
	     "app_volume_delete", "app_purge_log", "provider_profile_op", "voice_secret_put", "agent_run_start", "bridge_unseal":
		return .Sealed, "own seal"
	case "mcp_transform":
		// Runs nothing; reads or seals vault content only for a job an approved device
		// signed a scoped connector consent for (vault.control_job_verify).
		return .Sealed, "own seal: device-signed connector consent"
	case "provider_extension_install":
		// The bridge's bundled extension, registered with the locally resolved provider
		// CLI (bridge_extension_ensure); a frame names only a registered provider.
		return .Pinned, "bundled extension, local provider binary"
	case "install_acp_adapter":
		// The compiled ACP package at its compiled version (acp_adapter_install).
		return .Pinned, "compiled ACP adapter package"
	case "launch_agent", "start_agent", "launch_provider_test", "wake_agent":
		return .Exempt, "residual risk: Hub chooses which agent runs and its permission mode; program and argv are pinned (F4)"
	case "bridge_update":
		// Upgrades only; an older release needs the bridge_update_downgrade seal below.
		return .Exempt, "F3: signed release required; residual risk: the Hub chooses when to upgrade"
	case BRIDGE_UPDATE_DOWNGRADE_KIND:
		// Not a frame type: the seal kind a bridge_update to an older release must carry
		// (bridge_update_authorize in hub_runtime_client.odin).
		return .Sealed, "sealed_op: downgrade to the sealed version"
	case "taskv2_merge_worktree":
		return .Exempt, "Hub automation without a browser (task merge-back); residual risk"
	case contracts.SKILLS_SYNC_FRAME:
		// Live skill sync (skill_sync.odin): ids only. The bridge refetches each
		// instance's own manifest and writes only under its provider skills dir,
		// with the launch's sealing rules; nothing is spawned.
		return .Exempt, "residual risk: Hub chooses when running instances refetch their skills; content stays vault-sealed and paths are bridge-chosen"
	case "set_telemetry":
		// Turning telemetry off needs nothing; turning it on follows the account
		// switch, relayed at every connect, so a per-boot seal cannot carry it.
		// Metrics go only to the user's own Hub. Deferred by decision (F9).
		return .Exempt, "residual risk: account telemetry switch"
	case "shell_restart", "context_window_op", contracts.BRIDGE_EMBEDDING_CONFIG_COMMAND,
	     "provider_discover", "provider_models_discover", "app_release", "app_registry", "app_prepare_status", "force_reset_agent", "stop_agent",
	     "shell_kill", "shell_signal", "agent_run_kill", "agent_run_background", "lsp_stop", "lsp_send",
	     "speech_transcribe", "speech_synthesize", "voice_test", "event_deliver", "bot_deliver",
	     "notify_agent_message", "notify_task_nudge", "notify_title_nudge", "notify_artifact_mention", "task_status_changed_notify",
	     "acp_send_now_batch", "agent_turn_cancel", "agent_turn_cancel_expected":
		return .Exempt, "residual risk: Hub-driven lifecycle, discovery, notices or traffic to an already sealed process; no program or path chosen by the Hub"
	case "tunnel_open":
		return .Exempt, "residual risk: reaches the sealed session port; bridge-owned ports are refused"
	case "bridge_heartbeat_ack", "agent_instance_status_ack", "connection_replaced", "protocol_error",
	     "provider_catalog", "provider_catalog_version", "bridge_enrollment_result", "bot_delivery_report_ack",
	     "instance.probe", "get_agent_pane", "capture_agent_pane", "acp_inputs_read",
	     "agent_run_status", "agent_run_log", "agent_run_wait_wake", "agent_run_exited_ack", "app_status",
	     "shell_pty_resize", "agent_pty_resize", "shell_list", "shell_logs", "shell_capture", "shell_get_pane",
	     "shell_stream_attach", "shell_stream_detach", "tool_stream_batch", "tool_stream_attach", "tool_stream_detach",
	     "tunnel_data", "tunnel_close", "proxy_data", "proxy_close", "task_chain_search",
	     "session_projects", "validate_project_path", "fs_list_dir", "fs_stat", "fs_read_file", "fs_find_files", "fs_grep",
	     "agent_run_dir_list", "agent_run_dir_read":
		return .Read_Only, ""
	case "vcs_capabilities", "vcs_status", "vcs_files", "vcs_diff", "vcs_log", "vcs_commit_diff", "vcs_workspaces", "vcs_show_file":
		return .Read_Only, READ_ONLY_GIT
	case "delivery_query", "delivery_probe":
		// Reads by SHA, fetches into the repo's own remote-tracking refs, and a push
		// --dry-run; the Hub names a repo id, never a path or a program.
		return .Read_Only, READ_ONLY_GIT
	}
	return .Unknown, ""
}
