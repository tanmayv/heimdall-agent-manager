package contracts

// Bridge -> Hub (hub-runtime WebSocket): Agent_Roster_Loss_Frame (REQ-HP-4
// follow-up). The bridge's hosted pass found that run run_count of
// agent_instance_id is gone: absent from a complete pty-host roster and its OS
// identity confirmed gone, with no daemon tombstone (so there is no exit code
// the Hub would accept as process_exit evidence).
//
// The frame is a HINT, never evidence. The Hub only runs its existing
// generation-bound instance probe (INSTANCE_PROBE_COMMAND) for that instance
// now, instead of waiting until something else asks; only the probe's answer
// can make the instance terminal (missing_from_pty_roster / orphan_reaped).
// The Hub ignores a hint from a bridge that does not own the instance, for a
// run_count that is not the row's current one, or for a row that is already
// terminal or still launching, and rate-limits repeats per instance and run.
//
// The bridge sends it once per lost run (the run's exit_reported fence) and
// keeps it in memory while the hub socket is down; a bridge restart loses a
// pending hint, which leaves the Hub's ordinary probes to resolve the run.
// No UI mirror: the frame never leaves the bridge connection.
AGENT_ROSTER_LOSS_FRAME :: "agent_roster_loss"

// Bounds the Hub applies before reading a hint (the bridge never exceeds them).
AGENT_ROSTER_LOSS_FRAME_MAX_BYTES :: 1024
AGENT_ROSTER_LOSS_INSTANCE_ID_MAX :: 128

Agent_Roster_Loss_Frame :: struct {
	type:              string `json:"type"`, // AGENT_ROSTER_LOSS_FRAME
	agent_instance_id: string `json:"agent_instance_id"`,
	run_count:         int    `json:"run_count"`,
}
