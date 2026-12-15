// REQ-CONN-3: the web UI's one rule for "this bridge is connected now".
//
// The Hub computes `runtime_connected` from its single predicate (stored status
// online AND a live runtime connection, project.bridge_is_connected), so the UI
// reads that flag and never re-derives connectivity from `status`, which can still
// read "online" for a bridge the Hub lost track of until the reaper heals it.
//
// Deliberately import-free: taskBridgePin.ts and other plain-node helpers use it.

export function isBridgeConnected(bridge: { runtime_connected?: unknown } | null | undefined): boolean {
  return bridge?.runtime_connected === true;
}
