import React, { useMemo, useState } from 'react';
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

/** True when a message has recall to show (shown or self-found items). */
export function messageHasRecall(subject: RecallSubject | undefined): subject is RecallSubject {
  return Boolean(subject && (subject.shown.length > 0 || subject.selfFound.length > 0));
}

/**
 * A brain "reaction" on a message that had a recall hint: a small chip on the
 * bubble's corner that opens the shown/cited list. The count lives in its
 * accessible name and tooltip, so the chip itself stays icon-only.
 */
export function MessageRecallMarker({ subject, data, debugPrefix }: { subject: RecallSubject | undefined; data: RecallCache; debugPrefix: string }) {
  const [open, setOpen] = useState(false);
  if (!messageHasRecall(subject)) return null;
  const label = subject.shown.length > 0 ? `Recall · ${recallCitedLabel(subject)}` : 'Recall · found by agent';
  return (
    <Popover
      label="Recall for this message"
      align="end"
      open={open}
      onOpenChange={setOpen}
      trigger={
        <button
          type="button"
          aria-label={label}
          title={label}
          data-debug-id={`${debugPrefix}-recall-${subject.subjectId}`}
          className="relative grid h-7 w-7 place-items-center rounded-full border border-subtle bg-surface-raised text-muted shadow-sm transition-colors before:absolute before:-inset-2 before:content-[''] hover:text-primary aria-expanded:border-strong aria-expanded:text-primary focus-visible:outline-none focus-visible:shadow-focus"
        >
          <Icon name="brain" size="md" />
        </button>
      }
    >
      <div className="flex w-[min(22rem,calc(100vw-4.5rem))] flex-col gap-2">
        <RecallNotices data={data} debugPrefix={`${debugPrefix}-recall`} />
        <RecallSubjectList subject={subject} debugPrefix={`${debugPrefix}-recall`} onNavigate={() => setOpen(false)} />
      </div>
    </Popover>
  );
}
