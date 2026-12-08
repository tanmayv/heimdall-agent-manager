import type { ReactNode } from 'react';
import { Alert, Button, Spinner, StatusPill, Text } from '@ui';
import BridgeOperationRail from './BridgeOperationRail';

export type BridgeUpdatePhase = 'idle' | 'running' | 'done' | 'failed';

/**
 * The one bridge update surface: the setup wizard's machine step (local updater)
 * and every bridge page in Settings (Hub-driven update) render this. Callers adapt
 * their own state into a phase; this component never talks to a bridge.
 *
 * idle: version row (+ "Update available" or "Up to date") and the Update button,
 *   plus "Update now" when the caller offers a forced update (onForce).
 * running: Review → Update → Result rail, one status line, optional Cancel and
 *   "Update now" (onForce, e.g. while the update waits for busy agents).
 * done / failed: an alert; a failure offers Retry and Cancel (dismiss).
 */
export default function BridgeUpdatePanel({
  debugId, buttonDebugId = debugId + '-btn', versionDebugId = debugId + '-version',
  current, target = '', phase, hasUpdate, upToDate = !hasUpdate, status = '', error = '', note,
  updateDisabled = false, updateTitle, versions, onUpdate, onForce, onCancel, onRetry, onDismiss, onCopyLog,
}: {
  debugId: string;
  buttonDebugId?: string;
  versionDebugId?: string;
  /** Installed version, already formatted (e.g. "v0.5.134"). */
  current: string;
  /** Version the update installs (or is installing), formatted. */
  target?: string;
  phase: BridgeUpdatePhase;
  hasUpdate: boolean;
  /** Show "Up to date" when idle without an update (false when the catalog is unknown). */
  upToDate?: boolean;
  status?: string;
  error?: string;
  /** One line under the Update button (or the running status), e.g. busy agents. */
  note?: ReactNode;
  updateDisabled?: boolean;
  updateTitle?: string;
  /** Optional version chooser shown beside the Update button. */
  versions?: ReactNode;
  onUpdate?: () => void;
  /** "Update now": update without waiting for busy agents. Omit to hide the button. */
  onForce?: () => void;
  onCancel?: () => void;
  onRetry?: () => void;
  onDismiss?: () => void;
  onCopyLog?: () => void;
}) {
  const running = phase === 'running';
  const showFooter = running || phase === 'done' || phase === 'failed' || (hasUpdate && onUpdate) || versions;
  return (
    <section data-debug-id={debugId} aria-label="Version" className="overflow-hidden rounded-xl border border-subtle bg-surface">
      <div className="flex flex-wrap items-center gap-3 px-4 py-3">
        <Text as="span" role="body" tone="muted" className="w-20 shrink-0">Version</Text>
        <Text as="span" role="code" data-debug-id={versionDebugId}>{running && target ? `${current || 'Unknown'} → ${target}` : current || 'Unknown'}</Text>
        {phase === 'idle' && hasUpdate ? <StatusPill tone="warning" data-debug-id={debugId + '-available'}>Update available: {target}</StatusPill>
          : (phase === 'idle' || phase === 'done') && upToDate ? <StatusPill tone="neutral">Up to date</StatusPill> : null}
      </div>
      {showFooter ? (
        <div className="space-y-3 border-t border-subtle p-4">
          {running ? <>
            <BridgeOperationRail label="Update" debugId={debugId + '-rail'} items={[
              { id: 'review', label: 'Review', state: 'done' },
              { id: 'update', label: 'Update', state: 'current' },
              { id: 'result', label: 'Result', state: 'todo' },
            ]} />
            <p role="status" className="flex items-center gap-2 text-sm text-muted"><Spinner size="sm" />{status || 'Updating…'}</p>
            {onForce || onCancel ? <div className="flex flex-wrap items-center gap-2">
              {onForce ? <Button size="sm" variant="secondary" data-debug-id={debugId + '-force'} onClick={onForce}>Update now</Button> : null}
              {onCancel ? <Button size="sm" variant="ghost" data-debug-id={debugId + '-cancel'} onClick={onCancel}>Cancel</Button> : null}
            </div> : null}
            {note ? <Text role="body-sm" tone="muted">{note}</Text> : null}
          </> : phase === 'done' ? (
            <Alert tone="success">Update completed</Alert>
          ) : phase === 'failed' ? <>
            <Alert tone="danger">Update failed{error ? `: ${error}` : ''}</Alert>
            <div className="flex flex-wrap items-center gap-2">
              {onRetry ? <Button size="sm" variant="secondary" data-debug-id={debugId + '-retry'} onClick={onRetry}>Retry update</Button> : null}
              {onDismiss ? <Button size="sm" variant="ghost" data-debug-id={debugId + '-dismiss'} onClick={onDismiss}>Cancel</Button> : null}
              <span className="flex-1" />
              {onCopyLog ? <Button size="sm" variant="ghost" onClick={onCopyLog}>Copy log</Button> : null}
            </div>
          </> : <>
            <div className="flex flex-wrap items-center gap-2">
              {hasUpdate && onUpdate ? <Button variant="primary" size="sm" data-debug-id={buttonDebugId} disabled={updateDisabled}
                title={updateTitle} onClick={onUpdate}>Update to {target}</Button> : null}
              {hasUpdate && onForce ? <Button variant="secondary" size="sm" data-debug-id={debugId + '-force'} disabled={updateDisabled}
                title={updateTitle} onClick={onForce}>Update now</Button> : null}
              <span className="flex-1" />
              {versions}
            </div>
            {note ? <Text role="body-sm" tone="muted">{note}</Text> : null}
          </>}
        </div>
      ) : null}
    </section>
  );
}
