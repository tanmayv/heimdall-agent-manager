// Task-page delivery actions (design: "Where actions live"). Icon buttons
// with tooltips, only on the task page: open a PR, add or move the task to a
// PR, take it out, retry the merge, and the refresh that re-checks delivery
// and runs the delivery check. A PR chip anywhere opens the PR.

import React, { useState } from 'react';
import { Button, Combobox, Icon, IconButton, Input, Popover, Text } from '@ui';
import {
  type DeliveryRow,
  type TaskPrRef,
  useAddChainPrMutation,
  useGetPrOpenLinkMutation,
  useLinkPrTaskMutation,
  useListChainPrsQuery,
  useUnlinkPrTaskMutation,
} from '../../api/endpoints/delivery';
import { useRecheckTaskMutation } from '../../api/endpoints/tasks';
import { PR_STATE_LABEL, prLinkFrom, prName, shownLabel, shownState, sortPrs, stateMeta } from './deliveryModel';

function errorText(error: unknown): string {
  return String((error as any)?.error || (error as any)?.message || 'That did not work');
}

const CHIP = 'inline-flex h-6 shrink-0 items-center gap-1.5 rounded-full px-2 text-caption font-medium whitespace-nowrap focus-visible:outline-none focus-visible:shadow-focus';

/** The PR chip: opens the PR in a new tab. */
export function PrChip({ pr, label, debugId }: { pr: TaskPrRef | { number: number; url: string; title?: string; state?: string }; label?: string; debugId?: string }) {
  const merged = pr.state === 'merged';
  return <a href={pr.url} target="_blank" rel="noopener noreferrer" data-debug-id={debugId}
    title={`Open PR ${prName(pr)}${pr.title ? `: ${pr.title}` : ''}`}
    className={`${CHIP} ${merged ? 'bg-success-soft text-success' : 'bg-review-soft text-review'} hover:brightness-125`}>
    <span aria-hidden="true" className={`size-1.5 rounded-full ${merged ? 'bg-success' : 'bg-review'}`} />
    {label || prName(pr)}
    <Icon name="external" size={10} />
  </a>;
}

/** A row's state: the PR chip when a PR carries it, else the state pill look. */
export function ShownStateChip({ row, debugId }: { row: DeliveryRow; debugId?: string }) {
  const shown = shownState(row);
  if (row.pr && (shown === 'in_pr' || (shown === 'landed' && row.landed_via === 'pr'))) {
    return <PrChip pr={row.pr} label={shownLabel(row)} debugId={debugId} />;
  }
  const tone = stateMeta(shown).tone;
  const cls = tone === 'danger' ? 'bg-danger-soft text-danger' : tone === 'warning' ? 'bg-warning-soft text-warning'
    : tone === 'success' ? 'bg-success-soft text-success' : tone === 'info' || tone === 'pending' ? 'bg-info-soft text-info' : 'bg-neutral-soft text-muted';
  return <span data-debug-id={debugId} className={`${CHIP} ${cls}`}>
    <span aria-hidden="true" className="size-1.5 rounded-full bg-current" />{shownLabel(row)}
  </span>;
}

/** Pick an open PR of the chain, or paste a PR link. */
function AddToPrPanel({ chainId, taskId, currentPrId, onDone }: { chainId: string; taskId: string; currentPrId?: string; onDone: () => void }) {
  const prs = useListChainPrsQuery({ chainId });
  const [picked, setPicked] = useState('');
  const [link, setLink] = useState('');
  const [linkTask, linking] = useLinkPrTaskMutation();
  const [unlinkTask] = useUnlinkPrTaskMutation();
  const [addPr, adding] = useAddChainPrMutation();
  const [error, setError] = useState('');
  const options = sortPrs(prs.data ?? []).filter((p) => p.pr_id !== currentPrId && p.state !== 'closed' && p.state !== 'merged')
    .map((p) => ({ value: p.pr_id, title: `${prName(p)} ${p.title}`.trim(), tag: PR_STATE_LABEL[p.state],
      subtitle: [p.head_branch && (p.base_branch ? `${p.head_branch} → ${p.base_branch}` : p.head_branch), `${p.tasks.length} ${p.tasks.length === 1 ? 'task' : 'tasks'}`].filter(Boolean).join(' · '),
      keywords: `${p.url} ${p.number}` }));
  const pasted = prLinkFrom(link);
  const busy = linking.isLoading || adding.isLoading;
  const submit = async () => {
    setError('');
    const result = pasted
      ? await addPr({ chainId, url: pasted, taskIds: [taskId] })
      : picked ? await linkTask({ chainId, prId: picked, taskId }) : null;
    if (!result) return;
    if ('error' in result) { setError(errorText(result.error)); return; }
    if (currentPrId) await unlinkTask({ chainId, prId: currentPrId, taskId });
    onDone();
  };
  return <div className="flex w-[22rem] max-w-[90vw] flex-col gap-3 p-3" data-debug-id="ticket-delivery-pr-picker">
    <Text role="label">{currentPrId ? 'Move to another PR' : 'Add to a PR'}</Text>
    {options.length ? <Combobox value={picked} onChange={(v) => { setPicked(v); setLink(''); }} options={options}
      placeholder="Choose an open PR of this chain" searchPlaceholder="Find a PR by number, title or branch" size="sm"
      debugId="ticket-delivery-pr-select" /> : null}
    <label className="flex flex-col gap-1">
      <Text role="caption" tone="muted">{options.length ? 'Or paste a PR link' : 'Paste the PR link'}</Text>
      <Input value={link} onChange={(v) => { setLink(v); if (v) setPicked(''); }} size="sm" width="full" placeholder="https://github.com/owner/repo/pull/123"
        aria-label="PR link" data-debug-id="ticket-delivery-pr-link-input" invalid={!!link && !pasted} />
    </label>
    {error ? <Text role="caption" tone="danger">{error}</Text> : null}
    <div className="flex justify-end gap-2">
      <Button size="sm" variant="ghost" data-debug-id="ticket-delivery-pr-cancel" onClick={onDone}>Cancel</Button>
      <Button size="sm" variant="secondary" data-debug-id="ticket-delivery-pr-save" loading={busy} disabled={!picked && !pasted} onClick={() => void submit()}>
        {currentPrId ? 'Move' : 'Add'}
      </Button>
    </div>
  </div>;
}

