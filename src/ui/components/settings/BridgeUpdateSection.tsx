import { useState } from 'react';
import { Button, Select } from '@ui';
import { type Bridge, useListBridgesQuery, useUpdateBridgeMutation } from '../../api/endpoints/bridgeSupport';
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

/** Bridge list refresh while an update runs: the bridge reports progress to the Hub, not to this page. */
export const BRIDGE_UPDATE_POLL_MS = 2000;

/**
 * Hub-driven bridge update on a bridge's Settings page, in the same panel the setup
 * wizard uses for this machine. Update lets agents finish their turn first (60s drain);
 * "Update now" (force) stops them mid-turn, before starting or while the drain waits.
 * Extensions update with the bridge; "Other versions" picks a specific release, and
 * a downgrade needs its own confirmation. While an update runs the bridge list polls
 * so progress and "Update completed" show without reopening the page.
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
  const [startedDowngrade, setStartedDowngrade] = useState(false);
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
  // Poll until the update ends: done (installed == started), failed, or no longer running.
  const watching = busy || updating || Boolean(started && phase !== 'done' && phase !== 'failed');
  useListBridgesQuery(undefined, { pollingInterval: BRIDGE_UPDATE_POLL_MS, skip: !watching });

  /**
   * resume: the update already started (Retry, or Update now while it drains) reuses
   * its downgrade consent. force: skip the drain; agents are stopped mid-turn.
   */
  async function send(version: string, { force = false, resume = false } = {}) {
    const picked = choices.find((c) => c.version === version);
    const allowDowngrade = resume ? startedDowngrade : Boolean(picked?.downgrade && downgradeConfirmed);
    if (!picked?.artifact_available || (picked.downgrade && !allowDowngrade)) return;
    setBusy(true);
    setSendError('');
    setDismissed(hubFailure);
    try {
      await updateBridge({
        bridgeId: id, targetVersion: picked.version, allowDowngrade,
        force, updateExtensions: true, drainTimeoutSeconds: force ? 0 : 60,
      }).unwrap();
      setStarted(picked.version);
      setStartedDowngrade(allowDowngrade);
      setPicking(false);
      setDowngradeConfirmed(false);
    } catch (err: any) {
      setSendError(String(err?.data?.error?.message || err?.error || err?.message || 'Could not start the update'));
    } finally {
      setBusy(false);
    }
  }

  const agents = getActiveTaskCount(bridge);
  const agentsLine = `${agents} agent${agents === 1 ? ' is' : 's are'} working.`;
  // The bridge is waiting for busy agents ("draining"): Update now ends the wait.
  const draining = !busy && bridge.update_status === 'draining';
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
      note={phase === 'running' ? (draining ? 'Update now stops the agents mid-turn.' : undefined)
        : unavailable && !picking ? updateAvailabilityLabel(bridge)
        : agents > 0 ? `${agentsLine} Update lets them finish their turn; Update now stops them mid-turn.` : undefined}
      updateDisabled={!ready || !choice?.artifact_available || Boolean(choice?.downgrade && !downgradeConfirmed)}
      updateTitle={!ready ? 'The bridge must be online to update.' : undefined}
      versions={versions}
      onUpdate={() => void send(choice?.version || '')}
      // While draining the bridge only ends the running update's wait; an update started
      // elsewhere (page reopened) has no `started` here, so the default target stands in.
      onForce={phase === 'running' ? (draining ? () => void send(started || choice?.version || '', { force: true, resume: Boolean(started) }) : undefined)
        : agents > 0 ? () => void send(choice?.version || '', { force: true }) : undefined}
      onRetry={() => void send(started || choice?.version || '', { resume: Boolean(started) })}
      onDismiss={() => { setSendError(''); setDismissed(hubFailure); setStarted(''); setStartedDowngrade(false); }}
    />
  );
}
