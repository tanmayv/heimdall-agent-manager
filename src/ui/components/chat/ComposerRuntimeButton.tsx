/**
 * The composer's send button while there is nothing to send: one round control for
 * the agent's runtime (composerRuntimeAction.ts). No label above it; the colour says
 * how drastic it is and the accessible name says what it does. Force stop asks once.
 */
import React, { useState } from 'react';
import { Icon } from '@ui';
import { Popover } from '../ui/composites/Popover';
import { COMPOSER_RUNTIME_LABEL, type ComposerRuntimeKind } from './composerRuntimeAction';

const LOOK: Record<ComposerRuntimeKind, string> = {
  interrupt: 'bg-[var(--color-text-primary)] text-[var(--color-accent-fg)]',
  stop: 'bg-danger text-[var(--color-text-primary)]',
  start: 'bg-success text-[var(--color-accent-fg)]',
  force_stop: 'bg-warning text-[var(--color-accent-fg)]',
};

function Glyph({ kind, size }: { kind: ComposerRuntimeKind; size: number }) {
  if (kind === 'start') return <Icon name="play" size={size} />;
  const side = Math.round(size * 0.6);
  return <span aria-hidden="true" className="block rounded-[2px] bg-current" style={{ width: side, height: side }} />;
}

export function ComposerRuntimeButton({ kind, onAction, debugPrefix: p, className, morph = false, agentLabel, bridgeLabel }: {
  kind: ComposerRuntimeKind;
  onAction: (kind: ComposerRuntimeKind) => void;
  debugPrefix: string;
  /** Size and shape of the send button it stands in for. */
  className: string;
  morph?: boolean;
  agentLabel?: string;
  bridgeLabel?: string;
}) {
  const [confirming, setConfirming] = useState(false);
  const label = COMPOSER_RUNTIME_LABEL[kind];
  const button = (
    <button
      type="button"
      data-debug-id={`${p}-composer-runtime-btn`}
      data-kind={kind}
      {...(morph ? { 'data-composer-morph-send': '' } : {})}
      aria-label={label}
      title={label}
      onClick={kind === 'force_stop' ? undefined : () => onAction(kind)}
      className={`grid shrink-0 place-items-center transition-colors ${LOOK[kind]} ${className}`}
    >
      <Glyph kind={kind} size={morph ? 20 : 18} />
    </button>
  );
  if (kind !== 'force_stop') return button;
  const confirm = () => { setConfirming(false); onAction('force_stop'); };
  return (
    <Popover trigger={button} open={confirming} onOpenChange={setConfirming} side="top" align="end" label="Force stop the agent" className="w-72 p-3">
      <div data-debug-id={`${p}-composer-force-stop-confirm`} className="text-xs">
        <div className="font-semibold text-primary">{`Force stop ${agentLabel || 'the agent'}?`}</div>
        <div className="mt-0.5 text-secondary">{`Ends the process${bridgeLabel ? ` on ${bridgeLabel}` : ''} without waiting. The conversation stays.`}</div>
        {/* Force stop comes first so it takes focus: Enter confirms, Esc cancels. */}
        <div className="mt-2.5 flex flex-row-reverse gap-1.5">
          <button type="button" data-debug-id={`${p}-composer-force-stop-confirm-btn`} onClick={confirm}
            className="rounded-[var(--radius-sm)] bg-warning px-2.5 py-1 font-medium text-[var(--color-accent-fg)]">Force stop</button>
          <button type="button" data-debug-id={`${p}-composer-force-stop-cancel-btn`} onClick={() => setConfirming(false)}
            className="rounded-[var(--radius-sm)] border border-subtle px-2.5 py-1 text-primary hover:bg-neutral-soft">Cancel</button>
        </div>
      </div>
    </Popover>
  );
}
