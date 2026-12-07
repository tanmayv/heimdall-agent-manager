import React, { useMemo } from 'react';
import { Icon, Popover } from '@ui';
import { groupRecall, recallCitedLabel, type RecallCache, type RecallSubject } from '../../utils/recallCitationsModel';
import { RecallNotices, RecallSubjectList, useRecallCitations } from './RecallList';

/** The newest agent reply's id: a new reply is when hints may have been cited. */
export function conversationRecallRefreshKey(messages: ReadonlyArray<{ messageId: string; isUser: boolean }>): string {
  for (let i = messages.length - 1; i >= 0; i -= 1) if (!messages[i].isUser && messages[i].messageId) return messages[i].messageId;
  return '';
}

/**
 * Recall for one conversation, grouped by the user message that triggered each
 * hint. One read per new agent reply, after the cursor.
 */
export function useConversationRecall(conversationId: string, bridgeId: string, refreshKey: string) {
  const bridges = useMemo(() => (bridgeId ? [bridgeId] : []), [bridgeId]);
  const { data } = useRecallCitations({ kind: 'conversation', id: conversationId }, bridges, refreshKey);
  const subjects = useMemo(() => groupRecall(data.rows.filter((row) => row.surface === 'message')), [data.rows]);
  return { data, subjects };
}

/** Small marker under a message that had a recall hint; opens the shown/cited list. */
export function MessageRecallMarker({ subject, data, debugPrefix }: { subject: RecallSubject | undefined; data: RecallCache; debugPrefix: string }) {
  if (!subject || (subject.shown.length === 0 && subject.selfFound.length === 0)) return null;
  const label = subject.shown.length > 0 ? `Recall · ${recallCitedLabel(subject)}` : 'Recall · found by agent';
  return (
    <Popover
      label="Recall for this message"
      align="end"
      trigger={
        <button
          type="button"
          data-debug-id={`${debugPrefix}-recall-${subject.subjectId}`}
          className="mt-1 inline-flex min-h-8 items-center gap-1 self-end rounded-sm px-1 text-caption text-muted hover:text-primary focus-visible:outline-none focus-visible:shadow-focus"
        >
          <Icon name="sparkle" size="sm" />
          <span>{label}</span>
        </button>
      }
    >
      <div className="flex w-[min(22rem,calc(100vw-2rem))] flex-col gap-2 p-2">
        <RecallNotices data={data} debugPrefix={`${debugPrefix}-recall`} />
        <RecallSubjectList subject={subject} debugPrefix={`${debugPrefix}-recall`} />
      </div>
    </Popover>
  );
}
