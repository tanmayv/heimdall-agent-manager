package contracts

// force_reset_agent kills an instance's process by instance id, whatever run it
// belongs to, proves it is gone and clears the Bridge's records of it. Unlike
// stop_agent it needs no probe, pid or run fence, so it also works on the
// mismatched process those fences refuse. A receipt is sent only with proof.
BRIDGE_FEATURE_FORCE_RESET_AGENT_V1 :: "force_reset_agent_v1"
FORCE_RESET_AGENT_COMMAND :: "force_reset_agent"
FORCE_RESET_KILLED :: "killed"
FORCE_RESET_ALREADY_ABSENT :: "already_absent"

Force_Reset_Agent_Command :: struct {
	type:             string `json:"type"`,
	protocol_version: int `json:"protocol_version"`,
	message_id:       string `json:"message_id"`,
	command_id:       string `json:"command_id"`,
	payload:          Force_Reset_Agent_Payload `json:"payload"`,
}
Force_Reset_Agent_Payload :: struct {
	agent_instance_id: string `json:"agent_instance_id"`,
	// Newest run the Hub has opened. Not a fence on what is killed: once the
	// process is proven gone, a launch of this run or an older one is refused.
	run_count:         int `json:"run_count"`,
	reason:            string `json:"reason"`,
}
