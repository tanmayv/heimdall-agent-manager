// DEV ONLY: hand this browser's pairing code to the local dev server, which approves
// it with the local hub's seed approver (scripts/lib/dev-auto-pair.mjs). This saves
// the manual `local-hub.sh approve-device --code` step on a throwaway local hub.
//
// Compiled in only when the UI is built or served with VITE_HEIMDALL_LOCAL_AUTO_PAIR=1
// (scripts/local-hub.sh sets it for its own Vite server). vite.config.js turns that
// into the literal __HEIMDALL_LOCAL_AUTO_PAIR__, so every other build folds this
// module to `null` and ships no auto-pair code at all. The pairing code never leaves
// the machine: the request goes to the same-origin dev server, which only accepts
// loopback peers.

import { withApiBase } from '../api/apiBase';

declare const __HEIMDALL_LOCAL_AUTO_PAIR__: boolean | undefined;

const ENABLED = typeof __HEIMDALL_LOCAL_AUTO_PAIR__ !== 'undefined' && __HEIMDALL_LOCAL_AUTO_PAIR__ === true;

async function postPairingCode(code: string): Promise<void> {
  const res = await fetch(withApiBase('/_dev/auto-pair'), {
    method: 'POST',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({ code }),
  });
  if (!res.ok) console.warn(`[dev] automatic pairing with the local hub failed (${res.status}); approve this browser with local-hub.sh approve-device`);
}

/** null in every build except a local dev UI started with VITE_HEIMDALL_LOCAL_AUTO_PAIR=1. */
export const localAutoPair: ((code: string) => Promise<void>) | null = ENABLED ? postPairingCode : null;
