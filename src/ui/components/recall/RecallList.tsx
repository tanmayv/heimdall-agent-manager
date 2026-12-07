import React, { useMemo } from 'react';
import { useSelector } from 'react-redux';
import { Badge, Icon, Text } from '@ui';
import { useAuthUser } from '../auth/AuthUserContext';
import { recallCitationsApi, useFetchRecallCitationsQuery, type RecallScope } from '../../api/endpoints/recallCitations';
import { selectIsVaultUnlocked } from '../../store/vaultSlice';
import {
  EMPTY_RECALL,
  recallCitedLabel,
  recallItemKind,
  recallUnavailableMessage,
  type RecallCache,
  type RecallItem,
  type RecallSubject,
} from '../../utils/recallCitationsModel';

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

function RecallItemRow({ item, debugPrefix }: { item: RecallItem; debugPrefix: string }) {
  return (
    <li className="flex min-h-11 items-center gap-2 px-3 py-2" data-debug-id={`${debugPrefix}-item-${item.itemId}`}>
      <span className={`grid h-5 w-5 shrink-0 place-items-center ${item.cited ? 'text-success' : 'text-faint'}`} aria-hidden="true">
        <Icon name={item.cited ? 'check' : 'eye'} size="sm" />
      </span>
      <span className="min-w-0 flex-1">
        <span className="block truncate text-body-sm text-primary">{item.title || <span className="text-muted">{recallItemKind(item.itemId)}</span>}</span>
        <span className="block truncate font-mono text-code-sm text-faint">{item.itemId}</span>
      </span>
      {item.selfFound ? <Badge tone="info">Found by agent</Badge> : item.cited ? <Badge tone="success">Cited</Badge> : <Text as="span" role="caption" tone="faint">Shown</Text>}
      <span className="sr-only">{item.cited ? 'cited' : 'shown, not cited'}</span>
    </li>
  );
}

/** Shown items with the cited ones marked, then items the agent found on its own. */
export function RecallSubjectList({ subject, debugPrefix }: { subject: RecallSubject; debugPrefix: string }) {
  return (
    <div className="flex flex-col gap-2" data-debug-id={`${debugPrefix}-subject-${subject.subjectId}`}>
      {subject.shown.length > 0 && (
        <>
          <Text as="p" role="caption" tone="muted" data-debug-id={`${debugPrefix}-cited-label`}>
            {recallCitedLabel(subject)} <span className="text-faint">(named by id; unnamed use is not counted)</span>
          </Text>
          <ul className="divide-y divide-subtle overflow-hidden rounded-lg border border-subtle bg-surface">
            {subject.shown.map((item) => <RecallItemRow key={item.itemId} item={item} debugPrefix={debugPrefix} />)}
          </ul>
        </>
      )}
      {subject.selfFound.length > 0 && (
        <>
          <Text as="p" role="overline" tone="faint">Cited without a recall hint</Text>
          <ul className="divide-y divide-subtle overflow-hidden rounded-lg border border-subtle bg-surface">
            {subject.selfFound.map((item) => <RecallItemRow key={item.itemId} item={item} debugPrefix={debugPrefix} />)}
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
        <Text as="p" role="caption" tone="faint" data-debug-id={`${debugPrefix}-untitled`}>Some titles are hidden until the bridge's vault is unlocked.</Text>
      )}
    </>
  );
}
