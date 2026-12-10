/** One action in the Actions grid: trigger and on/off first, then the prompt and who gets it. */
import { CollectionCard, CollectionCardFooter, CollectionCardMenu, CollectionCardTitle, Icon, Toggle, type CollectionCardAction } from '@ui';
import { useSetActionEnabledMutation, type Action, type ActionTrigger } from '../../api/endpoints/actions';
import { isVaultArmored } from '../../utils/vaultContent.ts';
import { triggerSummary } from './scheduleUtils';
import { targetLabel, type ActionCatalog } from './actionCatalog';
import { VERB_LABEL, actionTitle, nextRunLabel, verbsForState, actionState, type ActionVerb } from './actionModel';

const TARGET_KIND: Record<Action['target']['kind'], string> = { agent: 'Agent', instance: 'Instance', bot: 'Bot' };

function triggerIcon(trigger: ActionTrigger | undefined) {
  if (!trigger) return 'play-outline' as const;
  return trigger.kind === 'event' ? 'zap' as const : 'clock' as const;
}

/** A short "Thu 9:00" for the coming week, else "Dec 24". */
function shortTime(iso: string): string {
  const at = new Date(iso);
  if (!Number.isFinite(at.getTime())) return iso;
  const days = (at.getTime() - Date.now()) / 86_400_000;
  return days >= 0 && days < 7
    ? at.toLocaleString(undefined, { weekday: 'short', hour: 'numeric', minute: '2-digit' })
    : at.toLocaleDateString(undefined, { month: 'short', day: 'numeric' });
}

/** When it next sends, in words: the next fire time, or the event's delay and rate limit. */
export function actionWhen(row: Action): string {
  if (!row.enabled) return 'Off';
  const next = row.triggers.map((t) => t.next_fire_at || '').filter(Boolean).sort()[0];
  if (next) return `Next ${shortTime(next)}`;
  const event = row.triggers.find((t) => t.kind === 'event');
  if (event) {
    const parts = [event.delay_s ? `waits ${event.delay_s}s` : '', row.min_interval_s ? `at most every ${Math.round(row.min_interval_s / 60) || 1} min` : ''].filter(Boolean);
    return parts.length ? parts.join(', ') : 'On every match';
  }
  return row.triggers.length ? '' : 'Runs when you run it';
}

export interface ActionCardProps {
  row: Action;
  catalog: ActionCatalog;
  href: string;
  onOpen: (row: Action) => void;
  onVerb: (row: Action, verb: ActionVerb) => void;
}

export function ActionCard({ row, catalog, href, onOpen, onVerb }: ActionCardProps) {
  const id = row.id;
  const title = actionTitle(row);
  const [setEnabled, enabledState] = useSetActionEnabledMutation();
  const first = row.triggers[0];
  const prompt = row.prompt_text && !isVaultArmored(row.prompt_text) ? row.prompt_text : '';
  const actions: CollectionCardAction[] = verbsForState(actionState(row)).map((verb) => ({
    label: VERB_LABEL[verb],
    danger: verb === 'delete',
    debugId: `action-row-${verb}-menu-${id}`,
    onClick: () => onVerb(row, verb),
  }));

  return (
    <CollectionCard href={href} onOpen={() => onOpen(row)} data-debug-id={`action-row-${id}`} data-action-row={id}>
      <div className="flex min-w-0 items-center justify-between gap-3">
        <span className="flex min-w-0 items-center gap-1.5">
          <span data-debug-id={`action-row-trigger-${first?.id || 0}`} className="inline-flex min-w-0 items-center gap-1.5 rounded-[var(--radius-sm)] bg-accent-soft px-2 py-0.5 text-label text-accent">
            <Icon name={triggerIcon(first)} size="sm" />
            <span className="truncate">{first ? triggerSummary(first) : 'No trigger'}</span>
          </span>
          {row.triggers.length > 1 ? <span className="shrink-0 text-caption text-muted">+{row.triggers.length - 1} more</span> : null}
        </span>
        <span data-row-control className="flex shrink-0 items-center gap-1">
          <Toggle
            checked={row.enabled}
            disabled={enabledState.isLoading}
            aria-label={`${row.enabled ? 'Turn off' : 'Turn on'} ${title}`}
            data-debug-id={`action-row-enabled-${id}`}
            onChange={(enabled) => void setEnabled({ id, enabled }).unwrap().catch(() => {})}
          />
          <CollectionCardMenu label={`Actions for ${title}`} actions={actions} data-debug-id={`resource-card-menu-${id}`} />
        </span>
      </div>
      <CollectionCardTitle>{title}</CollectionCardTitle>
      <p data-debug-id={`action-row-body-${id}`} className="m-0 min-h-[calc(2*var(--text-body-sm-size)*var(--text-body-sm-leading))] overflow-hidden text-body-sm text-muted [display:-webkit-box] [-webkit-box-orient:vertical] [-webkit-line-clamp:2]">
        {prompt || <span className="italic text-faint">Prompt is encrypted</span>}
      </p>
      {enabledState.error ? <span role="alert" className="text-caption text-danger">Couldn&apos;t change whether it is on.</span> : null}
      <CollectionCardFooter className="text-caption">
        <span data-debug-id={`action-row-target-${id}`} className="flex min-w-0 items-center gap-1.5">
          <Icon name="bot" size="sm" />
          <span className="truncate">{TARGET_KIND[row.target.kind]} · {targetLabel(row, catalog)}</span>
        </span>
        <span data-debug-id={`action-row-time-${id}`} title={nextRunLabel(row).title} className="shrink-0 whitespace-nowrap">{actionWhen(row)}</span>
      </CollectionCardFooter>
    </CollectionCard>
  );
}

export default ActionCard;
