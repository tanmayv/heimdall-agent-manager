package contracts

import "core:encoding/json"
import "core:fmt"
import "core:strings"

// Cross-bridge agent runs (`ham-ctl shell run --bridge <other>`), Phase 3 of the
// agent-only shell redesign (design artifact art_18eee3f2f229fe9b, §2.3 B and §2.4).
//
// The CALLER bridge (where the agent lives) asks the Hub over REST; the Hub checks
// ownership and forwards one of the commands below to the TARGET bridge over its WS,
// waiting for the reply (bridge_command_send_runtime_wait). The Hub keeps NO state
// and writes NO row: a run id names its own bridge (run_<bridge_hex16>_<rand12>), and
// the target bridge owns the run.
//
// When a relayed run ends, the target bridge sends AGENT_RUN_EXITED_FRAME through its
// durable exit outbox. The Hub resolves the agent's host bridge, pushes
// AGENT_RUN_WAIT_WAKE_COMMAND there (fire-and-forget, wakes a foreground waiter) and,
// when the run notifies on exit, routes a durable DELIVERY_NOTICE_SHELL_RUN notice.

AGENT_RUN_START_COMMAND      :: "agent_run_start"
AGENT_RUN_STATUS_COMMAND     :: "agent_run_status"
AGENT_RUN_LOG_COMMAND        :: "agent_run_log"
AGENT_RUN_KILL_COMMAND       :: "agent_run_kill"
AGENT_RUN_BACKGROUND_COMMAND :: "agent_run_background"
AGENT_RUN_WAIT_WAKE_COMMAND  :: "agent_run_wait_wake"
AGENT_RUN_RESULT_FRAME       :: "agent_run_result"
AGENT_RUN_EXITED_FRAME       :: "agent_run_exited"
// Hub -> target bridge: the exit report was handled (wake pushed and, when asked, the
// notice committed) or will never be accepted. Only then may the target drop it.
AGENT_RUN_EXITED_ACK_COMMAND :: "agent_run_exited_ack"

// The enc_spec `kind` binding of a relayed start (its session_id is the run id).
AGENT_RUN_ENC_SPEC_KIND :: "agent_run"

AGENT_RUN_ID_PREFIX :: "run_"

// Every status a run can end in (plus "running"). Frames naming anything else are refused.
AGENT_RUN_STATUSES :: [?]string{"running", "exited", "killed", "timed_out", "failed", "failed_bridge_restart"}

agent_run_status_known :: proc(status: string) -> bool {
	for s in AGENT_RUN_STATUSES do if s == status do return true
	return false
}

