/**
 * ProviderStack — a Provider Group's providers as overlapping logo badges
 * (REQ-PG-6): the group rows in Settings › Provider groups, the GROUPS section of
 * every model picker, and the composer chip when a group is chosen.
 *
 * Each badge is the provider's catalog logo in a small rounded well; until (or
 * unless) a logo loads, the well shows the provider name's first letter. Up to
 * `max` badges are drawn; the rest are summed up as "+N" in the same well.
 */
import type { ProviderGroup } from '../../api/endpoints/providerGroups';
import ProviderIcon from './ProviderIcon';
import { providerGroupProviders } from './providerGroupChoice';

const cx = (...parts: Array<string | false | null | undefined>) => parts.filter(Boolean).join(' ');

/** One provider logo in a small well (used alone in rows and stacked in groups). */
export function ProviderBadge({ provider, size = 20, className = '' }: { provider: string; size?: number; className?: string }) {
  const letter = (
    <span className="font-semibold leading-none text-primary" style={{ fontSize: Math.max(9, Math.round(size * 0.5)) }}>
      {(provider || '?').charAt(0).toUpperCase()}
    </span>
  );
  return (
    <span
      aria-hidden="true"
      style={{ width: size, height: size }}
      className={cx('inline-flex shrink-0 items-center justify-center overflow-hidden rounded-[var(--radius-sm)] border border-subtle bg-surface-raised', className)}
    >
      <ProviderIcon provider={provider} size={Math.round(size * 0.7)} fallback={letter} />
    </span>
  );
}

export function ProviderStack({ providers, size = 20, max = 3, className = '', 'data-debug-id': debugId }: {
  providers: string[];
  size?: number;
  max?: number;
  className?: string;
  'data-debug-id'?: string;
}) {
  const shown = providers.slice(0, max);
  const more = providers.length - shown.length;
  const overlap = Math.round(size * 0.2);
  return (
    <span aria-hidden="true" data-debug-id={debugId} className={cx('inline-flex shrink-0 items-center', className)}>
      {shown.map((provider, index) => (
        // Each later badge tucks under the previous one's right edge.
        <span key={provider} className="relative inline-flex" style={{ marginLeft: index ? -overlap : 0, zIndex: shown.length - index }}>
          <ProviderBadge provider={provider} size={size} className={shown.length > 1 ? 'ring-2 ring-[var(--color-surface)]' : ''} />
        </span>
      ))}
      {more > 0 ? (
        <span style={{ width: size, height: size, marginLeft: -overlap }}
          className="inline-flex shrink-0 items-center justify-center rounded-[var(--radius-sm)] border border-subtle bg-surface-raised text-[10px] font-semibold text-muted ring-2 ring-[var(--color-surface)]">
          +{more}
        </span>
      ) : null}
    </span>
  );
}

/** The stack for a group (its distinct providers in try order). */
export function ProviderGroupStack({ group, ...props }: { group: Pick<ProviderGroup, 'entries'> | undefined; size?: number; max?: number; className?: string; 'data-debug-id'?: string }) {
  return <ProviderStack providers={providerGroupProviders(group)} {...props} />;
}

export default ProviderStack;
