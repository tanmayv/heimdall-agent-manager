import { useMemo, useSyncExternalStore } from 'react';
import { Button } from '@ui';
import type { AttentionItem } from '../../api/endpoints/attention';
import type { ActionScheduler } from '../../services/attention/actionScheduler';
import { CompactAttentionCard, CardName } from './CompactAttentionCard';
import { hideKey } from './attentionModel';
import { stackAttention } from './compactCardModel';

export function AttentionList({ items, scheduler, now, onNavigate, next, paging, pageError, empty = 'Nothing needs your attention.' }: {
  items: AttentionItem[];
  scheduler: ActionScheduler;
  now: number;
  onNavigate?: () => void;
  next?: () => void;
  paging?: boolean;
  pageError?: boolean;
  empty?: string;
}) {
  const { hidden } = useSyncExternalStore(scheduler.subscribe, scheduler.getSnapshot, scheduler.getSnapshot);
  const stacks = useMemo(() => stackAttention(items.filter((item) => !hidden.has(hideKey(item)))), [hidden, items]);
  return (
    <div className="space-y-4" data-debug-id="attention-list">
      {stacks.map((stack) => (
        <section key={stack.key} className="space-y-3" aria-label="Attention group">
          <h2 className="break-words px-1 text-xs font-semibold text-muted">
            <CardName value={stack.title} fallback="Task chain" refs={[stack.key]} />
          </h2>
          <ul className="space-y-3">
            {stack.cards.map((members) => (
              <li key={members[0].memory_group ? `memory:${members[0].memory_group}` : members[0].card_id}>
                <CompactAttentionCard members={members} scheduler={scheduler} now={now} onNavigate={onNavigate} />
              </li>
            ))}
          </ul>
        </section>
      ))}
      {stacks.length === 0 && !next ? <p role="status" className="p-4 text-sm text-muted">{empty}</p> : null}
      {next ? <div className="flex flex-wrap items-center justify-center gap-2 pb-2">
        {pageError ? <p role="alert" className="text-sm text-danger">Could not load the next page.</p> : null}
        <Button data-debug-id="attention-load-more" disabled={paging} onClick={next}>{paging ? 'Loading…' : pageError ? 'Try again' : 'Load more'}</Button>
      </div> : null}
    </div>
  );
}
