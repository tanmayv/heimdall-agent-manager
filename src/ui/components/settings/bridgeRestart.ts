// Restart bridge (REQ-BRR-3..5): what the Restart action may do and what the card
// shows, as pure functions of the hub's bridge record. Statuses and support values
// mirror src/contracts/bridge_restart.odin.
import type { Bridge } from '../../api/endpoints/bridgeSupport';
import { isBridgeUpdating } from './bridgeUpdate.ts';

export const BRIDGE_RESTARTING = 'bridge_restarting';
export const BRIDGE_RESTART_FAILED = 'restart_failed';
/** How long the card waits for the bridge to come back before calling it a timeout. */
export const BRIDGE_RESTART_TIMEOUT_MS = 3 * 60_000;

export const RESTART_OFFLINE = "This bridge is offline. Start it on its machine, then try again.";
export const RESTART_UPDATE_REQUIRED = "Update this bridge to restart it from here.";
export const RESTART_NOT_SERVICE = "This bridge isn't running as a background service, so it can't restart itself.";
export const RESTART_UPDATING = "Wait for the update to finish.";
export const RESTART_TIMEOUT = "The bridge hasn't come back after 3 minutes. Check it on its machine with ham-bridge status.";
export const RESTART_GENERIC_FAILURE = "Couldn't restart the bridge. Try again.";

export interface RestartAvailability { enabled: boolean; reason: string }

/** Whether Restart can be pressed now; when not, one plain line saying why. */
export function bridgeRestartAvailability(bridge: Partial<Bridge>, online: boolean): RestartAvailability {
  if (!online) return { enabled: false, reason: RESTART_OFFLINE };
  if (isBridgeUpdating(bridge)) return { enabled: false, reason: RESTART_UPDATING };
  if (bridge.restart_support === 'not_service') return { enabled: false, reason: RESTART_NOT_SERVICE };
  if (bridge.restart_support !== 'supported') return { enabled: false, reason: RESTART_UPDATE_REQUIRED };
  return { enabled: true, reason: '' };
}

export type RestartPhase = 'idle' | 'restarting' | 'back_online' | 'failed' | 'timed_out';

export interface RestartTracking {
  /** Epoch ms of this page's request; 0 when it did not ask for one. */
  startedAt: number;
  /** The bridge was seen going away (restarting or offline) after the request. */
  seenDown: boolean;
}

/** The card's state for a bridge record, given what this page asked for. */
export function bridgeRestartPhase(bridge: Partial<Bridge>, online: boolean, tracking: RestartTracking, now: number): RestartPhase {
  if (bridge.update_status === BRIDGE_RESTART_FAILED) return 'failed';
  const restarting = bridge.update_status === BRIDGE_RESTARTING;
  if (tracking.startedAt > 0) {
    if (now - tracking.startedAt >= BRIDGE_RESTART_TIMEOUT_MS && (restarting || !online || !tracking.seenDown)) return 'timed_out';
    // Until the bridge has visibly gone away, an "online, idle" record is the
    // old process, not the restarted one.
    if (!tracking.seenDown || restarting || !online) return 'restarting';
    return 'back_online';
  }
  return restarting ? 'restarting' : 'idle';
}

/** Turns what went wrong into one line a person can act on (no codes or JSON). */
export function restartErrorText(message: string): string {
  const text = String(message || '').trim();
  if (!text) return RESTART_GENERIC_FAILURE;
  if (/boot id|must be connected|not online|offline/i.test(text)) return RESTART_OFFLINE;
  // A raw code, JSON or a stack is never shown as is.
  if (/^[{[]|\b[a-z]+_[a-z_]+\b|\bat \S+:\d+/.test(text) && !/ham-bridge/.test(text)) return RESTART_GENERIC_FAILURE;
  return text;
}

/** The confirmation's second line: how many agents it interrupts, when known. */
export function restartAgentsLine(count: number | undefined): string {
  if (count === undefined || count === null || Number.isNaN(count)) return '';
  if (count === 0) return 'No agents are running on it now.';
  return count === 1 ? '1 agent is running on it now.' : `${count} agents are running on it now.`;
}
