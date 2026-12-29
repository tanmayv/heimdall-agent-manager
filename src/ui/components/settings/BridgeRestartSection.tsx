import { useEffect, useRef, useState } from 'react';
import { Alert, Button, Modal, Text } from '@ui';
import { type Bridge, useListBridgesQuery, useRestartBridgeMutation } from '../../api/endpoints/bridgeSupport';
import { apiErrorText } from '../../api/cookieFetch';
import { getActiveTaskCount } from './bridgeUpdate.ts';
import {
  RESTART_TIMEOUT,
  bridgeRestartAvailability,
  bridgeRestartPhase,
  restartAgentsLine,
  restartErrorText,
  type RestartTracking,
} from './bridgeRestart.ts';

// Settings › Bridges › <bridge>: restart the bridge and its terminal (PTY) host
// (REQ-BRR-3/4). Confirmation first; then the card follows the hub record from
// "Restarting…" to "Back online", or says what failed and what to do.
export default function BridgeRestartSection({ bridge, id, name, online, now: nowProp }: {
  bridge: Bridge;
  id: string;
  name: string;
  online: boolean;
  /** Test seam for the clock. */
  now?: () => number;
}) {
  const now = nowProp ?? Date.now;
  const [restartBridge, restarting] = useRestartBridgeMutation();
  const [confirm, setConfirm] = useState(false);
  const [error, setError] = useState('');
  const [tracking, setTracking] = useState<RestartTracking>({ startedAt: 0, seenDown: false });
  const [clock, setClock] = useState(() => now());
  const pending = useRef(false);

  const phase = bridgeRestartPhase(bridge, online, tracking, clock);
  // Poll the list while waiting: the old process goes away and the new one says hello.
  useListBridgesQuery(undefined, { pollingInterval: phase === 'restarting' ? 3000 : 0 });
  useEffect(() => {
    if (tracking.startedAt && !tracking.seenDown && (bridge.update_status === 'bridge_restarting' || !online)) {
      setTracking((t) => ({ ...t, seenDown: true }));
    }
  }, [bridge.update_status, online, tracking.startedAt, tracking.seenDown]);
  useEffect(() => {
    if (phase !== 'restarting') return;
    const timer = setInterval(() => setClock(now()), 1000);
    return () => clearInterval(timer);
  }, [phase, now]);

  const availability = bridgeRestartAvailability(bridge, online);
  const busy = restarting.isLoading || phase === 'restarting';

  async function restart() {
    if (pending.current) return;
    pending.current = true;
    setError('');
    try {
      await restartBridge({ bridgeId: id }).unwrap();
      const started = now();
      setClock(started);
      setTracking({ startedAt: started, seenDown: false });
      setConfirm(false);
    } catch (e) {
      setError(restartErrorText(apiErrorText(e, '')));
      setConfirm(false);
    } finally {
      pending.current = false;
    }
  }

  const agents = restartAgentsLine(getActiveTaskCount(bridge));
  return <section className="space-y-3" aria-labelledby={`bridge-restart-${id}`} data-debug-id={`settings-bridge-restart-${id}`}>
    <Text as="h2" role="heading" id={`bridge-restart-${id}`}>Restart</Text>
    <div className="flex flex-wrap items-center justify-between gap-3">
      <Text role="body-sm" tone="muted" className="min-w-0 flex-1">Restarts the bridge and its terminal host on this machine.</Text>
      <Button size="sm" variant="secondary" data-debug-id={`settings-bridge-restart-btn-${id}`}
        disabled={!availability.enabled || busy} loading={busy}
        aria-describedby={availability.enabled ? undefined : `settings-bridge-restart-reason-${id}`}
        onClick={() => { setError(''); setConfirm(true); }}>Restart bridge</Button>
    </div>
    {!availability.enabled && !busy ? <Text as="p" role="caption" tone="muted" id={`settings-bridge-restart-reason-${id}`} data-debug-id={`settings-bridge-restart-reason-${id}`}>{availability.reason}</Text> : null}

    {phase === 'restarting' ? <Alert tone="info" data-debug-id={`settings-bridge-restart-progress-${id}`} title="Restarting…">
      {bridge.update_status === 'bridge_restarting' && bridge.update_message ? bridge.update_message : `Waiting for ${name} to come back.`}
    </Alert> : null}
    {phase === 'back_online' ? <Alert tone="success" data-debug-id={`settings-bridge-restart-done-${id}`}
      onDismiss={() => setTracking({ startedAt: 0, seenDown: false })}>{name} restarted and is back online.</Alert> : null}
    {phase === 'failed' ? <Alert tone="danger" data-debug-id={`settings-bridge-restart-failed-${id}`} title="Restart failed">
      {restartErrorText(bridge.update_error || bridge.update_message || '')}
    </Alert> : null}
    {phase === 'timed_out' ? <Alert tone="danger" data-debug-id={`settings-bridge-restart-timeout-${id}`} title="Still restarting"
      onDismiss={() => setTracking({ startedAt: 0, seenDown: false })}>{RESTART_TIMEOUT}</Alert> : null}
    {error ? <Alert tone="danger" data-debug-id={`settings-bridge-restart-error-${id}`} onDismiss={() => setError('')}>{error}</Alert> : null}

    <Modal open={confirm} size="sm" onOpenChange={(open) => { if (!pending.current) setConfirm(open); }}
      title={`Restart ${name}?`} data-debug-id={`settings-bridge-restart-dialog-${id}`}>
      <Modal.Body>
        <div className="space-y-2">
          <Text>Live terminal and agent sessions on this bridge are interrupted. Agents start again the next time they're needed.</Text>
          {agents ? <Text role="body-sm" tone="muted" data-debug-id={`settings-bridge-restart-agents-${id}`}>{agents}</Text> : null}
        </div>
      </Modal.Body>
      <Modal.Footer>
        <Button variant="secondary" data-debug-id={`settings-bridge-restart-cancel-${id}`} disabled={restarting.isLoading} onClick={() => setConfirm(false)}>Cancel</Button>
        <Button variant="primary" data-debug-id={`settings-bridge-restart-confirm-${id}`} loading={restarting.isLoading} onClick={() => void restart()}>Restart</Button>
      </Modal.Footer>
    </Modal>
  </section>;
}
