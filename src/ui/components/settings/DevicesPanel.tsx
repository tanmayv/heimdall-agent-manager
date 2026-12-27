// Settings → Devices (/settings/devices). Requirement 3 of the passwordless vault:
// the recovery key, then every browser and app you sign in from with label,
// fingerprint, approved-by and last seen; revoked rows hidden. Bridges hold keys too
// but are managed on their own page (Settings › Bridges, which also sends their key).
// Revoke is never offered for the current device (the hub refuses it too) nor for the
// last approver. Revoke rotates to a new epoch, wraps the keyring to the remaining
// devices and re-unseals the connected bridges.

import React, { useCallback, useEffect, useState } from 'react';
import { useSelector } from 'react-redux';
import { Accordion, Alert, Badge, Button, ButtonLink, Link, Panel, SectionHeader, StatusPill, Text } from '@ui';
import { selectDeviceVault } from '../../store/deviceVaultSlice';
import { buildDeviceRows, FIRST_DEVICE_LABEL, splitDeviceRows, type DeviceRow } from '../../utils/devicesPanelModel';
import { cancelVaultReset, denyPendingDevice, fetchVerifiedChain, revokeDevice } from '../../services/deviceVault';
import { buildRouteHash, getRouteSearch } from '../../utils/appLocation';
import { RecoveryKeySection } from './RecoveryKeySection';
import { SETTINGS_TAP_TARGET } from './SettingsRow';
import { isAppWrittenError, settingsErrorText } from './settingsErrorText';