@(private = "file")
_agent_run_is_hex :: proc(s: string) -> bool {
	for i in 0 ..< len(s) {
		c := s[i]
		if !((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f')) do return false
	}
	return true
}

// agent_run_bridge_hex returns the 16-hex routing key of a bridge id. Real bridge ids
// are brg_<hex16> and map to their own hex; anything else (test ids) maps to a stable
// FNV-1a hash so ids stay well-formed. Allocated in `allocator`.
agent_run_bridge_hex :: proc(bridge_id: string, allocator := context.allocator) -> string {
	id := strings.trim_space(bridge_id)
	hex := strings.trim_prefix(id, "brg_")
	if len(hex) == 16 && _agent_run_is_hex(hex) do return strings.clone(hex, allocator)
	h: u64 = 0xcbf29ce484222325
	for i in 0 ..< len(id) {
		h ~= u64(id[i])
		h *= 0x100000001b3
	}
	return fmt.aprintf("%016x", h, allocator = allocator)
}

// agent_run_id_bridge_hex validates a run id and returns the bridge hex it routes to
// (a slice of run_id). ok=false for anything that is not run_<hex16>_<hex12>, which
// also guarantees a run id is safe to put in a path, a URL segment or a file name.
agent_run_id_bridge_hex :: proc(run_id: string) -> (hex: string, ok: bool) {
	if len(run_id) != len(AGENT_RUN_ID_PREFIX) + 16 + 1 + 12 do return "", false
	if !strings.has_prefix(run_id, AGENT_RUN_ID_PREFIX) do return "", false
	rest := run_id[len(AGENT_RUN_ID_PREFIX):]
	if rest[16] != '_' do return "", false
	if !_agent_run_is_hex(rest[:16]) || !_agent_run_is_hex(rest[17:]) do return "", false
	return rest[:16], true
}

// agent_run_id_routes_to: the run id is well formed and names bridge_id.
agent_run_id_routes_to :: proc(run_id, bridge_id: string) -> bool {
	hex, ok := agent_run_id_bridge_hex(run_id)
	if !ok do return false
	want := agent_run_bridge_hex(bridge_id, context.temp_allocator)
	return hex == want
}

// Agent_Run_Command is every Hub -> target bridge agent_run_* command. agent_instance_id
// is ALWAYS the authenticated caller (the Hub fills it from the instance token, never
// from the request body); the target bridge refuses a run that belongs to another agent.
// `timeout_ms` is not a member: the Hub stamps its own wait there
// (runtime_command_with_timeout), so the run's own cap travels as run_timeout_ms.
Agent_Run_Command :: struct {
	type:              string `json:"type"`,
	command_id:        string `json:"command_id"`,
	run_id:            string `json:"run_id"`,
	agent_instance_id: string `json:"agent_instance_id"`,
	// start
	enc_spec:          string `json:"enc_spec,omitempty"`,
	label:             string `json:"label,omitempty"`,
	background:        bool   `json:"background,omitempty"`,
	run_timeout_ms:    i64    `json:"run_timeout_ms,omitempty"`,
	// log
	tail:              int    `json:"tail,omitempty"`,
	threshold:         int    `json:"threshold,omitempty"`,
	offset:            int    `json:"offset,omitempty"`,
	limit:             int    `json:"limit,omitempty"`,
	grep:              string `json:"grep,omitempty"`,
}

// Agent_Run_Start_Body is POST /api/v1/bridges/{bridge_id}/agent-runs. cmd and cwd
// travel only inside enc_spec, sealed by the caller bridge for the target bridge.
Agent_Run_Start_Body :: struct {
	run_id:         string `json:"run_id"`,
	enc_spec:       string `json:"enc_spec"`,
	label:          string `json:"label,omitempty"`,
	background:     bool   `json:"background,omitempty"`,
	run_timeout_ms: i64    `json:"run_timeout_ms,omitempty"`,
}

// Agent_Run_Enc_Spec is the sealed start spec (the target decodes it with
// bridge_shell_parse_enc_spec): cmd/cwd bound to target bridge, run id, kind and the
// target's current boot id, plus a fresh nonce and timestamp.
Agent_Run_Enc_Spec :: struct {
	cmd:        string,
	cwd:        string,
	timestamp:  i64,
	nonce:      string,
	bridge_id:  string,
	session_id: string,
	kind:       string,
	boot_id:    string,
}

// Agent_Run_Exited_Wire is the target bridge's exit report. notify_on_exit says the
// agent asked to be told (background, or a foreground wait that was released); remote
// says the run was started through the Hub relay (only those are sent to the Hub).
Agent_Run_Exited_Wire :: struct {
	type:              string      `json:"type"`,
	run_id:            string      `json:"run_id"`,
	session_id:        string      `json:"session_id"`,
	bridge_id:         string      `json:"bridge_id"`,
	agent_instance_id: string      `json:"agent_instance_id"`,
	status:            string      `json:"status"`,
	exit_code:         Maybe(int)  `json:"exit_code,omitempty"`,
	finished_unix_ms:  i64         `json:"finished_unix_ms"`,
	notify_on_exit:    bool        `json:"notify_on_exit"`,
	remote:            Maybe(bool) `json:"remote,omitempty"`,
}

// Agent_Run_Result_Wire is the target bridge's answer to every Agent_Run_Command
// (AGENT_RUN_RESULT_FRAME): data on success, else error {code, cause, message}, where
// code is an Error_Code name and cause the target's own local code.
Agent_Run_Result_Wire :: struct {
	type:       string                        `json:"type"`,
	command_id: string                        `json:"command_id"`,
	ok:         bool                          `json:"ok"`,
	data:       json.Value                    `json:"data,omitempty"`,
	error:      Maybe(Agent_Run_Result_Error) `json:"error,omitempty"`,
}

Agent_Run_Result_Error :: struct {
	code:    string `json:"code"`,
	cause:   string `json:"cause"`,
	message: string `json:"message"`,
}

// Agent_Run_Exited_Ack_Wire is the Hub's acknowledgement of one agent_run_exited
// report (AGENT_RUN_EXITED_ACK_COMMAND). The target bridge keeps the report on disk
// and re-sends it until this arrives, so a report the Hub could not apply (a failed
// notice write, a crash, a dropped socket) is never lost.
Agent_Run_Exited_Ack_Wire :: struct {
	type:       string `json:"type"`,
	command_id: string `json:"command_id"`,
	run_id:     string `json:"run_id"`,
}

// Agent_Run_Wait_Wake_Wire is the Hub -> caller bridge push for a finished relayed run.
// It carries no command_id answer: it is fire-and-forget, and the caller's 15s status
// poll covers a lost frame.
Agent_Run_Wait_Wake_Wire :: struct {
	type:              string     `json:"type"`,
	command_id:        string     `json:"command_id"`,
	run_id:            string     `json:"run_id"`,
	agent_instance_id: string     `json:"agent_instance_id"`,
	target_bridge_id:  string     `json:"target_bridge_id"`,
	status:            string     `json:"status"`,
	exit_code:         Maybe(int) `json:"exit_code,omitempty"`,
}
