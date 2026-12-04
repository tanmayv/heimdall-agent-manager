import { useId } from 'react';
import { Icon, type IconName } from '@ui';
import type { DeliveryBucket, DeliveryOverview, DeliveryRollup } from '../../api/workDelivery';
import './delivery.css';

const statuses = {
  landed: ['Landed', 'check', 'success'],
  pending: ['Pending', 'clock', 'info'],
  needs_integration: ['Needs integration', 'alert', 'warning'],
  uncommitted: ['Uncommitted', 'pencil', 'warning'],
  unpushed: ['Unpushed', 'arrow-up', 'info'],
  not_landed: ['Not landed', 'git-branch', 'neutral'],
  unknown: ['Unknown', 'eye-off', 'neutral'],
  no_work: ['No work', 'stop-outline', 'neutral'],
  no_data: ['No delivery data', 'info', 'neutral'],
} as const satisfies Record<string, readonly [string, IconName, string]>;

export function DeliveryStatus({ status, count, label, explanation }: {
  status: DeliveryBucket | 'pending' | 'no_data';
  count?: number;
  label?: string;
  explanation?: string;
}) {
  const id = useId();
  const [name, icon, tone] = statuses[status] ?? statuses.unknown;
  const text = label || name;
  const accessible = count === undefined ? text : status === 'no_data'
    ? '0 tracked tickets · No delivery data' : `${count} ${count === 1 ? 'ticket' : 'tickets'} · ${text}`;
  return <span className="delivery-chip" data-tone={tone} role="img" tabIndex={0}
    aria-label={accessible} aria-describedby={id}>
    <Icon name={icon} size="sm" />
    <span aria-hidden="true">{count ?? text}</span>
    <span id={id} role="tooltip" className="delivery-tooltip">{explanation || accessible}</span>
  </span>;
}

export function DeliveryCounts({ rollup, includeLanded = false }: {
  rollup?: DeliveryRollup | null;
  includeLanded?: boolean;
}) {
  if (!rollup) return <DeliveryStatus status="no_data" count={0} />;
  return <span className="delivery-chips">
    {(includeLanded || !rollup.pending_tasks) && <DeliveryStatus status="landed" count={rollup.landed} />}
    {(includeLanded || rollup.pending_tasks > 0) && <DeliveryStatus status="pending" count={rollup.pending_tasks} />}
    {(includeLanded || rollup.needs_integration > 0) && <DeliveryStatus status="needs_integration" count={rollup.needs_integration} />}
    {(includeLanded || rollup.unknown > 0) && <DeliveryStatus status="unknown" count={rollup.unknown} />}
  </span>;
}

export function DeliveryFilter({ checked, onChange }: { checked: boolean; onChange: (checked: boolean) => void }) {
  return <label className="delivery-filter">
    <input type="checkbox" checked={checked} onChange={(e) => onChange(e.currentTarget.checked)} />
    Pending work
  </label>;
}

export function DeliveryTime({ value, relative = false }: { value?: string; relative?: boolean }) {
  const ms = value ? Date.parse(value) : NaN;
  if (!Number.isFinite(ms)) return <>—</>;
  const date = new Date(ms).toISOString();
  const minutes = Math.max(0, Math.floor((Date.now() - ms) / 60000));
  const age = minutes < 1 ? 'just now' : minutes < 60 ? `${minutes}m ago` : minutes < 1440
    ? `${Math.floor(minutes / 60)}h ago` : `${Math.floor(minutes / 1440)}d ago`;
  const utc = `${date.slice(0, 10)} ${date.slice(11, 16)} UTC`;
  return <time dateTime={date} title={utc}>{relative ? age : utc}</time>;
}

export function ChainDeliveryStrip({ overview, showDelivery, onDelivery }: { overview?: DeliveryOverview | null; showDelivery: boolean; onDelivery: () => void }) {
  const dirs = (overview?.directories || []).filter((dir) => dir.destination_ref);
  return <div className="delivery-strip" aria-label="Chain delivery summary">
    <DeliveryCounts rollup={overview?.rollup} includeLanded />
    {dirs.length ? dirs.map((dir) => <span key={dir.directory_id} className="inline-flex flex-wrap items-center gap-1">
      Destination <code>{dir.destination_ref}</code>
      {dir.fetched_at && <>· Origin fetched <DeliveryTime value={dir.fetched_at} relative /></>}
    </span>) : <span>No destination</span>}
    <button type="button" className="delivery-strip-action" aria-pressed={showDelivery} onClick={onDelivery}>Delivery</button>
  </div>;
}
