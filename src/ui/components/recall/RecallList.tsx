import React, { useContext, useMemo, useState } from 'react';
import { ReactReduxContext, useSelector } from 'react-redux';
import { Badge, Icon, Text } from '@ui';
import { useAuthUser } from '../auth/AuthUserContext';
import { recallCitationsApi, useFetchRecallCitationsQuery, type RecallScope } from '../../api/endpoints/recallCitations';
import { selectIsVaultUnlocked } from '../../store/vaultSlice';
import {
  EMPTY_RECALL,
  recallCitedLabel,
  recallItemIsMessage,
  recallItemKind,
  recallUnavailableMessage,
  type RecallCache,
  type RecallItem,
  type RecallSubject,
} from '../../utils/recallCitationsModel';
import { openRecalledMessage } from './openRecalledMessage';

/**
 * Recall rows for one task or conversation, read incrementally from the bridges
 * that hold them. `refreshKey` should change when the view learns of new agent
 * output (a reply, a task update); nothing polls.
 */
export function useRecallCitations(scope: RecallScope, bridgeIds: string[], refreshKey: string, enabled = true) {
  const ownerId = useAuthUser()?.user_id ?? '';
  const unlocked = useSelector(selectIsVaultUnlocked);
  const bridges = useMemo(() => [...new Set(bridgeIds.filter(Boolean))].sort(), [bridgeIds.join(',')]); // eslint-disable-line react-hooks/exhaustive-deps
  const base = useMemo(() => ({ ownerId, scope: { kind: scope.kind, id: scope.id }, bridgeIds: bridges }), [ownerId, scope.kind, scope.id, bridges]);
  const select = useMemo(() => recallCitationsApi.endpoints.fetchRecallCitations.select({ ...base, refreshKey: '' }), [base]);
  const known = useSelector((state: any) => select(state)?.data);
  const skip = !enabled || !ownerId || !scope.id || bridges.length === 0;
  const query = useFetchRecallCitationsQuery(
    { ...base, known, refreshKey: `${refreshKey}|${unlocked ? 'u' : 'l'}` },
    { skip },
  );
  const data: RecallCache = query.data ?? known ?? EMPTY_RECALL;
  return {
    data,
    loading: !skip && query.isLoading && !known,
    noBridge: bridges.length === 0,
  };
}

function RecallItemStatus({ item }: { item: RecallItem }) {
  return (
    <>
      {item.selfFound ? <Badge tone="info">Found by agent</Badge> : item.cited ? <Badge tone="success">Cited</Badge> : <Text as="span" role="caption" tone="faint">Shown</Text>}
      <span className="sr-only">{item.cited ? 'cited' : 'shown, not cited'}</span>
    </>
  );
}

function RecallItemIcon({ item }: { item: RecallItem }) {
  return (
    <span className={`grid h-5 w-5 shrink-0 place-items-center ${item.cited ? 'text-success' : 'text-faint'}`} aria-hidden="true">
      <Icon name={item.cited ? 'check' : 'eye'} size="sm" />
    </span>
  );
}

/**
 * A recalled chat message: a preview of what was said, and, when the bridge
 * named its conversation, a button that opens it there. Without a preview
 * (vault locked, or no longer indexed) it falls back to the kind and id.
 */
