package contracts

// Sandbox audit frame, bridge -> hub (docs/specs/sandboxed-agents.md §5.10):
//   {"type":"sandbox_event","entries":[{"agent_instance_id":"…","chain_id":"…",
//     "project_id":"…","kind":"capability_refused","decision":"refused",
//     "detail":"vault:v2:…"|"","count":N,"ts_ms":N}, …]}
// detail is sealed with the account keyring on the bridge, or empty; the hub
// drops any entry whose detail is plaintext. The bridge sends the frame only
// when the hub's bridge_ready carries BRIDGE_READY_SANDBOX_EVENTS (an older hub
// answers an unknown frame type with a fatal protocol_error).
SANDBOX_EVENT_FRAME_TYPE :: "sandbox_event"
BRIDGE_READY_SANDBOX_EVENTS :: "sandbox_events_v1"
SANDBOX_EVENT_MAX_ENTRIES :: 32
SANDBOX_EVENT_MAX_FRAME_BYTES :: 32 * 1024

// boundary_access approvals (docs/specs/sandboxed-agents.md §5.12).
// Hub -> bridge, on a user revoke of a remembered decision:
//   {"type":"sandbox_access_revoked","decision_id":"…","resource":"host|service|browser",
//    "target_key":"<64 hex>","chain_id":"…"|"","project_id":"…"}
// The bridge resets every open stream granted by that decision.
SANDBOX_ACCESS_REVOKED_FRAME_TYPE :: "sandbox_access_revoked"
