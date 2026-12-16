// Settings → Devices (/settings/devices). Requirement 3 of the passwordless vault:
// the recovery key, then every browser and app you sign in from with label,
// fingerprint, approved-by and last seen; revoked rows hidden. Bridges hold keys too
// but are managed on their own page (Settings › Bridges, which also sends their key).
// Revoke is never offered for the current device (the hub refuses it too) nor for the
// last approver. Revoke rotates to a new epoch, wraps the keyring to the remaining
// devices and re-unseals the connected bridges.

import React, { useCallback, useEffect, useState } from 'react';
import { useSelector } from 'react-redux';
import { Alert, Button, StatusPill, Text } from '@ui';
import { selectDeviceVault } from '../../store/deviceVaultSlice';
import { buildDeviceRows, FIRST_DEVICE_LABEL, splitDeviceRows, type DeviceRow } from '../../utils/devicesPanelModel';
import { cancelVaultReset, denyPendingDevice, fetchVerifiedChain, revokeDevice } from '../../services/deviceVault';
import { buildRouteHash, getRouteSearch } from '../../utils/appLocation';
import { RecoveryKeySection } from './RecoveryKeySection';

const KIND_LABEL: Record<string, string> = { browser: 'Browser', recovery: 'Recovery key' };
const STATUS_TONE = { approved: 'success', pending: 'warning', revoked: 'neutral', untrusted: 'danger' } as const;

function when(iso: string): string {
  const t = Date.parse(iso);
  return Number.isFinite(t) ? new Date(t).toLocaleString() : '—';
}

export interface DevicesListProps {
  rows: DeviceRow[];
  busyId?: string;
  confirmRevokeId?: string;
  onRevoke?: (id: string) => void;
  onConfirmRevoke?: (id: string) => void;
  onCancelRevoke?: () => void;
  onDeny?: (id: string) => void;
  emptyText?: string;
}

/** Presentational list. The current device never gets a revoke button. */
export function DevicesList({ rows, busyId, confirmRevokeId, onRevoke, onConfirmRevoke, onCancelRevoke, onDeny, emptyText = 'No devices.' }: DevicesListProps) {
  const section = 'settings-devices';
  if (rows.length === 0) return <p data-debug-id={`${section}-empty`} className="text-sm text-muted">{emptyText}</p>;
  return (
    <ul data-debug-id={`${section}-list`} className="divide-y divide-subtle rounded-2xl border border-subtle bg-surface">
      {rows.map((r) => (
        <li key={r.deviceId} data-debug-id={`settings-device-row-${r.deviceId}`} className={`flex flex-wrap items-start gap-3 p-3 ${r.isCurrent ? 'border-l-4 border-accent bg-accent-soft' : ''}`}>
          <div className="min-w-0 flex-1">
            <div className="flex flex-wrap items-center gap-2">
              <span className="truncate font-medium text-primary">{r.label}</span>
              <StatusPill tone="neutral">{KIND_LABEL[r.kind] ?? r.kind}</StatusPill>
              <StatusPill tone={STATUS_TONE[r.status]}>{r.status === 'untrusted' ? 'unverified — never given keys' : r.status}</StatusPill>
              {r.isCurrent ? <StatusPill tone="info" data-debug-id="settings-device-current-badge">This device (the one you are using)</StatusPill> : null}
              {r.retiredHint ? <StatusPill tone="warning" data-debug-id={`settings-device-retired-hint-${r.deviceId}`}>retired — being revoked</StatusPill> : null}
            </div>
            <div className="mt-1 grid gap-x-4 text-xs text-muted sm:grid-cols-2">
              <span>Fingerprint <code className="font-mono text-primary">{r.fingerprint}</code></span>
              <span data-debug-id={`settings-device-approved-by-${r.deviceId}`}>{r.approvedByLabel === FIRST_DEVICE_LABEL ? 'First device on this account' : `Approved by ${r.approvedByLabel || '—'}`}</span>
              <span>Added {when(r.addedAt)}</span>
              <span>Last seen {when(r.lastSeenAt)}</span>
            </div>
          </div>
          <div className="flex flex-wrap items-center gap-2">
            {r.canDeny && onDeny ? (
              <>
                <a data-debug-id={`settings-device-approve-link-${r.deviceId}`} className="text-sm font-medium text-accent hover:underline" href={buildRouteHash('/device/add', '')}>Approve with its code</a>
                <Button size="sm" variant="danger" data-debug-id={`settings-device-deny-btn-${r.deviceId}`} loading={busyId === r.deviceId} onClick={() => onDeny(r.deviceId)}>Deny</Button>
              </>
            ) : null}
            {r.status === 'approved' && !r.isCurrent ? (
              confirmRevokeId === r.deviceId ? (
                <div data-debug-id={`settings-device-revoke-confirm-${r.deviceId}`} className="flex w-full flex-col gap-2 rounded-lg border border-danger p-2 text-xs text-primary">
                  <span>Revoke <strong>{r.label}</strong> — fingerprint <code className="font-mono">{r.fingerprint}</code>, added {when(r.addedAt)}, last seen {when(r.lastSeenAt)}. Check this is NOT the device you are using.</span>
                  {r.approvedDeviceLabels.length > 0 ? (
                    <span data-debug-id={`settings-device-revoke-approved-${r.deviceId}`}>
                      It approved: <strong>{r.approvedDeviceLabels.join(', ')}</strong>. Revoking it does NOT revoke them; if this device may be compromised, review and revoke those too.
                    </span>
                  ) : null}
                  {r.leavesSingleApprover ? <span data-debug-id={`settings-device-revoke-single-approver-${r.deviceId}`} className="font-medium text-danger">This is your only other device that can approve. After revoking it, this device is the only one left that can add devices.</span> : null}
                  <div className="flex flex-wrap gap-2">
                  <Button size="sm" variant="danger" data-debug-id={`settings-device-revoke-confirm-btn-${r.deviceId}`} loading={busyId === r.deviceId} onClick={() => onConfirmRevoke?.(r.deviceId)}>Revoke and rotate keys</Button>
                  <Button size="sm" variant="ghost" data-debug-id={`settings-device-revoke-cancel-btn-${r.deviceId}`} onClick={() => onCancelRevoke?.()}>Cancel</Button>
                  </div>
                </div>
              ) : r.canRevoke ? (
                <Button size="sm" variant="danger" data-debug-id={`settings-device-revoke-btn-${r.deviceId}`} onClick={() => onRevoke?.(r.deviceId)}>Revoke</Button>
              ) : (
                // A faded disabled button read as broken (FTF W07); say why instead.
                <Text as="span" role="caption" tone="muted" className="max-w-[220px] text-right" data-debug-id={`settings-device-revoke-blocked-${r.deviceId}`}>Can't revoke. {r.revokeBlockedReason.replace(/^Only other approver: /, 'It is your only other approver: ')}.</Text>
              )
            ) : null}
          </div>
        </li>
      ))}
    </ul>
  );
}

