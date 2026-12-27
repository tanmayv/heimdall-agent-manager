package contracts

// Owner-requested bridge restart (REQ-BRR-1..6). The Hub sends bridge_restart to
// an online bridge of the caller's own account; the bridge stops its PTY host
// (and the agents it hosts) through the same path a bridge update uses, then a
// detached `ham-bridge service restart` restarts its service. The new process
// starts a fresh PTY host and reconnects; its hello ends the restart.
BRIDGE_RESTART_COMMAND :: "bridge_restart"
// The sealed_op kind the user's device signs for a restart (target = the bridge).
BRIDGE_RESTART_SEAL_KIND :: "bridge_restart"
// Advertised by a bridge that can restart itself: it runs as a registered
// systemd (Linux) or launchd (macOS) service.
BRIDGE_FEATURE_RESTART_V1 :: "bridge_restart_v1"
// Advertised by a bridge that understands bridge_restart but cannot restart
// itself here (not a registered service, or a platform without support).
BRIDGE_FEATURE_RESTART_UNAVAILABLE_V1 :: "bridge_restart_unavailable_v1"

// Bridge update_status values a restart uses. bridge_restarting is an active
// stage (a hello resets it to idle); restart_failed is terminal.
BRIDGE_RESTART_STATUS_RESTARTING :: "bridge_restarting"
BRIDGE_RESTART_STATUS_FAILED :: "restart_failed"

// restart_support in the bridge JSON, derived from the features above.
BRIDGE_RESTART_SUPPORTED :: "supported"
BRIDGE_RESTART_NOT_SERVICE :: "not_service"
BRIDGE_RESTART_UPDATE_REQUIRED :: "update_required"

// How long a restart in flight is joined rather than repeated. Past it, a bridge
// that never came back may be asked again.
BRIDGE_RESTART_JOIN_WINDOW_MS :: i64(5 * 60_000)
