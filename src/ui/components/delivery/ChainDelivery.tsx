// The chain overview's Delivery page (design: "Chain overview · Delivery",
// compact) and the chain's pull requests. One line per task, PRs as group
// rows with their tasks under them. Read-only apart from refresh; task
// actions live on the task page. The PR list is where PRs join the chain.

import React, { useMemo, useState } from 'react';
import { Button, Combobox, Icon, IconButton, Input, Menu, Text } from '@ui';
import {
  type ChainPr,
  type DeliveryRow,
  type PrState,
  type ShownState,
  useAddChainPrMutation,
  useGetChainDeliveryRowsQuery,
  useLinkPrTaskMutation,
  useListChainPrsQuery,
  useListReposQuery,
  useRefreshTaskDeliveryMutation,
  useRemoveChainPrMutation,
  useUnlinkPrTaskMutation,
  useUpdateChainPrMutation,
} from '../../api/endpoints/delivery';
import { ChainCommits } from './DeliveryDetails';
import { PrChip } from './DeliveryActions';
import {
  PR_STATE_LABEL,
  chainDeliveryLine,
  deliveryLineFromCounts,
  countsText,
  groupChainRows,
  prLinkFrom,
  prName,
  relativeAge,
  shownLabel,
  shownState,
  sortPrs,
  stateMeta,
} from './deliveryModel';

const TONE_TEXT: Record<string, string> = {
  danger: 'text-danger', warning: 'text-warning', success: 'text-success', info: 'text-info', pending: 'text-review', neutral: 'text-muted',
};
const TONE_DOT: Record<string, string> = {
  danger: 'bg-danger', warning: 'bg-warning', success: 'bg-success', info: 'bg-info', pending: 'bg-review', neutral: 'bg-strong',
};
const CHIP_STATES: ShownState[] = ['attention', 'not_pushed', 'pushed', 'in_pr', 'landed', 'no_changes'];

function errorText(error: unknown): string {
  return String((error as any)?.error || (error as any)?.message || 'That did not work');
}

/** The strip above the board: a one-line summary that opens the Delivery page. */
export function ChainDeliveryStrip({ chainId, open, onToggle }: { chainId: string; open: boolean; onToggle: () => void }) {
  const rows = useGetChainDeliveryRowsQuery({ chainId });
  const tasks = rows.data?.tasks ?? [];
  if (!tasks.length) return null;
  const line = chainDeliveryLine(tasks);
  return <button type="button" aria-expanded={open} data-debug-id="taskchain-delivery-strip" onClick={onToggle}
    className="flex h-9 shrink-0 items-center gap-2 border-b border-subtle bg-surface px-4 text-left text-body-sm hover:bg-surface-raised focus-visible:outline-none focus-visible:shadow-focus">
    <Icon name="git-branch" size={14} className="text-muted" />
    <span className="font-medium text-primary">Delivery</span>
    <span className={`truncate text-caption ${TONE_TEXT[line.tone]}`}>{line.text || 'Nothing submitted'}</span>
    <span className="ml-auto text-caption text-muted">{open ? 'Back to the board' : 'Open'}</span>
  </button>;
}

type Line =
  | { kind: 'pr'; pr: ChainPr; key: string }
  | { kind: 'task'; row: DeliveryRow; indent: boolean; key: string };

function linesFor(tasks: DeliveryRow[], prs: ChainPr[]): Line[] {
  const byId = new Map(prs.map((p) => [p.pr_id, p] as const));
  const out: Line[] = [];
  const seen = new Set<string>();
  for (const row of tasks) {
    const pr = row.pr ? byId.get(row.pr.pr_id) : undefined;
    if (pr && !seen.has(pr.pr_id)) {
      seen.add(pr.pr_id);
      out.push({ kind: 'pr', pr, key: `pr-${pr.pr_id}` });
      for (const t of tasks) if (t.pr?.pr_id === pr.pr_id) out.push({ kind: 'task', row: t, indent: true, key: `t-${t.task_id}` });
    } else if (!pr) {
      out.push({ kind: 'task', row, indent: false, key: `t-${row.task_id}` });
    }
  }
  return out;
}

