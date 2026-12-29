package mcp

import "core:strings"
import vault "odin_test:lib/vault"

// REQ-NMU-5/6 (incident U1): a device-mode request that cannot be decrypted says
// what actually happened instead of a bare decryption_unavailable. Each text is
// "<code>: <plain reason>; <one next step>", fixed words only: never a payload,
// a bridge's log text or a sealed value.
MCP_DEVICE_TIMEOUT :: "device_timeout: your Ninjy bridge did not answer in time; retry"
MCP_DEVICE_TIMEOUT_BROWSER :: "device_timeout: your unlocked Ninjy browser did not answer in time; retry"
MCP_NO_ELIGIBLE_DEVICE :: "no_eligible_device: no unlocked Ninjy bridge or browser is online to decrypt this; unlock Ninjy on one of your devices, then retry"
MCP_OWNER_JOB_LIMIT :: "owner_job_limit: too many of your requests are already waiting for your devices; retry in a few seconds"
MCP_HUB_JOB_LIMIT :: "hub_busy: the hub has too many requests waiting for devices; retry in a few seconds"
// One text per word of the bridge's signed refusal (vault.Control_Refusal_Reason).
MCP_BRIDGE_REFUSED_TEXT := [vault.Control_Refusal_Reason]string {
	.Vault_Locked     = "bridge_refused:vault_locked: your Ninjy bridge's vault is locked; unlock Ninjy on that machine, then retry",
	.Epoch_Floor      = "bridge_refused:epoch_floor: your Ninjy bridge has not caught up with a vault key change; unlock Ninjy on that machine again, then retry",
	.Resource_Address = "bridge_refused:resource_address: your Ninjy bridge does not accept this connection's address; reconnect the connector from your Ninjy site",
	.Not_Verified     = "bridge_refused:not_verified: your Ninjy bridge could not verify this connection's consent; reconnect the connector, then retry",
	.Transform_Failed = "bridge_refused:transform_failed: your Ninjy bridge could not decrypt these records; retry, and update the bridge if it keeps failing",
	.Deadline_Passed  = "bridge_refused:deadline_passed: your Ninjy bridge got the request after its time ran out; retry",
}

// device_failure_error names why a device job ended without an answer.
// Precedence: the cloud bridge's hint (C7b/REQ-NMU-4: what to do about the bridge
// that could still answer), then the latest bridge's signed refusal, then a bridge
// that was sent the job and stayed silent, then a registered browser that did not
// answer; with none of these, no device could decrypt at all. A bridge list that
// could not be read stays the bare decryption_unavailable (nothing is known).
device_failure_error :: proc(route:^Bridge_Route,hint:string,browser_registered:bool)->string {
	if hint!="" do return strings.concatenate({"decryption_unavailable: ",hint},context.temp_allocator)
	if route!=nil {
		if route.refused do return MCP_BRIDGE_REFUSED_TEXT[route.refusal]
		if route.n_tried>0 do return MCP_DEVICE_TIMEOUT
		if route.reason==.List_Failed do return "decryption_unavailable"
	}
	if browser_registered do return MCP_DEVICE_TIMEOUT_BROWSER
	return MCP_NO_ELIGIBLE_DEVICE
}

// device_begin_error is the text for a job worker_begin_status could not open.
device_begin_error :: proc(status:Worker_Begin_Status)->string {
	switch status {
	case .Owner_Limit: return MCP_OWNER_JOB_LIMIT
	case .Hub_Full:    return MCP_HUB_JOB_LIMIT
	case .Invalid:     return "result_too_large"
	case .Ok:
	}
	return ""
}

// device_error_timed_out: the error is a bridge that did not answer in time, or one
// that got the job after its deadline (recall words both as one retryable message).
device_error_timed_out :: proc(error:string)->bool {
	return strings.has_prefix(error,"device_timeout:") || error==MCP_BRIDGE_REFUSED_TEXT[.Deadline_Passed]
}

// device_error_message is the plain part of a device error ("" when error is not
// one of the texts above), for tools that keep their own code (recall).
device_error_message :: proc(error:string)->string {
	known:=strings.has_prefix(error,"bridge_refused:") || strings.has_prefix(error,"owner_job_limit: ") || strings.has_prefix(error,"hub_busy: ") || strings.has_prefix(error,"device_timeout: ") || strings.has_prefix(error,"no_eligible_device: ")
	if !known do return ""
	i:=strings.index(error,": ")
	if i<0 do return ""
	return error[i+2:]
}
