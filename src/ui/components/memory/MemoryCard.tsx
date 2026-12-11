/**
 * One memory in the Memory grid: status and type first, then the title and the
 * start of its body, then where it applies and when it last changed.
 */
import {
  Badge,
  CollectionCard,
  CollectionCardFooter,
  CollectionCardMenu,
  CollectionCardTitle,
  ScopeChips,
  StatusPill,
  targetingFromRecord,
  type CollectionCardAction,
  type ScopeCatalog,
} from '@ui';
import {
  VERB_LABEL,
  absoluteTime,
  memorySnippet,
  memoryStatus,
  memoryTitle,
  relativeTime,
  statusLabel,
  statusTone,
  verbsForStatus,
  type MemoryVerb,
} from './memoryModel';
import { VaultText, useDecryptedText } from '../vault/VaultText';
import { MemorySize } from './MemorySize';
import { maskVaultArmored } from '../../api/endpoints/memory';

export interface MemoryCardProps {
  row: any;
  catalog: ScopeCatalog;
  href: string;
  onOpen: () => void;
  /** Omit for search hits, which carry no reliable status and so offer no verbs. */
  onVerb?: (row: any, verb: MemoryVerb) => void;
  busy?: boolean;
}

export function MemoryCard({ row, catalog, href, onOpen, onVerb, busy = false }: MemoryCardProps) {
  const id = String(row.memoryId || row.id || '');
  const status = memoryStatus(row);
  const title = memoryTitle(row);
  const snippet = memorySnippet(row);
  // An aria-label is a plain string and cannot go through VaultText, so it is
  // decrypted here and masked until it is, never exposing ciphertext.
  const accessibleTitle = maskVaultArmored(useDecryptedText(title).text);
  const actions: CollectionCardAction[] = onVerb
    ? verbsForStatus(status).map((verb) => ({
        label: VERB_LABEL[verb],
        danger: verb === 'reject' || verb === 'archive',
        disabled: busy,
        debugId: `memory-row-${verb}-menu-${id}`,
        onClick: () => onVerb(row, verb),
      }))
    : [];

  return (
    <CollectionCard href={href} onOpen={onOpen} data-debug-id={`memory-row-${id}`} data-memory-row={id} aria-busy={busy || undefined}>
      <div className="flex min-w-0 items-center justify-between gap-2">
        <span className="flex min-w-0 items-center gap-1.5">
          {onVerb ? <StatusPill tone={statusTone(status)}>{statusLabel(status)}</StatusPill> : null}
          <Badge>{String(row.type || 'fact')}</Badge>
        </span>
        {actions.length ? (
          <span data-row-control className="shrink-0">
            <CollectionCardMenu label={`Actions for ${accessibleTitle}`} actions={actions} data-debug-id={`resource-card-menu-${id}`} />
          </span>
        ) : null}
      </div>
      <CollectionCardTitle lines={2}>
        <VaultText value={title} as="span" />
      </CollectionCardTitle>
      <p
        data-debug-id={`memory-row-body-${id}`}
        className="m-0 min-h-[calc(3*var(--text-body-sm-size)*var(--text-body-sm-leading))] overflow-hidden text-body-sm text-muted [display:-webkit-box] [-webkit-box-orient:vertical] [-webkit-line-clamp:3]"
      >
        {snippet && snippet.trim() ? <VaultText value={snippet} as="span" /> : <span className="italic text-faint">No body</span>}
      </p>
      <CollectionCardFooter className="mt-auto text-caption">
        <span className="min-w-0">
          <ScopeChips targeting={targetingFromRecord(row)} catalog={catalog} max={2} debugId={`memory-row-scope-${id}`} />
        </span>
        <span className="flex shrink-0 items-center gap-1.5 whitespace-nowrap">
        <MemorySize body={row.body} data-debug-id={`memory-row-size-${id}`} />
        {row.updatedAt ? (
          <span data-debug-id={`memory-row-time-${id}`} title={absoluteTime(row.updatedAt)} className="shrink-0 whitespace-nowrap">
            {relativeTime(row.updatedAt)}
          </span>
        ) : null}
        </span>
      </CollectionCardFooter>
    </CollectionCard>
  );
}

export default MemoryCard;
