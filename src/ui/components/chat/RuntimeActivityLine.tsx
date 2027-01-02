import { Icon } from '@ui';
import WorkingRings from './WorkingRings';
import type { RuntimeLine, RuntimeLineAction } from './runtimeActivityModel';

/**
 * The agent's runtime step (runtimeActivityModel.ts), in the same place and style as
 * "Working…": rings and shimmering text while a step is in progress, a check when it
 * is done, amber with its one action when it failed, and an x when it can be called off.
 */
export function RuntimeActivityLine({ line, busy = false, onAction, onCancel }: {
  line: RuntimeLine | null;
  busy?: boolean;
  onAction: (id: RuntimeLineAction) => void;
  onCancel: () => void;
}) {
  if (!line) return null;
  const progress = line.tone === 'progress';
  return (
    <div data-debug-id="conversation-runtime-activity" data-tone={line.tone} role="status" aria-live="polite" aria-atomic="true"
      className="msg flex min-w-0 max-w-full items-center gap-2 overflow-hidden py-1 text-xs">
      {progress ? <WorkingRings size={18} />
        : <Icon name={line.tone === 'warning' ? 'alert' : 'check'} size={14} className={`shrink-0 ${line.tone === 'warning' ? 'text-warning' : 'text-muted'}`} />}
      <span key={line.key} className={`agent-action-in min-w-0 ${line.tone === 'warning' ? 'break-words' : 'truncate'} ${progress ? 'agent-action-detail' : line.tone === 'warning' ? 'text-warning' : 'text-muted'}`} title={line.text}>
        {line.text}
      </span>
      {line.action ? (
        <button type="button" data-debug-id={`conversation-runtime-activity-${line.action.id.replace('_', '-')}`} disabled={busy}
          onClick={() => onAction(line.action!.id)}
          className={`shrink-0 rounded-[var(--radius-sm)] px-1.5 py-0.5 font-medium hover:bg-neutral-soft disabled:opacity-40 ${line.tone === 'warning' ? 'text-warning' : 'text-accent'}`}>
          {line.action.label}
        </button>
      ) : null}
      {line.cancellable ? (
        <button type="button" data-debug-id="conversation-runtime-activity-cancel" aria-label="Cancel" title="Cancel" disabled={busy}
          onClick={onCancel}
          className="grid h-5 w-5 shrink-0 place-items-center rounded-full text-muted hover:bg-neutral-soft hover:text-primary disabled:opacity-40">
          <Icon name="close" size={12} />
        </button>
      ) : null}
    </div>
  );
}

export default RuntimeActivityLine;
