import { buildRouteHash } from '../../utils/appLocation';
import { useEffect, useState } from 'react';
import { Alert, Button, Checkbox, Input, Modal, ModalBody, ModalFooter, Panel, Spinner, StatusPill, Text } from '@ui';
import type { DesktopBridgeManagerApi } from '../../bridge/desktopBridge';
import { bridgeProfileLabel, desktopBridgeStatusLabel } from '../../bridge/desktopBridge';
import { overrideApprovalPageOpener, runDesktopBridgeOperation } from '../../bridge/desktopBridgeSession';
import { hasBridgeIdentityReview } from '../../bridge/useBridgeIdentityState';
import { useThisMachineBridge } from '../../bridge/useThisMachineBridge';
import BridgeOperationFeedback from '../bridge/BridgeOperationFeedback';
import BridgeProfileInventory from './BridgeProfileInventory';
import { IdentityStep, MachineSteps } from '../bridge/LocalBridgeFlow';
import { RECOVERY_KEY_REQUIRED_MESSAGE, RecoveryKeyRequiredAlert, useHasRecoveryKey } from '../devices/RecoveryKeyRequired';
import { setupRail } from '../setup/setupWizardModel';
import BridgeOperationRail from '../bridge/BridgeOperationRail';
import type { SetupStep } from '../setup/setupWizardModel';

/** Settings hosts the same detector/install/identity/update as /setup.
 * Completion never marks first-run setup seen or visits Agents/Projects. */
