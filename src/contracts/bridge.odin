package contracts

// Bridge loopback + bridge<->hub runtime shared contracts.
//
// Heimdall runs a star topology: every bridge talks only to the hub, and the
// hub relays cross-bridge traffic. The dead direct bridge<->bridge ("Federation
// v2 Phase 1") seam has been removed. What remains here backs:
//   1. the daemon<->bridge loopback API on :49323 (health + project-path
//      validation), and
//   2. the shared chunk/version constants used by the LIVE bridge<->hub runtime
//      WebSocket channel (bridge_hub_chunk_frames) and the hub's chunk
//      reassembler.


BRIDGE_LOOPBACK_CONTRACT_VERSION :: 1
// 2: PTY output/input are binary frames (pty_wire.odin); shell_pty_output / data_b64 are gone.
BRIDGE_WS_FRAME_VERSION :: 2

// Heartbeat metadata omission (minimal heartbeat plan T3/T4). Negotiated per
// connection and ONLY when both peers opt in:
//   - the Bridge lists BRIDGE_FEATURE_HEARTBEAT_METADATA_OMISSION in its bridge_hello
//     `features` (proof it understands the flag; old Bridges never list it), and
//   - the Hub sets bridge_ready.payload.heartbeat_metadata_omission=true.
// The ready flag alone is a Hub advertisement, not proof: an old Bridge ignores it and
// keeps sending legacy capabilities/features, which the Hub keeps applying. On a
// negotiated connection the hello record is the only metadata authority and heartbeat
// capabilities/features are ignored whether present or not.
BRIDGE_FEATURE_HEARTBEAT_METADATA_OMISSION :: "heartbeat_metadata_omission"
// Cause of the protocol_error the Hub sends before closing a connection whose stored
// metadata no longer matches what this connection's hello installed (e.g. a DB
// restore under a live Hub); the Bridge's ordinary reconnect sends a fresh hello.
BRIDGE_RESYNC_REQUIRED_CAUSE :: "resync_required"

// Search health members of bridge_heartbeat (REQ-SR-2). All three are additive and
// optional: an older Bridge sends none of them and an older Hub ignores them.
//   recall_ready (bool, always sent by a Bridge that knows it): the recall feed index
//     is built. Separate from task_chain_search_ready, which means only that the
//     chain-title index is built; recall can work while chain search does not.
//     Absent means an older Bridge: fall back to connected + unlocked.
//   task_chain_search_skipped (int, sent only when > 0): documents the chain index
//     left out because they failed to decrypt or parse. A ready index with
//     skipped > 0 is degraded: usable, but those chains are missing, or (a skipped
//     update of a chain already indexed) still show their older title until the
//     chain's next readable update or the next full rebuild (unlock, keyring
//     change or bridge restart).
//   task_chain_search_last_error (string): one of the BRIDGE_SEARCH_ERROR_* values
//     below, never free text. Present in exactly two cases, absent otherwise:
//       1. the latest refresh failed: the stage that failed (any value);
//       2. the latest refresh succeeded but the index is degraded: the cause of
//          the remaining skips, "decrypt" if any skip failed to decrypt, else "parse".
//     A receiver tells them apart by the readiness tuple: ready with
//     skipped > 0 and a decrypt/parse value is case 2 (a degradation cause);
//     anything else is case 1 (a refresh failure; with ready = true the index
//     still serves its last good state, possibly stale). An earlier failure of
//     another stage never outlives the refresh that recovered from it.
// The Hub (REQ-SR-4) keeps the latest beat's values on the live connection and
// serves them on every bridge row (GET /bridges, GET /bridges/{id}) under the same
// names: recall_ready only when the Bridge reported it (absent = older Bridge or no
// live connection); task_chain_search_skipped always (0 when none); and
// task_chain_search_last_error always ("" when none; a value that is not a token
// of [a-z0-9_] of at most 48 bytes is served as "unknown"). UI mirror:
// src/ui/api/endpoints/bridgeSupport.ts interface Bridge.
BRIDGE_HEARTBEAT_RECALL_READY :: "recall_ready"
BRIDGE_HEARTBEAT_SEARCH_SKIPPED :: "task_chain_search_skipped"
BRIDGE_HEARTBEAT_SEARCH_LAST_ERROR :: "task_chain_search_last_error"