/**
 * The compact Delivery page: state chips, search, All commits, refresh, then
 * tasks grouped by where they land, and the chain's PRs.
 */
export function ChainDeliveryOverview({ chainId, taskName, onOpenTicket }: {
  chainId: string; taskName: (taskId: string) => string; onOpenTicket: (taskId: string) => void;
}) {
  const rows = useGetChainDeliveryRowsQuery({ chainId });
  const prs = useListChainPrsQuery({ chainId });
  const repos = useListReposQuery();
  const [refresh] = useRefreshTaskDeliveryMutation();
  const [on, setOn] = useState<ShownState[]>([]);
  const [query, setQuery] = useState('');
  const [commits, setCommits] = useState(false);
  const [busy, setBusy] = useState(false);
  const [checkedAt, setCheckedAt] = useState(0);
  const tasks = rows.data?.tasks ?? [];
  const q = query.trim().toLowerCase();
  const kept = useMemo(() => tasks.filter((t) => (!on.length || on.includes(shownState(t)))
    && (!q || taskName(t.task_id).toLowerCase().includes(q) || (t.pr && `#${t.pr.number}`.includes(q)) || t.head_sha.startsWith(q) || t.branch.toLowerCase().includes(q))),
  [tasks, on, q, taskName]);
  const groups = useMemo(() => groupChainRows(kept, repos.data || []), [kept, repos.data]);
  const line = chainDeliveryLine(tasks);
  const observed = Math.max(checkedAt, ...tasks.map((t) => t.observed_at || 0));
  const refreshAll = async () => {
    setBusy(true);
    // Landed rows carried over from the old tracker are re-checked too.
    const todo = tasks.filter((t) => (t.state !== 'landed' || t.source === 'migrated') && t.state !== 'no_changes');
    for (let i = 0; i < todo.length; i += 4) {
      await Promise.all(todo.slice(i, i + 4).map((t) => refresh({ taskId: t.task_id, chainId })));
    }
    setCheckedAt(Date.now());
    setBusy(false);
  };
  return <div className="flex flex-col gap-4 p-4" data-debug-id="taskchain-delivery">
    <section aria-label="Delivery" className="flex flex-col gap-2 rounded-[var(--radius-lg)] border border-subtle bg-surface p-3">
      <div className="flex flex-wrap items-center gap-2">
        <Text role="heading" as="h2">Delivery</Text>
        <Text role="caption" tone="muted">{line.text}</Text>
        <span className="flex-1" />
        <div role="group" aria-label="Filter by state" className="flex flex-wrap gap-1">
          {CHIP_STATES.map((s) => {
            const count = tasks.filter((t) => shownState(t) === s).length;
            if (!count && !on.includes(s)) return null;
            const meta = stateMeta(s);
            const pressed = on.includes(s);
            return <button key={s} type="button" aria-pressed={pressed} title={meta.label} data-debug-id={`taskchain-delivery-filter-${s}`}
              onClick={() => setOn(pressed ? on.filter((x) => x !== s) : [...on, s])}
              className={`inline-flex h-6 items-center gap-1.5 rounded-full border px-2 text-caption font-medium focus-visible:outline-none focus-visible:shadow-focus ${pressed ? 'border-accent bg-accent-soft' : 'border-subtle hover:bg-neutral-soft'}`}>
              <span aria-hidden="true" className={`size-1.5 rounded-full ${TONE_DOT[meta.tone]}`} />
              <span className="sr-only">{meta.label} </span>{count}
            </button>;
          })}
        </div>
        <div className="w-44">
          <Input value={query} onChange={setQuery} size="sm" width="full" placeholder="Find task, PR, commit" aria-label="Find a task, PR or commit"
            data-debug-id="taskchain-delivery-search" leading={<Icon name="search" size={12} />} />
        </div>
        <Button size="sm" variant="ghost" aria-pressed={commits} data-debug-id="taskchain-delivery-commits-toggle" onClick={() => setCommits((v) => !v)}>
          {commits ? 'Hide commits' : 'All commits'}
        </Button>
        <IconButton icon="refresh" label={busy ? 'Re-checking every task…' : 'Re-check every task'} size="sm" loading={busy}
          data-debug-id="taskchain-delivery-refresh" onClick={() => void refreshAll()} />
      </div>
      {rows.isError ? <Text role="caption" tone="danger">{errorText(rows.error)}</Text> : null}
      {commits ? <ChainCommits chainId={chainId} taskLabel={taskName} /> : null}
      {groups.map((g) => <div key={g.key} className="flex flex-col">
        <div className="flex items-baseline gap-2 px-2 pb-1 pt-1.5">
          <Text role="code-sm" tone="muted" className="truncate" title={g.remoteUrl}>{g.repoName} → {g.dest || 'repo default'}</Text>
          <Text role="caption" tone="faint">
            {g.tasks.filter((t) => t.state === 'landed').length} of {g.tasks.filter((t) => t.state !== 'no_changes').length} landed · {countsText(g.totals)}
          </Text>
        </div>
        {linesFor(g.tasks, prs.data ?? []).map((l) => l.kind === 'pr'
          ? <div key={l.key} className="flex h-[30px] items-center gap-2 rounded-[var(--radius-sm)] bg-surface-raised px-2" data-debug-id={`taskchain-delivery-pr-${l.pr.pr_id}`}>
              <PrChip pr={l.pr} label={`${prName(l.pr)} · ${PR_STATE_LABEL[l.pr.state] || l.pr.state}`} />
              <span className="min-w-0 flex-1 truncate text-caption text-muted">{l.pr.title || l.pr.url}</span>
            </div>
          : <button key={l.key} type="button" data-debug-id={`taskchain-delivery-task-${l.row.task_id}`} onClick={() => onOpenTicket(l.row.task_id)}
              className={`flex h-[30px] min-w-0 items-center gap-2 rounded-[var(--radius-sm)] pr-2 text-left hover:bg-neutral-soft focus-visible:outline-none focus-visible:shadow-focus ${l.indent ? 'pl-6' : 'pl-2'}`}>
              <span aria-hidden="true" className={`size-1.5 shrink-0 rounded-full ${TONE_DOT[stateMeta(shownState(l.row)).tone]}`} />
              <span className="min-w-0 flex-1 truncate text-body-sm text-primary">{taskName(l.row.task_id)}</span>
              <span className={`shrink-0 text-caption ${TONE_TEXT[stateMeta(shownState(l.row)).tone]}`}>{l.row.note && l.row.state === 'attention' && shownState(l.row) === 'attention' ? 'Needs attention' : shownLabel(l.row)}</span>
              <span className="w-32 shrink-0 truncate text-right text-caption text-faint">
                {l.row.state === 'attention' && l.row.note ? l.row.note : l.row.commits || l.row.files ? countsText(l.row) : ''}
              </span>
            </button>)}
      </div>)}
      {tasks.length && !groups.length ? <Text role="caption" tone="muted" className="px-2">No task matches. Clear the filters to see all {tasks.length}.</Text> : null}
      {!tasks.length && !rows.isLoading ? <Text role="caption" tone="muted" className="px-2">No repo tasks in this chain yet.</Text> : null}
      <Text role="caption" tone="faint" className="px-2">
        {busy ? `Re-checking ${tasks.length} tasks…` : observed ? `As of ${relativeAge(observed)}` : ''}
      </Text>
    </section>
    <ChainPullRequests chainId={chainId} taskName={taskName} rows={tasks} />
  </div>;
}