export default function ThisMachineCard({ manager, onBridgeId, onSetupComplete, onUpdate }: {
  manager: DesktopBridgeManagerApi;
  onBridgeId?: (bridgeId: string) => void; onSetupComplete?: () => void;
  onUpdate?: (bridgeId: string) => void;
}) {
  const detection = useThisMachineBridge(manager);
  const { config, status, phase, bridgeId, session, refresh } = detection;
  const [flow, setFlow] = useState(() => session.operation === 'setup' || hasBridgeIdentityReview());
  const [step, setStep] = useState<SetupStep>(() => hasBridgeIdentityReview() ? 'identity' : 'detect');
  const [confirm, setConfirm] = useState<'uninstall' | 'reenroll' | ''>('');
  const [purge, setPurge] = useState(true);
  const [editingHub, setEditingHub] = useState(false);
  const [hubDraft, setHubDraft] = useState('');
  const [error, setError] = useState('');
  const busy = Boolean(session.operation || status?.busy);
  // REQ-RKB-3: no new bridge and no re-enroll (both need a bridge approval) until the
  // account has a recovery key; the warning says why and links to where it is created.
  const hasRecoveryKey = useHasRecoveryKey();
  const showRecoveryKeyWarning = !hasRecoveryKey && (phase === 'absent' || (phase === 'present' && Boolean(status?.needs_reenrollment)));
  // Closing the presentation must not strand the app-lifetime operation/review.
  const resumableSetup = session.operation === 'setup' || hasBridgeIdentityReview()
    || (session.lastRun?.kind === 'setup' && Boolean(session.wizard.failedStep || session.wizard.cancelled));
  const label = phase === 'loading' ? { label: 'Checking this machine', tone: 'muted' }
    : phase === 'absent' ? { label: 'No bridge linked to this account', tone: 'muted' }
    : phase === 'error' ? { label: 'Status unavailable', tone: 'danger' }
    : desktopBridgeStatusLabel(status);
  useEffect(() => { onBridgeId?.(bridgeId); }, [bridgeId, onBridgeId]);
  useEffect(() => overrideApprovalPageOpener(() => { setFlow(true); setStep('identity'); }), []);
  const setupFlow = phase !== 'present' || step === 'identity' || session.operation === 'setup';
  const finish = () => { setFlow(false); setStep('detect'); onSetupComplete?.(); void refresh(); };
  const run = async (kind: 'update' | 'reenroll' | 'uninstall') => {
    if (phase !== 'present' || !config || !status || busy) return;
    if (kind === 'reenroll' && !hasRecoveryKey) return;
    setError('');
    const matchedRow = detection.bridges.find((b: any) => String(b.bridge_id || b.id || '') === bridgeId);
    const failure = await runDesktopBridgeOperation(manager, kind,
      { hub: config.hubUrl, profile: String(status.profile || '') },
      kind === 'uninstall'
        ? { purge }
        : kind === 'reenroll'
          ? { bridgeId }
          : matchedRow?.latest_version
            ? { version: String(matchedRow.latest_version) }
            : {});
    if (failure) setError(failure);

  };
  return (
    // The bridge's version, ID and Hub status live on its own page (Update opens it);
    // this card shows what only this computer knows: the local service and profile.
    <Panel data-debug-id="settings-this-machine-card" className="mt-4 min-w-0">
      <div className="min-w-0 space-y-2">
        <div className="flex flex-wrap items-center gap-2">
          <Text as="h2" role="heading">This machine</Text>
          <StatusPill data-debug-id="settings-this-machine-status" tone={label.tone === 'muted' ? 'neutral' : label.tone as 'success' | 'warning' | 'danger'}>{label.label}</StatusPill>
        </div>
        {phase === 'present' ? <Text as="p" role="caption" tone="muted" className="break-words">Profile <Text as="span" role="code-sm" tone="primary" data-debug-id="settings-this-machine-profile">{bridgeProfileLabel(status?.profile)}</Text></Text> : null}
        {phase === 'present' && status?.needs_reenrollment ? <Text as="p" role="body-sm" tone="danger" data-debug-id="settings-this-machine-reenroll-hint">The Hub no longer accepts this bridge ({status.reenroll_reason || 'revoked'}). Re-enroll it to reconnect.</Text> : null}
        {config ? <Text as="p" role="caption" tone="muted" className="break-all">Hub <Text as="span" role="code-sm" data-debug-id="settings-this-machine-hub">{config.hubUrl}</Text></Text> : null}
      </div>
      {phase === 'loading' ? <div data-debug-id="settings-this-machine-loading" role="status" className="mt-4 flex items-center gap-2"><Spinner size="sm" /><Text as="span" role="body-sm" tone="muted">Checking your bridges and this machine…</Text></div> : null}
      {detection.accountBridgeIds && (phase === 'present' || phase === 'absent') ? <div className="mt-4"><BridgeProfileInventory profiles={detection.profiles} accountBridgeIds={detection.accountBridgeIds} debugId="settings-detected-profiles" /></div> : null}
      <div className="mt-4" data-debug-id="settings-this-machine-actions">
        <div className="flex flex-wrap gap-2">
          <Button variant="ghost" size="sm" data-debug-id="settings-this-machine-open-setup-btn" disabled={busy || (phase !== 'present' && phase !== 'absent')} onClick={() => { window.location.hash = buildRouteHash('/setup', ''); }}>Open setup wizard</Button>
          {!flow && resumableSetup ? <Button variant="primary" size="sm" data-debug-id="settings-this-machine-resume-btn" onClick={() => setFlow(true)}>Resume setup</Button> : null}
          {phase === 'absent' && !flow && !resumableSetup ? <Button variant="primary" size="sm" data-debug-id="settings-this-machine-setup-btn" disabled={busy || !hasRecoveryKey} onClick={() => { if (phase === 'absent' && !busy && hasRecoveryKey) window.location.hash = buildRouteHash('/setup', ''); }}>Install bridge on this machine</Button> : null}
          {phase === 'present' ? <>
            <Button variant="secondary" size="sm" data-debug-id="settings-this-machine-update-btn" disabled={busy} onClick={() => onUpdate ? onUpdate(bridgeId) : void run('update')}>Update</Button>
            <Button variant="secondary" size="sm" data-debug-id="settings-this-machine-reenroll-btn" disabled={busy || !hasRecoveryKey} title={hasRecoveryKey ? undefined : RECOVERY_KEY_REQUIRED_MESSAGE} onClick={() => setConfirm('reenroll')}>Re-enroll</Button>
            <Button variant="danger" size="sm" data-debug-id="settings-this-machine-uninstall-btn" disabled={busy} onClick={() => setConfirm('uninstall')}>Uninstall</Button>
            <Button variant="secondary" size="sm" data-debug-id="settings-this-machine-manage-btn" onClick={() => { setFlow(true); setStep('detect'); }}>Manage</Button>
          </> : null}
          {phase === 'error' ? <Button variant="secondary" size="sm" data-debug-id="settings-this-machine-retry" onClick={() => void refresh()}>Check again</Button> : null}
          {phase === 'absent' && !busy && !flow ? <Button variant="ghost" size="sm" data-debug-id="settings-this-machine-hub-edit" onClick={() => { setHubDraft(config?.hubUrl || ''); setEditingHub(true); }}>Change Hub</Button> : null}
        </div>
      </div>
      {showRecoveryKeyWarning ? <div className="mt-3"><RecoveryKeyRequiredAlert debugId="settings-this-machine-recovery-key-required" /></div> : null}
      {detection.error || error ? <div className="mt-3" data-debug-id="settings-this-machine-error"><Alert tone="danger">{error || detection.error}</Alert></div> : null}
      <BridgeOperationFeedback manager={manager} />
      {flow ? <div data-debug-id="settings-local-bridge-flow" className={"mt-6 grid min-w-0 gap-6 border-t border-subtle pt-6 " + (setupFlow ? "lg:grid-cols-[9rem_minmax(0,1fr)]" : "")}>
        {setupFlow ? <BridgeOperationRail className="lg:border-r lg:border-subtle lg:pr-3" items={setupRail(step, phase === 'present').slice(0, 3)} label="Bridge setup" debugId="settings-local-flow-rail" /> : null}
        <div className="flex min-w-0 flex-col gap-6 [overflow-wrap:anywhere]">
        {step === 'identity' ? <IdentityStep onDone={finish} onBack={() => setStep('install')} />
          : <MachineSteps manager={manager} step={step} onStep={setStep} onConnected={() => {}} onContinue={finish} onUpdate={onUpdate} />}
        <Button variant="ghost" size="sm" data-debug-id="settings-local-flow-close" onClick={() => setFlow(false)}>Back to Bridges</Button>
        </div>
      </div> : null}
      {editingHub ? <div className="mt-4 flex flex-col gap-2 sm:flex-row">
        <Input data-debug-id="settings-this-machine-hub-input" aria-label="Hub URL" value={hubDraft} onChange={setHubDraft} />
        <Button data-debug-id="settings-this-machine-hub-save" onClick={async () => {
          try {
            const result = await manager.setHubUrl(hubDraft.trim());
            if (!result.ok) throw new Error(result.error || 'Invalid Hub URL.');
            setEditingHub(false); void refresh();
          } catch (err: any) { setError(String(err?.message || err)); }
        }}>Save</Button>
        <Button variant="secondary" data-debug-id="settings-this-machine-hub-cancel" onClick={() => setEditingHub(false)}>Cancel</Button>
      </div> : null}
      {confirm ? <Modal open onOpenChange={(next) => { if (!next) setConfirm(''); }} title={confirm === 'uninstall' ? 'Uninstall the bridge from this machine?' : 'Re-enroll this bridge?'} size="sm">
        <ModalBody className="space-y-3">
          {confirm === 'uninstall' ? <>
            <Text role="body-sm" tone="muted">The service and credentials on this machine are removed. The bridge stays offline on the Hub so you can reuse its identity.</Text>
            <Checkbox data-debug-id="settings-this-machine-purge" checked={purge} onChange={setPurge} label="Also delete logs and agent data" />
          </> : <Text role="body-sm" tone="muted">The bridge disconnects until you approve its pairing request. Its identity and history are kept.</Text>}
        </ModalBody>
        <ModalFooter>
          <Button variant="secondary" data-debug-id="settings-this-machine-confirm-cancel" onClick={() => setConfirm('')}>Cancel</Button>
          <Button variant={confirm === 'uninstall' ? 'danger' : 'primary'} data-debug-id="settings-this-machine-confirm-ok" disabled={confirm === 'reenroll' && !hasRecoveryKey} onClick={() => { const kind = confirm; setConfirm(''); void run(kind); }}>{confirm === 'uninstall' ? 'Uninstall' : 'Re-enroll'}</Button>
        </ModalFooter>
      </Modal> : null}
    </Panel>
  );
}