// task_chain_search_last_error values. fetch_status_<code> carries the Hub's HTTP
// status (for example fetch_status_503); receivers should treat an unknown value as
// a generic error.
BRIDGE_SEARCH_ERROR_FETCH_TRANSPORT :: "fetch_transport" // no response from the Hub
BRIDGE_SEARCH_ERROR_FETCH_CONFIG :: "fetch_config"       // no Hub URL or credential yet
BRIDGE_SEARCH_ERROR_FETCH_STATUS_PREFIX :: "fetch_status_"
BRIDGE_SEARCH_ERROR_PARSE :: "parse"           // a page, or one of its documents, was malformed
BRIDGE_SEARCH_ERROR_DECRYPT :: "decrypt"       // a document failed to decrypt (skipped)
BRIDGE_SEARCH_ERROR_APPLY :: "apply"           // the local index refused the page, or one of its documents (skipped)
BRIDGE_SEARCH_ERROR_GENERATION :: "generation" // the vault changed mid-refresh; retried at once

// Loopback routes served by the bridge on :49323.
// GET health keeps ok as loopback liveness and includes event_ledger:
// {status: ready|full|checkpoint_pending|unavailable, entries: int, capacity: int}.
// unavailable means on-disk state needs repair; checkpoint_pending retries the
// known in-memory state atomically on the next ledger operation.
ROUTE_BRIDGE_HEALTH :: "/bridge/health"
ROUTE_BRIDGE_VALIDATE_PROJECT_PATH :: "/bridge/validate-project-path"

BRIDGE_LOOPBACK_AUTH_HEADER :: "Authorization"
BRIDGE_AUTH_BEARER_PREFIX :: "Bearer "

BRIDGE_HTTP_METHOD_GET :: "GET"
BRIDGE_HTTP_METHOD_POST :: "POST"

Bridge_Binary :: enum {
	Daemon,
	Bridge,
}

// Shared route coverage registry for the daemon<->bridge loopback surface.
// Implementations route through these constants/procs instead of duplicating
// endpoint strings. Unsupported routes must return explicit 404/501-style errors
// instead of falling through to any transport.
bridge_route_supported :: proc(binary: Bridge_Binary, method, route: string) -> bool {
	switch binary {
	case .Bridge:
		return bridge_loopback_route_supported(method, route)
	case .Daemon:
		return false
	}
	return false
}

bridge_loopback_route_supported :: proc(method, route: string) -> bool {
	switch route {
	case ROUTE_BRIDGE_HEALTH:
		return method == BRIDGE_HTTP_METHOD_GET || method == BRIDGE_HTTP_METHOD_POST
	case ROUTE_BRIDGE_VALIDATE_PROJECT_PATH:
		return method == BRIDGE_HTTP_METHOD_POST
	}
	return false
}

BRIDGE_ERROR_UNSUPPORTED_ROUTE :: "unsupported_route"

// ---- bridge<->hub runtime WS chunking (LIVE star channel) ----------------
// The bridge<->hub runtime WS channel transparently chunks large frames into
// ordered kind:"chunk" frames that the hub reassembles by chunk_id. These
// constants are shared by the bridge chunker (bridge_hub_chunk_frames) and the
// hub's reassembler; they are NOT part of the removed direct-peer transport.
BRIDGE_WS_FRAME_KIND_CHUNK :: "chunk"

BRIDGE_WS_DEFAULT_CHUNK_BYTES :: 65536

