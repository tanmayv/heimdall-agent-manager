// The board's delivery filter (design: board filter). Chips, any of which
// may be on; none on shows every ticket. Counts come from the chain's rows.

import type { DeliveryRow } from '../../api/endpoints/delivery';
import { DELIVERY_FILTERS, type DeliveryFilterKey, rowMatchesFilter } from './deliveryModel';

export function DeliveryFilterChips({ rows, value, onChange }: {
  rows: DeliveryRow[]; value: DeliveryFilterKey[]; onChange: (next: DeliveryFilterKey[]) => void;
}) {
  return <div role="group" aria-label="Delivery filter" className="flex flex-wrap items-center gap-1.5" data-debug-id="ticket-board-delivery-filter">
    <span className="text-caption font-medium text-muted">Delivery</span>
    {DELIVERY_FILTERS.map((f) => {
      const on = value.includes(f.key);
      const count = rows.filter((r) => rowMatchesFilter(r, f.key)).length;
      return <button key={f.key} type="button" aria-pressed={on} data-debug-id={`ticket-board-delivery-filter-${f.key}`}
        onClick={() => onChange(on ? value.filter((k) => k !== f.key) : [...value, f.key])}
        className={`inline-flex h-7 items-center gap-1.5 rounded-full border px-2.5 text-caption font-medium focus-visible:outline-none focus-visible:shadow-focus ${on ? 'border-accent bg-accent-soft text-primary' : 'border-subtle text-primary hover:bg-neutral-soft'}`}>
        {f.label}<span className="tabular-nums text-muted">{count}</span>
      </button>;
    })}
  </div>;
}