/** The account fingerprint, explained (FTF W04: it was an unexplained, empty-looking collapsed row). */
export function AccountFingerprintSection({ fingerprint, directoryVersion, headHash }: { fingerprint: string; directoryVersion: number; headHash: string }) {
  return (
    <section data-debug-id="settings-devices-details" className="rounded-xl border border-subtle bg-surface p-4">
      <Text as="h2" role="title">Account fingerprint</Text>
      <Text as="p" role="body-sm" tone="muted" className="mt-1">A short code that identifies your account. When you add a device, it shows this code before it gets your keys: check that the two match.</Text>
      <code data-debug-id="settings-devices-account-fingerprint" className="mt-2 inline-block rounded bg-neutral-soft px-2 py-1 font-mono tracking-wider text-primary">{fingerprint || 'Loading…'}</code>
      <details className="mt-3">
        <summary className="cursor-pointer text-xs text-muted">Technical details</summary>
        <p data-debug-id="settings-devices-log-head" className="mt-1 text-xs text-muted">Device log head #{directoryVersion} · <code className="font-mono text-primary">{headHash || '…'}</code></p>
      </details>
    </section>
  );
}

/** The route asks Devices to open the create-recovery-key flow (`recoveryKeyCreateHref`). */
export function wantsRecoveryKeyCreate(): boolean {
  return new URLSearchParams(getRouteSearch()).get('recovery') === 'create';
}