// Safety bounds for the hub-side chunk reassembler (src/hub bridge_handlers.odin)
// that rebuilds large bridge->hub runtime frames: cap concurrent reassemblies,
// total reassembled bytes per stream, and per-message chunk count so a malformed
// or hostile chunk stream cannot exhaust hub memory. Shared here because the
// bridge chunker and the hub reassembler must agree on the same limits.
BRIDGE_WS_MAX_REASSEMBLIES :: 64
// 32 MiB / 8192 chunks: the largest runtime message is an MCP html-bundle job or
// reply (base64 of the 15 MiB artifact budget + envelope, ~24 MiB; the bridge's
// BRIDGE_DISPATCH_MCP_LARGE_BYTES_LIMIT), which at the 6000-byte hub->bridge
// chunk size needs ~4200 chunks. Every other command keeps its own smaller cap
// (bridge dispatcher 1 MiB) after reassembly.
BRIDGE_WS_MAX_REASSEMBLY_BYTES :: 32 * 1024 * 1024
BRIDGE_WS_MAX_CHUNK_COUNT :: 8192
// Raw bytes per chunk on the bridge<->hub RUNTIME channel. That connection
// traverses the edge proxy (nginx -> Caddy) which enforces a ~16 KiB PER-MESSAGE
// WS cap: a single frame at/above it is silently dropped in transit (the >16KB fs
// read timeout). This is far smaller than the cap above because the wire frame is
// base64(fragment) (~1.37x) + the JSON wrapper, so a 6000-byte raw slice yields a
// ~8.2 KiB frame — safely under the proxy cap with margin.
BRIDGE_WS_HUB_RUNTIME_CHUNK_PAYLOAD_BYTES :: 6000
// Raw bytes per hub-runtime chunk when the bridge->hub TLS transport is socat
// (HAM_TLS_BACKEND=socat, the default; selected at runtime by
// bridge_hub_runtime_chunk_payload_bytes). socat is a full-duplex relay that does
// NOT tear down on multi-read bursts, so the ~16 KB s_client ceiling above no
// longer applies. This is raised to 45000: a 45000-byte raw slice base64s to
// ~60000 chars which, plus the JSON wrapper, stays under the 65535-byte
// single-WS-frame limit enforced by ws.send_text. Larger chunks mean far fewer
// frames per large FS read/artifact, cutting framing overhead. The legacy
// s_client fallback keeps the 6000 cap above. NOTE: a prod deployment behind the
// nginx->Caddy edge proxy still has that hop's own per-message WS ceiling; lifting
// it there is a separate, explicit rollout step (this constant governs the
// bridge's own framing).
BRIDGE_WS_HUB_RUNTIME_CHUNK_PAYLOAD_BYTES_SOCAT :: 45000

// ---- hub->bridge command chunking (REQ-SHELL-36) -------------------------
// Raw bytes per chunk in the OPPOSITE direction: the hub splitting an oversized
// command frame for the bridge to reassemble. Deliberately the CONSERVATIVE 6000
// and NOT the 45000 socat value above, for a reason that is about who knows what
// rather than about the wire:
//
//   The socat figure is selected by the BRIDGE, at runtime, from its own
//   HAM_TLS_BACKEND env (bridge_hub_runtime_chunk_payload_bytes). The hub cannot
//   observe that variable — it lives in a different process on a different host.
//   A transport must not size its frames from a value only its peer can read, so
//   the hub takes the figure that is safe on BOTH transports and on the
//   nginx->Caddy edge hop.
//
// The cost is stated rather than hidden: 6000 raw base64s to ~8000 chars which,
// plus the chunk JSON wrapper, is a ~8.2 KiB frame — so a 1 MB LSP didOpen becomes
// roughly 175 frames instead of roughly 24. That is the price of not guessing at
// the peer's configuration, and it is the right trade: an over-large guess is not
// slow, it is SILENTLY DROPPED (this whole defect), while an over-small one is
// merely more frames on an ordered connection.
BRIDGE_WS_HUB_TO_BRIDGE_CHUNK_PAYLOAD_BYTES :: 6000
BRIDGE_WS_LARGE_PAYLOAD_TARGET_BYTES :: 10 * 1024 * 1024

// ---- relay request-body limit (REQ-VOICE-6) -------------------------------
// Largest request body the bridge->hub proxy relay (/proxy/<session_id>/... on a
// bridge's local endpoint) carries. Both ends enforce it: the originating bridge
// answers 413 before anything reaches the hub when Content-Length exceeds it, and
// the hub refuses (413) and closes a proxy stream whose forwarded body bytes pass
// it, which covers bridges that predate the check. Responses are not capped; they
// stream. Documented in docs/architecture.md (Local proxy) and the ham-ctl-reference
// skill (src/prompts/skills and .agents/skills).
RELAY_MAX_REQUEST_BODY_BYTES :: 64 * 1024 * 1024