const KIND_LABEL: Record<string, string> = { browser: 'Browser', recovery: 'Recovery key' };
const STATUS_TONE = { approved: 'success', pending: 'warning', revoked: 'neutral', untrusted: 'danger' } as const;
const STATUS_LABEL: Record<string, string> = { approved: 'Approved', pending: 'Waiting for approval', revoked: 'Revoked', untrusted: 'Not verified, has no keys' };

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
  if (rows.length === 0) return <Text as="p" role="body-sm" tone="muted" data-debug-id={`${section}-empty`}>{emptyText}</Text>;
  return (
    <ul data-debug-id={`${section}-list`} className="divide-y divide-subtle">
      {rows.map((r) => (
        <li key={r.deviceId} data-debug-id={`settings-device-row-${r.deviceId}`} className="flex flex-wrap items-start gap-3 py-3 first:pt-0 last:pb-0">
          <div className="min-w-0 flex-1">
            <div className="flex flex-wrap items-center gap-2">
              <Text as="span" role="body" className="min-w-0 break-words font-medium">{r.label}</Text>
              {r.isCurrent ? <StatusPill tone="info" data-debug-id="settings-device-current-badge">This device</StatusPill> : null}
              <Badge>{KIND_LABEL[r.kind] ?? r.kind}</Badge>
              <StatusPill tone={STATUS_TONE[r.status]}>{STATUS_LABEL[r.status] ?? r.status}</StatusPill>
              {r.retiredHint ? <StatusPill tone="warning" data-debug-id={`settings-device-retired-hint-${r.deviceId}`}>Being revoked</StatusPill> : null}
            </div>
            <div className="mt-1 grid gap-x-4 sm:grid-cols-2">
              <Text as="span" role="body-sm" tone="muted">Fingerprint <Text as="code" role="code-sm">{r.fingerprint}</Text></Text>
              <Text as="span" role="body-sm" tone="muted" data-debug-id={`settings-device-approved-by-${r.deviceId}`}>{r.approvedByLabel === FIRST_DEVICE_LABEL ? 'First device on this account' : `Approved by ${r.approvedByLabel || 'an unknown device'}`}</Text>
              <Text as="span" role="body-sm" tone="muted">Added {when(r.addedAt)}</Text>
              <Text as="span" role="body-sm" tone="muted">Last seen {when(r.lastSeenAt)}</Text>
            </div>
          </div>
          <div className="flex flex-wrap items-center gap-2">
            {r.canDeny && onDeny ? (
              <>
                <Link variant="standalone" data-debug-id={`settings-device-approve-link-${r.deviceId}`} href={buildRouteHash('/device/add', '')}>Approve with its code</Link>
                <Button size="sm" className={SETTINGS_TAP_TARGET} variant="danger" data-debug-id={`settings-device-deny-btn-${r.deviceId}`} loading={busyId === r.deviceId} onClick={() => onDeny(r.deviceId)}>Deny</Button>
              </>
            ) : null}
            {r.status === 'approved' && !r.isCurrent ? (
              confirmRevokeId === r.deviceId ? null : r.canRevoke ? (
                <Button size="sm" className={SETTINGS_TAP_TARGET} variant="danger" data-debug-id={`settings-device-revoke-btn-${r.deviceId}`} onClick={() => onRevoke?.(r.deviceId)}>Revoke</Button>
              ) : (
                // A faded disabled button read as broken (FTF W07); say why instead.
                <Text as="span" role="caption" tone="muted" className="max-w-[220px] text-right" data-debug-id={`settings-device-revoke-blocked-${r.deviceId}`}>Can't revoke. {r.revokeBlockedReason.replace(/^Only other approver: /, 'It is your only other approver: ')}.</Text>
              )
            ) : null}
          </div>
          {r.status === 'approved' && !r.isCurrent && confirmRevokeId === r.deviceId ? (
            <div data-debug-id={`settings-device-revoke-confirm-${r.deviceId}`} className="w-full">
              <Alert tone="danger" title={`Revoke ${r.label}?`}>
                <span className="block">Fingerprint <Text as="code" role="code-sm">{r.fingerprint}</Text>, added {when(r.addedAt)}, last seen {when(r.lastSeenAt)}. Check this is NOT the device you are using.</span>
                {r.approvedDeviceLabels.length > 0 ? (
                  <span className="mt-1 block" data-debug-id={`settings-device-revoke-approved-${r.deviceId}`}>
                    It approved: <strong>{r.approvedDeviceLabels.join(', ')}</strong>. Revoking it does NOT revoke them; if this device may be compromised, review and revoke those too.
                  </span>
                ) : null}
                {r.leavesSingleApprover ? <span className="mt-1 block font-medium" data-debug-id={`settings-device-revoke-single-approver-${r.deviceId}`}>This is your only other device that can approve. After revoking it, this device is the only one left that can add devices.</span> : null}
                <span className="mt-2 flex flex-wrap gap-2">
                  <Button size="sm" className={SETTINGS_TAP_TARGET} variant="danger" data-debug-id={`settings-device-revoke-confirm-btn-${r.deviceId}`} loading={busyId === r.deviceId} onClick={() => onConfirmRevoke?.(r.deviceId)}>Revoke and rotate keys</Button>
                  <Button size="sm" className={SETTINGS_TAP_TARGET} variant="ghost" data-debug-id={`settings-device-revoke-cancel-btn-${r.deviceId}`} onClick={() => onCancelRevoke?.()}>Cancel</Button>
                </span>
              </Alert>
            </div>
          ) : null}
        </li>
      ))}
    </ul>
  );
}