export default function DevicesPanel() {
  const state = useSelector(selectDeviceVault);
  const [rows, setRows] = useState<DeviceRow[]>([]);
  const [error, setError] = useState('');
  const [notice, setNotice] = useState('');
  const [busyId, setBusyId] = useState('');
  const [confirmRevokeId, setConfirmRevokeId] = useState('');
  const [loaded, setLoaded] = useState(false);
  // "Set up now" links here with ?recovery=create: start creating once the rows say no key exists.
  const [createRequested, setCreateRequested] = useState(() => wantsRecoveryKeyCreate());
  useEffect(() => {
    const onHash = () => { if (wantsRecoveryKeyCreate()) setCreateRequested(true); };
    window.addEventListener('hashchange', onHash);
    return () => window.removeEventListener('hashchange', onHash);
  }, []);

  const reload = useCallback(async () => {
    try {
      const { chain } = await fetchVerifiedChain();
      setRows(await buildDeviceRows(chain, state.deviceId));
      setError('');
      setLoaded(true);
    } catch (err) {
      setRows([]);
      setError(`The device directory does not verify: ${String((err as Error)?.message || err)}`);
    }
  }, [state.deviceId]);

  useEffect(() => { void reload(); }, [reload, state.directoryVersion, state.currentEpoch]);

  const act = async (id: string, fn: () => Promise<string>) => {
    setBusyId(id);
    setNotice('');
    setError('');
    try {
      setNotice(await fn());
    } catch (err) {
      setError(String((err as Error)?.message || err));
    } finally {
      setBusyId('');
      setConfirmRevokeId('');
      await reload();
    }
  };

  // Revoked rows are hidden; bridges are managed on their own page.
  const sections = splitDeviceRows(rows);
  const listActions: Omit<DevicesListProps, 'rows' | 'emptyText'> = {
    busyId,
    confirmRevokeId,
    onRevoke: (id) => setConfirmRevokeId(id),
    onCancelRevoke: () => setConfirmRevokeId(''),
    onConfirmRevoke: (id) => void act(id, async () => {
      const { outcome, bridges } = await revokeDevice(id);
      if (outcome.kind === 'already-revoked') return 'That device was already revoked.';
      const failed = bridges.failed.length ? ` ${bridges.failed.length} bridge(s) could not be re-unsealed: ${bridges.failed.map((f) => `${f.bridgeId} (${f.error})`).join('; ')}` : '';
      return `Revoked. Keys rotated; ${bridges.succeeded.length} bridge(s) re-unsealed.${failed}`;
    }),
    onDeny: (id) => void act(id, async () => { await denyPendingDevice(id); return 'Denied.'; }),
  };

  return (
    <div data-debug-id="settings-devices-panel" className="flex flex-col gap-6">
      {state.reset ? (
        <div data-debug-id="settings-devices-reset-alert">
          <Alert tone="warning" title="Vault reset scheduled">
            The vault will be reset on {when(state.reset.effectiveAt)}.{' '}
            <Button size="sm" variant="primary" data-debug-id="settings-devices-reset-cancel-btn" loading={busyId === 'reset'} onClick={() => void act('reset', async () => { await cancelVaultReset(); return 'Reset cancelled.'; })}>Cancel the reset</Button>
          </Alert>
        </div>
      ) : null}
      <RecoveryKeySection
        hasRecoveryKey={rows.some((r) => r.kind === 'recovery' && r.status === 'approved')}
        onChanged={() => void reload()}
        autoStart={loaded && createRequested}
        onAutoStarted={() => {
          setCreateRequested(false);
          // Drop the request from the URL (no hashchange) so a reload does not start over.
          try { window.history.replaceState(window.history.state, '', buildRouteHash('/settings/devices', '')); } catch { /* the param is harmless */ }
        }}
      />
      <section>
        <div className="mb-2 flex items-center justify-between">
          <Text as="h2" role="heading">Your devices</Text>
          <a data-debug-id="settings-devices-add-link" className="text-sm font-medium text-accent hover:underline" href={buildRouteHash('/device/add', '')}>Add a device</a>
        </div>
        <DevicesList rows={sections.devices} {...listActions} />
        {sections.bridges.length ? <Text role="body-sm" tone="muted" className="mt-2">
          {sections.bridges.length} {sections.bridges.length === 1 ? 'bridge also holds' : 'bridges also hold'} your keys.{' '}
          <a data-debug-id="settings-devices-bridges-link" className="text-accent hover:underline" href={buildRouteHash('/settings/bridges', '')}>Manage bridges</a>
        </Text> : null}
      </section>
      <AccountFingerprintSection fingerprint={state.accountFingerprint} directoryVersion={state.directoryVersion} headHash={state.headHash} />
      {notice ? <div data-debug-id="settings-devices-notice"><Alert tone="success">{notice}</Alert></div> : null}
      {error ? <div data-debug-id="settings-devices-error"><Alert tone="danger">{error}</Alert></div> : null}
    </div>
  );
}
