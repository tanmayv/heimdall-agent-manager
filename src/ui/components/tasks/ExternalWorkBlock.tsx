import React, { useEffect, useState } from 'react';
import { useSelector } from 'react-redux';
import { Text } from '@ui';
import { selectActiveVaultKey } from '../../store/vaultSlice';
import { externalKindLabel, fetchExternalAgent, type ExternalAgentView } from '../../api/externalAgent';
import type { ExternalWorkStatus } from './externalWork';

/**
 * Says that an external agent does this task, and links to the session
 * working on it (12.7 R2). The sealed link opens on this device.
 */
export function ExternalWorkBlock({ taskId, status }: { taskId: string; status: ExternalWorkStatus }) {
  const activeKey = useSelector(selectActiveVaultKey);
  const [view, setView] = useState<ExternalAgentView | null>(null);
  // Only an external holder has a session to link.
  const holder = status.externalHolder ? status.holderInstanceId : '';
  useEffect(() => {
    let live = true;
    setView(null);
    if (!holder) return () => { live = false; };
    fetchExternalAgent(holder).then((v) => { if (live) setView(v); }).catch(() => { if (live) setView(null); });
    return () => { live = false; };
  }, [holder, activeKey]);
  const debug = (role: string) => `task-external-${role}-${taskId}`;
  return (
    <div data-debug-id={debug('block')} className="space-y-1">
      <Text as="p" role="label">External agent</Text>
      {status.stage === 'in_review' && (
        <Text as="p" role="body-sm" tone="muted" data-debug-id={debug('in-review')}>
          In review. {holder ? 'The external session below picks up any rework.' : 'An external session picks up any rework.'}
        </Text>
      )}
      {status.stage === 'bridge_holder' && (
        <Text as="p" role="body-sm" tone="muted" data-debug-id={debug('bridge-holder')}>
          {status.bridgeWorking
            ? 'A Bridge agent is still working on this task from before it moved to external agents. Let it finish or stop it; then an external session can take it.'
            : 'A Bridge agent still holds this task from before it moved to external agents. It will not be restarted. An external session takes it over with work.start, which stops that agent first and asks the session to retry.'}
        </Text>
      )}
      {status.stage === 'waiting' && (
        <Text as="p" role="body-sm" tone="muted" data-debug-id={debug('waiting')}>
          Waiting for an external agent. A session takes it with work.start over MCP, or ham-ctl lease claim.
        </Text>
      )}
      {holder && (
        <Text as="p" role="body-sm" data-debug-id={debug('holder')}>
          {view ? `${view.label || 'External session'} · ${externalKindLabel(view.kind)}` : 'An external session holds it'}
          {view?.conversation_url ? (
            <>
              {' · '}
              <a href={view.conversation_url} target="_blank" rel="noopener noreferrer" className="text-accent underline" data-debug-id={debug('open-session')}>
                Open session
              </a>
            </>
          ) : view?.linkUnavailable ? ' · unlock this device to see the session link' : ''}
        </Text>
      )}
    </div>
  );
}
