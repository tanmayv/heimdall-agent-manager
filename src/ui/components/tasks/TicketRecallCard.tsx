import React, { useMemo, useState } from 'react';
import { Icon, Text } from '@ui';
import type { TaskWire } from '../../api/taskWire';
import { groupRecall, recallCitedLabel } from '../../utils/recallCitationsModel';
import { RecallNotices, RecallSubjectList, useRecallCitations } from '../recall/RecallList';

/** Bridges that rendered this task's TASK.md or ran its attempts: where its recall rows live. */
export function taskRecallBridges(task: Pick<TaskWire, 'bridge_id' | 'leases'>): string[] {
  return [...new Set([task.bridge_id, ...(task.leases ?? []).map((lease) => lease.bridge_id)].filter(Boolean))];
}

/** Refetch on the task updates the view already receives: state, comments, attempts. */
export function taskRecallRefreshKey(task: Pick<TaskWire, 'updated_at' | 'attempt_no' | 'comment_summary'>): string {
  return `${task.updated_at || ''}|${task.attempt_no || 0}|${task.comment_summary?.count || 0}`;
}

/* Recall (REQ-CITE-5): prior work shown in TASK.md and what the agent cited. Fetched on first open. */

export function TicketRecallCard({ task }: { task: TaskWire }) {
  const [open, setOpen] = useState(false);
  const bridges = taskRecallBridges(task);
  const { data, loading, noBridge } = useRecallCitations({ kind: 'task', id: task.task_id }, bridges, taskRecallRefreshKey(task), open);
  const subject = useMemo(() => groupRecall(data.rows.filter((row) => row.surface === 'task')).get(task.task_id), [data.rows, task.task_id]);
  return (
    <section data-debug-id="ticket-view-recall" className="flex flex-col gap-2">
      <button
        type="button"
        aria-expanded={open}
        onClick={() => setOpen((o) => !o)}
        data-debug-id="ticket-view-recall-toggle"
        className="flex min-h-11 items-center gap-2 self-start rounded-sm text-left focus-visible:outline-none focus-visible:shadow-focus"
      >
        <Icon name={open ? 'chevron-down' : 'chevron-right'} size={14} className="text-muted" />
        <Text as="span" role="title" className="text-primary">Recall</Text>
        {open && subject && subject.shown.length > 0 && <Text as="span" role="caption" tone="faint">{recallCitedLabel(subject)}</Text>}
      </button>
      {open && (
        <div className="flex flex-col gap-2">
          <RecallNotices data={data} debugPrefix="ticket-view-recall" />
          {loading && <Text role="caption" tone="faint">Loading recall…</Text>}
          {!loading && noBridge && <Text role="caption" tone="faint" data-debug-id="ticket-view-recall-empty">No recall data recorded: this task has not run on a bridge yet.</Text>}
          {!loading && !noBridge && !subject && Object.keys(data.unavailable).length === 0 && (
            <Text role="caption" tone="faint" data-debug-id="ticket-view-recall-empty">No recall data recorded for this task.</Text>
          )}
          {subject && <RecallSubjectList subject={subject} debugPrefix="ticket-view-recall" />}
        </div>
      )}
    </section>
  );
}