/** The chain's PRs: add one by link, set its state, add or take out tasks. */
export function ChainPullRequests({ chainId, taskName, rows }: { chainId: string; taskName: (taskId: string) => string; rows: DeliveryRow[] }) {
  const prs = useListChainPrsQuery({ chainId });
  const [addPr, adding] = useAddChainPrMutation();
  const [link, setLink] = useState('');
  const [taskIds, setTaskIds] = useState<string[]>([]);
  const [error, setError] = useState('');
  const pasted = prLinkFrom(link);
  const taskOptions = rows.map((r) => ({ value: r.task_id, title: taskName(r.task_id), tag: shownLabel(r), subtitle: r.branch }));
  const add = async () => {
    setError('');
    const result = await addPr({ chainId, url: pasted, taskIds });
    if ('error' in result) { setError(errorText(result.error)); return; }
    setLink(''); setTaskIds([]);
  };
  return <section aria-label="Pull requests" className="flex flex-col gap-2 rounded-[var(--radius-lg)] border border-subtle bg-surface p-3" data-debug-id="taskchain-prs">
    <div className="flex items-center gap-2">
      <Text role="heading" as="h2">Pull requests</Text>
      <Text role="caption" tone="muted">A task in an open PR shows “In PR”; a PR set to Merged lands its tasks.</Text>
    </div>
    <div className="grid gap-2 sm:grid-cols-[minmax(0,1fr)_minmax(0,16rem)_auto]">
      <Input value={link} onChange={setLink} size="sm" width="full" placeholder="Paste a PR link: https://github.com/owner/repo/pull/123"
        aria-label="PR link" invalid={!!link && !pasted} data-debug-id="taskchain-prs-link-input" />
      <Combobox multiple value={taskIds} onChange={setTaskIds} options={taskOptions} size="sm" placeholder="Its tasks (optional)"
        searchPlaceholder="Find a task" debugId="taskchain-prs-tasks" />
      <Button size="sm" variant="secondary" disabled={!pasted} loading={adding.isLoading} data-debug-id="taskchain-prs-add" onClick={() => void add()}>Add PR</Button>
    </div>
    {error ? <Text role="caption" tone="danger">{error}</Text> : null}
    {prs.data?.length ? <ul className="flex flex-col divide-y divide-[var(--color-border-subtle)] rounded-[var(--radius-md)] border border-subtle">
      {sortPrs(prs.data).map((pr) => <PrRow key={pr.pr_id} chainId={chainId} pr={pr} taskName={taskName} rows={rows} />)}
    </ul> : <Text role="caption" tone="muted">No PRs yet. Open one from a task's page, then paste its link here.</Text>}
  </section>;
}

function PrRow({ chainId, pr, taskName, rows }: { chainId: string; pr: ChainPr; taskName: (taskId: string) => string; rows: DeliveryRow[] }) {
  const [update] = useUpdateChainPrMutation();
  const [remove] = useRemoveChainPrMutation();
  const [linkTask] = useLinkPrTaskMutation();
  const [unlinkTask] = useUnlinkPrTaskMutation();
  const [adding, setAdding] = useState(false);
  const [error, setError] = useState('');
  const inPr = new Set(pr.tasks.map((t) => t.task_id));
  const options = rows.filter((r) => !inPr.has(r.task_id)).map((r) => ({ value: r.task_id, title: taskName(r.task_id), tag: shownLabel(r), subtitle: r.branch }));
  const run = async (p: Promise<any>) => {
    setError('');
    const result = await p;
    if (result && 'error' in result) setError(errorText(result.error));
  };
  const setState = (state: PrState) => run(update({ chainId, prId: pr.pr_id, state }));
  return <li className="flex flex-col gap-1.5 px-3 py-2" data-debug-id={`taskchain-prs-row-${pr.pr_id}`}>
    <div className="flex min-w-0 items-center gap-2">
      <PrChip pr={pr} />
      <span className="flex min-w-0 flex-1 flex-col">
        <span className="truncate text-body-sm text-primary">{pr.title || pr.url}</span>
        {pr.head_branch ? <Text role="code-sm" tone="muted" className="truncate">{pr.base_branch ? `${pr.head_branch} → ${pr.base_branch}` : pr.head_branch}</Text> : null}
      </span>
      <Menu label={`State of PR ${prName(pr)}`} align="end"
        trigger={<Button size="sm" variant="ghost" data-debug-id={`taskchain-prs-state-${pr.pr_id}`} trailing={<Icon name="chevron-down" size={12} />}>{PR_STATE_LABEL[pr.state]}</Button>}>
        {(['open', 'draft', 'merged', 'closed'] as PrState[]).map((s) => <Menu.Item key={s} data-debug-id={`taskchain-prs-state-${pr.pr_id}-${s}`}
          description={s === 'merged' ? 'Lands its tasks' : undefined} onClick={() => void setState(s)}>{PR_STATE_LABEL[s]}</Menu.Item>)}
      </Menu>
      <Menu label={`More for PR ${prName(pr)}`} align="end"
        trigger={<IconButton icon="more-horizontal" label={`More for PR ${prName(pr)}`} size="sm" data-debug-id={`taskchain-prs-more-${pr.pr_id}`} />}>
        <Menu.Item onClick={() => void navigator.clipboard?.writeText(pr.url)}>Copy link</Menu.Item>
        <Menu.Item danger description="Its tasks keep their delivery state" onClick={() => void run(remove({ chainId, prId: pr.pr_id }))}>Remove from the chain</Menu.Item>
      </Menu>
    </div>
    <div className="flex flex-wrap items-center gap-1.5 pl-1">
      <Text role="caption" tone="faint">Tasks</Text>
      {pr.tasks.map((t) => <span key={t.task_id} className="inline-flex h-6 items-center gap-1 rounded-[var(--radius-sm)] bg-neutral-soft pl-2 text-caption text-primary">
        {taskName(t.task_id)}
        <span className="text-faint">{t.how === 'branch' ? 'by branch' : 'added'}</span>
        <IconButton icon="close" label={`Take ${taskName(t.task_id)} out of PR ${prName(pr)}`} size="sm" className="!size-6"
          data-debug-id={`taskchain-prs-task-remove-${pr.pr_id}-${t.task_id}`} onClick={() => void run(unlinkTask({ chainId, prId: pr.pr_id, taskId: t.task_id }))} />
      </span>)}
      {adding && options.length
        ? <div className="w-56"><Combobox value="" onChange={(v) => { setAdding(false); if (v) void run(linkTask({ chainId, prId: pr.pr_id, taskId: v })); }}
            options={options} size="sm" placeholder="Choose a task" searchPlaceholder="Find a task" debugId={`taskchain-prs-task-add-${pr.pr_id}`} /></div>
        : options.length ? <button type="button" data-debug-id={`taskchain-prs-task-add-${pr.pr_id}`} onClick={() => setAdding(true)}
            className="h-6 rounded-[var(--radius-sm)] border border-dashed border-strong px-2 text-caption text-muted hover:text-primary focus-visible:outline-none focus-visible:shadow-focus">+ Task</button> : null}
    </div>
    {error ? <Text role="caption" tone="danger">{error}</Text> : null}
  </li>;
}

/** The home widget's delivery line, from the chain list's counts: attention first, then PRs, then landed. */
export function ChainDeliveryLine({ chainId, counts }: { chainId: string; counts?: Array<{ state: string; tasks: number }> }) {
  const line = deliveryLineFromCounts(counts);
  if (!line.text) return null;
  return <span className={`inline-flex items-center gap-1.5 text-caption ${TONE_TEXT[line.tone]}`} data-debug-id={`home-chain-delivery-${chainId}`}>
    <Icon name="git-branch" size={12} />{line.text}
  </span>;
}
