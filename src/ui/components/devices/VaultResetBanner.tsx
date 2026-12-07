// App-level vault banners for approved devices (devices waiting for approval are a
// separate, dismissable notice: PendingDevicesNotice):
//  - a scheduled vault reset (72 h delay) with a Cancel action — any approved device may cancel;
//  - the M1 freshness guard: the verified log head is old and this device was offline,
//    so automatic bridge key delivery / revokes pause until the user confirms the head
//    against another approved device (or the head advances).

import React, { useState } from 'react';
import { useSelector } from 'react-redux';
import { Button, Icon } from '@ui';
import { selectDeviceVault } from '../../store/deviceVaultSlice';
import { cancelVaultReset, confirmDirectoryHeadCurrent } from '../../services/deviceVault';

export function VaultResetBanner() {
  const state = useSelector(selectDeviceVault);
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState('');
  const [staleError, setStaleError] = useState('');
  if (state.status !== 'ready') return null;
  if (!state.reset && !state.staleHead) return null;
  const due = state.reset ? new Date(Date.parse(state.reset.effectiveAt)).toLocaleString() : '';
  return (
    <div className="pointer-events-none fixed inset-x-0 top-[env(safe-area-inset-top)] z-50 flex flex-col items-center gap-2 p-2">
      {state.reset ? (
        <div data-debug-id="vault-reset-banner" role="alert" className="pointer-events-auto flex max-w-2xl flex-wrap items-center gap-2 rounded-xl border border-danger/40 bg-danger-soft px-3 py-2 text-sm text-danger shadow">
          <Icon name="alert" size={14} />
          <span>A vault reset is scheduled for {due}. It deletes every key; encrypted history becomes unreadable.</span>
          <Button
            size="sm"
            variant="danger"
            data-debug-id="vault-reset-banner-cancel-btn"
            loading={busy}
            onClick={() => {
              setBusy(true);
              setError('');
              cancelVaultReset().catch((err) => setError(String(err?.message || err))).finally(() => setBusy(false));
            }}
          >
            Cancel reset
          </Button>
          {error ? <span data-debug-id="vault-reset-banner-error" className="text-xs">{error}</span> : null}
        </div>
      ) : null}
      {state.staleHead ? (
        <div data-debug-id="vault-stale-head-banner" role="alert" className="pointer-events-auto flex max-w-2xl flex-wrap items-center gap-2 rounded-xl border border-warning/40 bg-warning-soft px-3 py-2 text-sm text-warning shadow">
          <Icon name="alert" size={14} />
          <span>
            This device was offline and its device log has not changed in over a week (log #{state.directoryVersion} · <code className="font-mono">{state.headHash}</code>).
            Automatic bridge key delivery and automatic revocations are paused. Open Settings → Devices on another approved device: if it shows the same log head, confirm here.
          </span>
          <Button
            size="sm"
            data-debug-id="vault-stale-head-confirm-btn"
            loading={busy}
            onClick={() => {
              setBusy(true);
              setStaleError('');
              confirmDirectoryHeadCurrent().catch((err) => setStaleError(String(err?.message || err))).finally(() => setBusy(false));
            }}
          >
            Same on my other device
          </Button>
          {staleError ? <span data-debug-id="vault-stale-head-error" className="text-xs">{staleError}</span> : null}
        </div>
      ) : null}
    </div>
  );
}

export default VaultResetBanner;
