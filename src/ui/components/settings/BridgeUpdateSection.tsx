import { useState } from 'react';
import { Button, Select } from '@ui';
import { type Bridge, useUpdateBridgeMutation } from '../../api/endpoints/bridgeSupport';
import BridgeUpdatePanel, { type BridgeUpdatePhase } from '../bridge/BridgeUpdatePanel';
import {
  bridgeUpdateChoiceLabel,
  bridgeUpdateChoices,
  bridgeUpdateStatusLabel,
  formatBridgeVersion,
  getActiveTaskCount,
  isBridgeUpdating,
  isUpdateUnavailableForTarget,
  updateAvailabilityLabel,
} from './bridgeUpdate';

const vLabel = (version: string) => (version ? 'v' + version.replace(/^v/, '') : '');

/**
 * Hub-driven bridge update on a bridge's Settings page, in the same panel the setup
 * wizard uses for this machine. Agents always finish their turn first (60s drain),
 * extensions update with the bridge; "Other versions" picks a specific release, and
 * a downgrade needs its own confirmation.
 */
export default function BridgeUpdateSection({ bridge, id, ready }: { bridge: Bridge; id: string; ready: boolean }) {
  const [updateBridge] = useUpdateBridgeMutation();
  const choices = bridgeUpdateChoices(bridge);
  const defaultTarget = choices.find((choice) => choice.artifact_available)?.version || '';
  const [picking, setPicking] = useState(false);
  const [target, setTarget] = useState(defaultTarget);
  const [downgradeConfirmed, setDowngradeConfirmed] = useState(false);
  const [busy, setBusy] = useState(false);
  const [sendError, setSendError] = useState('');
  const [started, setStarted] = useState('');
  const [dismissed, setDismissed] = useState('');

  const choice = choices.find((c) => c.version === (target || defaultTarget));
  const updating = isBridgeUpdating(bridge);
  const unavailable = isUpdateUnavailableForTarget(bridge);
  const hubFailure = bridge.update_status === 'failed' ? String(bridge.update_error || 'Update failed') : '';
  const failure = sendError || (hubFailure && dismissed !== hubFailure ? hubFailure : '');
  const installed = String(bridge.version || '').replace(/^v/, '');
  const phase: BridgeUpdatePhase = busy || updating ? 'running'
    : failure ? 'failed'
    : started && installed === started.replace(/^v/, '') ? 'done' : 'idle';
  const hasUpdate = Boolean(choice && (picking || (bridge.update_available && !unavailable)));

  async function send(version: string) {
    const picked = choices.find((c) => c.version === version);
    if (!picked?.artifact_available || (picked.downgrade && !downgradeConfirmed)) return;
    setBusy(true);
    setSendError('');
    setDismissed(hubFailure);
    try {
      await updateBridge({
        bridgeId: id, targetVersion: picked.version, allowDowngrade: Boolean(picked.downgrade && downgradeConfirmed),
        force: false, updateExtensions: true, drainTimeoutSeconds: 60,
      }).unwrap();
      setStarted(picked.version);
      setPicking(false);
      setDowngradeConfirmed(false);
    } catch (err: any) {
      setSendError(String(err?.data?.error?.message || err?.error || err?.message || 'Could not start the update'));
    } finally {
      setBusy(false);
    }
  }

  const agents = getActiveTaskCount(bridge);
  const progress = typeof bridge.update_progress === 'number' && bridge.update_progress > 0 ? ` (${bridge.update_progress}%)` : '';
  const versions = choices.length > 1 || picking ? (
    picking ? (
      <div className="flex flex-wrap items-center gap-2">
        <Select aria-label="Version" data-debug-id={`settings-bridge-update-target-${id}`} value={choice?.version || ''}
          onChange={(value) => { setTarget(value); setDowngradeConfirmed(false); }}>
          {choices.map((c) => <option key={c.version} value={c.version} disabled={!c.artifact_available}>{bridgeUpdateChoiceLabel(c)}</option>)}
        </Select>
        {choice?.downgrade ? <label className="flex items-center gap-2 text-sm text-warning">
          <input type="checkbox" data-debug-id="settings-bridge-downgrade-confirm" checked={downgradeConfirmed}
            onChange={(event) => setDowngradeConfirmed(event.target.checked)} />
          Downgrade from {vLabel(installed)}
        </label> : null}
      </div>
    ) : <Button size="sm" variant="ghost" data-debug-id={`settings-bridge-update-versions-${id}`} onClick={() => setPicking(true)}>Other versions</Button>
  ) : null;

  return (
    <BridgeUpdatePanel
      debugId={`settings-bridge-update-${id}`}
      buttonDebugId={`settings-bridge-update-btn-${id}`}
      current={formatBridgeVersion(bridge) || vLabel(installed)}
      target={vLabel(started && phase !== 'idle' ? started : choice?.version || '')}
      phase={phase}
      hasUpdate={hasUpdate}
      upToDate={!hasUpdate && !unavailable && Boolean(bridge.latest_version)}
      status={updating ? bridgeUpdateStatusLabel(bridge) + progress : 'Starting the update…'}
      error={failure}
      note={unavailable && !picking ? updateAvailabilityLabel(bridge)
        : agents > 0 ? `${agents} agent${agents === 1 ? ' is' : 's are'} working. They finish their turn first.` : undefined}
      updateDisabled={!ready || !choice?.artifact_available || Boolean(choice?.downgrade && !downgradeConfirmed)}
      updateTitle={!ready ? 'The bridge must be online to update.' : undefined}
      versions={versions}
      onUpdate={() => void send(choice?.version || '')}
      onRetry={() => void send(started || choice?.version || '')}
      onDismiss={() => { setSendError(''); setDismissed(hubFailure); setStarted(''); }}
    />
  );
}