function RecallMessageRow({ item, debugPrefix, onNavigate }: { item: RecallItem; debugPrefix: string; onNavigate?: () => void }) {
  // No store outside a Provider (static renders): the row is then not openable.
  const store = useContext(ReactReduxContext)?.store;
  const [state, setState] = useState<'idle' | 'opening' | 'failed'>('idle');
  const openable = Boolean(item.conversationId && store);
  const body = (
    <>
      <RecallItemIcon item={item} />
      <span className="min-w-0 flex-1">
        {item.title
          ? <span className="line-clamp-2 whitespace-normal break-words text-body-sm text-primary" data-debug-id={`${debugPrefix}-item-preview-${item.itemId}`}>{item.title}</span>
          : <span className="block truncate text-body-sm text-muted">{recallItemKind(item.itemId)}</span>}
        <span className="block truncate font-mono text-code-sm text-faint">{item.itemId}</span>
        {state === 'failed' && <Text as="span" role="caption" tone="warning" className="block">Could not open this message.</Text>}
      </span>
      <RecallItemStatus item={item} />
    </>
  );
  const open = async () => {
    if (!store || state === 'opening') return;
    setState('opening');
    const ok = await openRecalledMessage(store.dispatch, item.conversationId, item.itemId);
    setState(ok ? 'idle' : 'failed');
    if (ok) onNavigate?.();
  };
  return (
    <li data-debug-id={`${debugPrefix}-item-${item.itemId}`}>
      {openable ? (
        <button
          type="button"
          onClick={() => { void open(); }}
          aria-busy={state === 'opening' || undefined}
          aria-label={`Open message${item.title ? `: ${item.title}` : ''}`}
          title="Open this message in its conversation"
          data-debug-id={`${debugPrefix}-item-open-${item.itemId}`}
          className="flex min-h-11 w-full items-center gap-2 px-3 py-2 text-left transition-colors hover:bg-neutral-soft focus-visible:bg-neutral-soft focus-visible:outline-none"
        >
          {body}
        </button>
      ) : (
        <div className="flex min-h-11 items-center gap-2 px-3 py-2">{body}</div>
      )}
    </li>
  );
}

function RecallItemRow({ item, debugPrefix, onNavigate }: { item: RecallItem; debugPrefix: string; onNavigate?: () => void }) {
  if (recallItemIsMessage(item.itemId)) return <RecallMessageRow item={item} debugPrefix={debugPrefix} onNavigate={onNavigate} />;
  return (
    <li className="flex min-h-11 items-center gap-2 px-3 py-2" data-debug-id={`${debugPrefix}-item-${item.itemId}`}>
      <RecallItemIcon item={item} />
      <span className="min-w-0 flex-1">
        <span className="block truncate text-body-sm text-primary">{item.title || <span className="text-muted">{recallItemKind(item.itemId)}</span>}</span>
        <span className="block truncate font-mono text-code-sm text-faint">{item.itemId}</span>
      </span>
      <RecallItemStatus item={item} />
    </li>
  );
}

/** Shown items with the cited ones marked, then items the agent found on its own. */
export function RecallSubjectList({ subject, debugPrefix, onNavigate }: { subject: RecallSubject; debugPrefix: string; onNavigate?: () => void }) {
  return (
    <div className="flex flex-col gap-2" data-debug-id={`${debugPrefix}-subject-${subject.subjectId}`}>
      {subject.shown.length > 0 && (
        <>
          <Text as="p" role="caption" tone="muted" data-debug-id={`${debugPrefix}-cited-label`}>
            {recallCitedLabel(subject)} <span className="text-faint">(named by id; unnamed use is not counted)</span>
          </Text>
          <ul className="divide-y divide-subtle overflow-hidden rounded-lg border border-subtle bg-surface">
            {subject.shown.map((item) => <RecallItemRow key={item.itemId} item={item} debugPrefix={debugPrefix} onNavigate={onNavigate} />)}
          </ul>
        </>
      )}
      {subject.selfFound.length > 0 && (
        <>
          <Text as="p" role="overline" tone="faint">Cited without a recall hint</Text>
          <ul className="divide-y divide-subtle overflow-hidden rounded-lg border border-subtle bg-surface">
            {subject.selfFound.map((item) => <RecallItemRow key={item.itemId} item={item} debugPrefix={debugPrefix} onNavigate={onNavigate} />)}
          </ul>
        </>
      )}
    </div>
  );
}

/** States shared by the task section and the message marker. */
export function RecallNotices({ data, debugPrefix }: { data: RecallCache; debugPrefix: string }) {
  const codes = [...new Set(Object.values(data.unavailable))];
  return (
    <>
      {codes.map((code) => (
        <Text key={code} as="p" role="caption" tone="warning" data-debug-id={`${debugPrefix}-unavailable`}>{recallUnavailableMessage(code)}</Text>
      ))}
      {!data.titlesAvailable && data.rows.some((row) => !row.title) && (
        <Text as="p" role="caption" tone="faint" data-debug-id={`${debugPrefix}-untitled`}>Some titles and message previews are hidden until the bridge's vault is unlocked.</Text>
      )}
    </>
  );
}