/**
 * The task page's icon actions for its delivery state. `onRefresh` re-checks
 * and runs the delivery check; `refreshing` spins its icon.
 */
export function TaskDeliveryActions({ chainId, taskId, row, refreshing, onRefresh }: {
  chainId: string; taskId: string; row: DeliveryRow | null; refreshing: boolean; onRefresh: () => void;
}) {
  const [prOpen, setPrOpen] = useState(false);
  const [message, setMessage] = useState('');
  const [openLink, opening] = useGetPrOpenLinkMutation();
  const [unlink, unlinking] = useUnlinkPrTaskMutation();
  const [recheck, rechecking] = useRecheckTaskMutation();
  const shown = shownState(row);
  const inPr = shown === 'in_pr' && !!row?.pr;
  const canPr = !!row && !inPr && ['not_pushed', 'pushed', 'attention'].includes(row.state);
  const mergeFailed = !!row && row.state === 'attention' && row.source === 'merge' && !inPr;
  const startPr = async () => {
    setMessage('');
    const result = await openLink({ taskId });
    if ('error' in result) { setMessage(errorText(result.error)); return; }
    if (result.data.url) window.open(result.data.url, '_blank', 'noopener,noreferrer');
    setMessage(result.data.note ? `${result.data.note}.` : 'Opened a new PR page. Add its link here once it is created.');
  };
  const prPanel = (trigger: React.ReactElement) => <Popover label={inPr ? 'Move to another PR' : 'Add to a PR'} align="end" open={prOpen}
    onOpenChange={setPrOpen} trigger={trigger}>
    <AddToPrPanel chainId={chainId} taskId={taskId} currentPrId={inPr ? row?.pr?.pr_id : undefined} onDone={() => setPrOpen(false)} />
  </Popover>;
  return <div className="flex flex-col items-end gap-1">
    <div className="flex items-center gap-0.5" data-debug-id="ticket-delivery-actions">
      {mergeFailed ? <IconButton icon="git-merge" label="Retry merge" size="sm" data-debug-id="ticket-delivery-retry-merge"
        loading={rechecking.isLoading} onClick={() => void recheck({ chainId, taskId })} /> : null}
      {canPr ? <IconButton icon="git-pull-request" label="Open a PR" size="sm" data-debug-id="ticket-delivery-open-pr"
        loading={opening.isLoading} onClick={() => void startPr()} /> : null}
      {canPr || inPr ? prPanel(<IconButton icon="link" label={inPr ? 'Move to another PR…' : 'Add to a PR…'} size="sm" data-debug-id="ticket-delivery-add-pr" />) : null}
      {inPr ? <IconButton icon="unlink" label={`Remove from PR ${prName(row!.pr!)}`} size="sm" data-debug-id="ticket-delivery-remove-pr"
        loading={unlinking.isLoading} onClick={() => void unlink({ chainId, prId: row!.pr!.pr_id, taskId })} /> : null}
      <IconButton icon="refresh" label={refreshing ? 'Checking delivery…' : 'Re-check delivery and run the delivery check'} size="sm"
        data-debug-id="ticket-delivery-refresh" loading={refreshing} onClick={onRefresh} />
    </div>
    {message ? <Text role="caption" tone="muted" className="max-w-[24rem] text-right" data-debug-id="ticket-delivery-action-message">{message}</Text> : null}
  </div>;
}