// Advertise only after detecting compatible daemon piped hosting. Old Bridges
// cannot safely ignore explicit ACP launch payloads.
BRIDGE_FEATURE_ACP_RUNTIME :: "acp_runtime_v1"
// BRIDGE_FEATURE_SANDBOX_PODMAN: the bridge can launch agents in rootless Podman
// sandboxes (docs/specs/sandboxed-agents.md REQ-SBX-2). A sandbox-mode instance is
// only placed on a bridge that advertises it; there is never a host fallback.
BRIDGE_FEATURE_SANDBOX_PODMAN :: "sandbox.podman"

// bridge_features_update (Bridge -> Hub, after bridge_ready) replaces this
// connection's advertised feature list without a reconnect, e.g. when a re-probe
// finds the PTY host can now host ACP runtimes:
//   {"type":"bridge_features_update","protocol_version":1,"features":["…",…]}
// The list is a full replacement, exactly like hello's. A Bridge sends it only to a
// Hub whose bridge_ready carried BRIDGE_READY_FEATURES_UPDATE (true); against an
// older Hub it falls back to a metadata-bearing heartbeat (legacy connection) or a
// reconnect (heartbeat metadata omission negotiated, where the hello is the only
// metadata authority).
BRIDGE_FEATURES_UPDATE_FRAME_TYPE :: "bridge_features_update"
BRIDGE_READY_FEATURES_UPDATE :: "features_update"

// A bridge update stops the PTY host and every agent it hosts (F5). Once the
// stop succeeded and an agent's process is verified gone, the Bridge reports it:
//   {"type":"agent_instance_update_stopped","agent_instance_id":"…","launch_epoch":"…",
//    "run_count":N,"pid":P,"reason":"bridge_update"}
// The report is durable on the Bridge (sent before the restart, or replayed after
// it), so the Hub records a confirmed exit instead of an unconfirmed liveness. It is
// fenced by run_count and launch_epoch, so a replay after a relaunch changes
// nothing. An older Hub refuses the unknown frame type and the Bridge only logs it.
BRIDGE_AGENT_UPDATE_STOPPED_FRAME_TYPE :: "agent_instance_update_stopped"
BRIDGE_UPDATE_STOPPED_REASON :: "bridge_update"

// The connected Hub supports bridge-initiated run generation opening.
BRIDGE_READY_START_BEGIN :: "start_begin"

// agent_wake_stuck (Bridge -> Hub): the Bridge stopped retrying an agent wake
// after BRIDGE_WAKE_STUCK_FAILURES consecutive retriable refusals or
// BRIDGE_WAKE_STUCK_MS (src/bridge/agent_wake.odin) and parked it with a slow
// re-check. Sent once per stuck episode, and only to a Hub whose bridge_ready
// carried BRIDGE_READY_WAKE_STUCK_REPORT (true); an older Hub gets nothing.
//   {"type":"agent_wake_stuck","protocol_version":1,"agent_instance_id":"…",
//    "failures":3,"since_unix_ms":…,"error":{"code":…,"reason":…,"hub_status":…}}
AGENT_WAKE_STUCK_FRAME :: "agent_wake_stuck"
BRIDGE_READY_WAKE_STUCK_REPORT :: "wake_stuck_report"

// A Bridge sends agent_run_event (contracts.AGENT_RUN_EVENT_FRAME, display only) only to
// a Hub whose bridge_ready carried BRIDGE_READY_AGENT_RUN_EVENTS (true): an older Hub
// refuses unknown frames out loud (REQ-ERR-PROTO-A), so it gets nothing.
BRIDGE_READY_AGENT_RUN_EVENTS :: "agent_run_events"

// Hub -> Bridge: the owner gave up on a sealed task-chain search relay (the UI
// aborted it). Carries only the outer correlation {bridge_id, owner_user_id,
// request_id}, never the envelope. The Bridge handles it on the reader, ahead of
// the queued search, and skips that request if it has not run yet.
TASK_CHAIN_SEARCH_CANCEL_COMMAND :: "task_chain_search_cancel"
// How long a cancelled request id is remembered: longer than the 5 s relay deadline.
TASK_CHAIN_SEARCH_CANCEL_TTL_MS :: 10_000