/** The account fingerprint, explained (FTF W04: it was an unexplained, empty-looking collapsed row). */
export function AccountFingerprintSection({ fingerprint, directoryVersion, headHash }: { fingerprint: string; directoryVersion: number; headHash: string }) {
  return (
    <Panel data-debug-id="settings-devices-details">
      <SectionHeader title="Account fingerprint" description="A short code that identifies your account. When you add a device, it shows this code before it gets your keys: check that the two match." />
      <Text as="code" role="code" data-debug-id="settings-devices-account-fingerprint" className="mt-3 inline-block tracking-wider">{fingerprint || 'Loading…'}</Text>
      <Accordion className="mt-2">
        <Accordion.Item value="technical" title={<Text as="span" role="body-sm" tone="muted">Technical details</Text>} debugId="settings-devices-technical-toggle">
          <Text as="p" role="body-sm" tone="muted" data-debug-id="settings-devices-log-head">Device log head #{directoryVersion} · <Text as="code" role="code-sm">{headHash || '…'}</Text></Text>
        </Accordion.Item>
      </Accordion>
    </Panel>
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
  // The list failed to load or verify: it is not shown (the error says so), never "Loading…".
  const [loadFailed, setLoadFailed] = useState(false);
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
      setLoadFailed(false);
      setLoaded(true);
    } catch (err) {
      setRows([]);
      setLoadFailed(true);
      // The cause is for diagnostics; the page says what happened and what to do.
      console.error('Settings › Devices: the device directory does not verify', err);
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
      // Vault refusals are written for people ("This device cannot revoke itself"); fetch and hub errors are not.
      setError(settingsErrorText(err, 'Could not finish that. Check your connection, then try again.', isAppWrittenError));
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
      const count = (n: number) => `${n} ${n === 1 ? 'bridge' : 'bridges'}`;
      if (bridges.failed.length) console.warn('Settings › Devices: bridges not re-unsealed after revoke', bridges.failed);
      const failed = bridges.failed.length ? ` ${count(bridges.failed.length)} did not get the new keys yet: open Settings › Bridges and send them their key.` : '';
      return `Revoked, and your keys were rotated. ${count(bridges.succeeded.length)} got the new keys.${failed}`;
    }),
    onDeny: (id) => void act(id, async () => { await denyPendingDevice(id); return 'Denied.'; }),
  };

  return (
    <div data-debug-id="settings-devices-panel" className="flex flex-col gap-6">
      {state.reset ? (
        <div data-debug-id="settings-devices-reset-alert">
          <Alert tone="warning" title="Vault reset scheduled">
            The vault will be reset on {when(state.reset.effectiveAt)}.
            <span className="mt-2 block"><Button size="sm" className={SETTINGS_TAP_TARGET} variant="primary" data-debug-id="settings-devices-reset-cancel-btn" loading={busyId === 'reset'} onClick={() => void act('reset', async () => { await cancelVaultReset(); return 'Reset cancelled.'; })}>Cancel the reset</Button></span>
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
      <Panel>
        <SectionHeader title="Your devices" className="mb-3"
          actions={<ButtonLink size="sm" className={SETTINGS_TAP_TARGET} variant="secondary" data-debug-id="settings-devices-add-link" href={buildRouteHash('/device/add', '')}>Add a device</ButtonLink>} />
        {loadFailed ? (
          <div data-debug-id="settings-devices-load-error">
            <Alert tone="danger" title="Could not verify your device list">
              It is not shown until it verifies. Reload the page to try again. If this keeps happening, do not approve new devices until it is fixed.
            </Alert>
          </div>
        ) : (
          <DevicesList rows={sections.devices} emptyText={loaded ? 'No devices yet.' : 'Loading your devices…'} {...listActions} />
        )}
        {sections.bridges.length ? <Text role="body-sm" tone="muted" className="mt-3 border-t border-subtle pt-3">
          {sections.bridges.length} {sections.bridges.length === 1 ? 'bridge also holds' : 'bridges also hold'} your keys.{' '}
          <Link data-debug-id="settings-devices-bridges-link" href={buildRouteHash('/settings/bridges', '')}>Manage bridges</Link>
        </Text> : null}
      </Panel>
      <AccountFingerprintSection fingerprint={state.accountFingerprint} directoryVersion={state.directoryVersion} headHash={state.headHash} />
      {notice ? <div data-debug-id="settings-devices-notice"><Alert tone="success">{notice}</Alert></div> : null}
      {error ? <div data-debug-id="settings-devices-error"><Alert tone="danger">{error}</Alert></div> : null}
    </div>
  );
}
