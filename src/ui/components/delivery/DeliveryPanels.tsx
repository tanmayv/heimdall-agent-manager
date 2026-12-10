// Delivery views for repo tasks (designs: task view, delivery states, board
// cards, chain popover, repo and worktree). Data: endpoints/delivery.ts;
// rules: deliveryModel.ts. Live: task/delivery_changed refetches them.

import React, { useMemo, useState } from 'react';
import { Alert, Button, Icon, IconButton, Input, Select, StatusPill, Text } from '@ui';
import { useListBridgesQuery } from '../../api/endpoints/bridgeSupport';
import {
  type DeliveryRow,
  useGetChainDeliveryRowsQuery,
  useGetTaskDeliveryViewQuery,
  useListReposQuery,
  useRefreshTaskDeliveryMutation,
  useSetTaskRepoMutation,
} from '../../api/endpoints/delivery';
import { ChainCommits, DeliveryDisclosure, DeliveryDoctor, DestinationField, TaskChanges } from './DeliveryDetails';
import { useGetTaskDeliveryDoctorQuery } from '../../api/endpoints/delivery';
import { ShownStateChip, TaskDeliveryActions } from './DeliveryActions';
import {
  chainSummary,
  countsText,
  deliverySentence,
  groupChainRows,
  machineLabel,
  progressSteps,
  relativeAge,
  shownLabel,
  shownState,
  sourceLabel,
  stateMeta,
} from './deliveryModel';

export function DeliveryStatePill({ state, debugId }: { state: string; debugId?: string }) {
  const meta = stateMeta(state);
  return <StatusPill tone={meta.tone} data-debug-id={debugId}>{meta.label}</StatusPill>;
}

/** The board card's one line: state, then commits · files · +adds −dels. */
export function CompactDeliveryLine({ row }: { row: DeliveryRow }) {
  const changed = row.commits > 0 || row.files > 0;
  // Rows carried over from the old tracker have no counts until re-checked.
  if (row.source === 'migrated') {
    return <span className="inline-flex min-w-0 items-center gap-1.5" data-debug-id={`task-card-delivery-${row.task_id}`}>
      <ShownStateChip row={row} />
      <span className="hidden truncate text-caption text-muted md:inline">not re-checked yet</span>
    </span>;
  }
  return <span className="inline-flex min-w-0 items-center gap-1.5" data-debug-id={`task-card-delivery-${row.task_id}`}>
    <ShownStateChip row={row} />
    <span className="hidden truncate text-caption text-muted md:inline">
      {countsText(row)}
      {changed ? <> · <span className="text-success">+{row.adds}</span> <span className="text-danger">−{row.dels}</span></> : null}
    </span>
  </span>;
}

function useMachineName() {
  const bridges = useListBridgesQuery(undefined);
  return (id: string) => {
    const rows: any[] = (bridges.data as any)?.bridges || (Array.isArray(bridges.data) ? bridges.data : []);
    const row = rows.find((b) => String(b?.bridge_id || b?.id || '') === id);
    return String(row?.label || row?.machine_hostname || machineLabel(id));
  };
}

function Stat({ label, value, tone }: { label: string; value: React.ReactNode; tone?: 'success' | 'danger' }) {
  return <div className="flex flex-col gap-1 rounded-[var(--radius-md)] border border-subtle bg-surface-raised p-3">
    <Text role="label" tone="muted">{label}</Text>
    <Text role="headline" tone={tone}>{value}</Text>
  </div>;
}

function Steps({ row }: { row: DeliveryRow | null }) {
  const steps = progressSteps(row);
  return <ol aria-label="Delivery progress" className="flex flex-wrap items-center gap-2">
    {steps.map((s, i) => <React.Fragment key={s.key}>
      {i > 0 ? <li aria-hidden="true" className="h-px w-8 bg-strong" /> : null}
      <li className={`flex items-center gap-1.5 text-body-sm ${s.done ? 'text-primary' : 'text-muted'}`}>
        {s.done ? <Icon name="check" size={14} className="text-success" /> : <span aria-hidden="true" className="inline-block size-3 rounded-full border border-strong" />}
        {s.label}<span className="sr-only">{s.done ? ' (done)' : ' (not yet)'}</span>
      </li>
    </React.Fragment>)}
  </ol>;
}

/**
 * The repo picker. Changing a repo that already has commits asks first: the
 * commits stay pinned on the old repo and the agent starts over.
 */
function RepoPicker({ taskId, chainId, currentRepoId, currentDest, commits, onDone }: {
  taskId: string; chainId: string; currentRepoId: string; currentDest: string; commits: number; onDone: () => void;
}) {
  const repos = useListReposQuery();
  const [repoId, setRepoId] = useState(currentRepoId);
  const [dest, setDest] = useState(currentDest);
  const [confirming, setConfirming] = useState(false);
  const [setRepo, state] = useSetTaskRepoMutation();
  const options = (repos.data || []).map((r) => ({ value: r.repo_id, label: r.name, textValue: r.name }));
  const changingRepo = repoId !== currentRepoId;
  const save = async (confirmed = false) => {
    if (changingRepo && currentRepoId && commits > 0 && !confirmed) { setConfirming(true); return; }
    const result = await setRepo({ taskId, chainId, repoId, destRef: repoId ? dest.trim() : '' });
    if (!('error' in result)) onDone();
  };
  const repoName = (repos.data || []).find((r) => r.repo_id === repoId)?.name || repoId;
  if (confirming) {
    return <Alert tone="warning" title={`Change repo to ${repoName || 'none'}?`}>
      <p className="mb-3">This task has {commits} {commits === 1 ? 'commit' : 'commits'} on the current repo. They won't move: they stay on that repo's task branch on the agent's machine. If an agent is working on it, it's told to continue in the new repo.</p>
      <div className="flex justify-end gap-2">
        <Button size="sm" variant="secondary" data-debug-id="ticket-delivery-repo-keep" onClick={() => setConfirming(false)}>Keep current repo</Button>
        <Button size="sm" variant="primary" data-debug-id="ticket-delivery-repo-confirm" loading={state.isLoading} onClick={() => void save(true)}>Change repo</Button>
      </div>
    </Alert>;
  }
  return <div className="flex flex-col gap-3" data-debug-id="ticket-delivery-repo-picker">
    <div className="grid gap-3 sm:grid-cols-[minmax(0,1fr)_minmax(0,14rem)]">
      <label className="flex min-w-0 flex-col gap-1">
        <Text role="label" tone="muted">Repo</Text>
        <Select value={repoId} onChange={setRepoId} width="full" placeholder={repos.isLoading ? 'Loading repos…' : 'Choose a repo'}
          options={[{ value: '', label: 'No repo (no tracking)', textValue: 'No repo' }, ...options]}
          aria-label="Repo" data-debug-id="ticket-delivery-repo-select" />
      </label>
      <div className="flex min-w-0 flex-col gap-1">
        <Text role="label" tone="muted">Destination branch</Text>
        {repoId
          ? <DestinationField taskId={taskId} enabled={repoId === currentRepoId} value={dest} onChange={setDest} />
          : <Input value="" onChange={() => undefined} width="full" placeholder="Repo default" disabled aria-label="Destination branch" data-debug-id="ticket-delivery-dest-input" />}
      </div>
    </div>
    {state.isError ? <Text role="caption" tone="danger">{String((state.error as any)?.error || 'Could not save')}</Text> : null}
    {!options.length && !repos.isLoading ? <Text role="caption" tone="muted">No repos yet. Add one with ham-ctl hub repos add --url &lt;remote&gt;.</Text> : null}
    <div className="flex justify-end gap-2">
      <Button size="sm" variant="ghost" data-debug-id="ticket-delivery-repo-cancel" onClick={onDone}>Cancel</Button>
      <Button size="sm" variant="secondary" data-debug-id="ticket-delivery-repo-save" loading={state.isLoading}
        disabled={repoId === currentRepoId && dest.trim() === currentDest} onClick={() => void save()}>Save</Button>
    </div>
  </div>;
}

/**
 * The task page's Delivery section. Without a repo it offers one and shows
 * `legacy` (the chain-directory delivery) beneath; with one it shows the
 * state, counts, worktree and destination.
 */
export function TaskDeliveryPanel({ chainId, taskId, legacy }: { chainId: string; taskId: string; legacy?: React.ReactNode }) {
  const view = useGetTaskDeliveryViewQuery({ taskId });
  const machine = useMachineName();
  const [editing, setEditing] = useState(false);
  const [copied, setCopied] = useState(false);
  // The refresh icon re-checks on the task's machine, then runs the delivery
  // check; its panel opens only when the check finds a problem.
  const [check, setCheck] = useState({ nonce: 0, dismissed: false });
  const [refresh, refreshing] = useRefreshTaskDeliveryMutation();
  const doctor = useGetTaskDeliveryDoctorQuery({ taskId, nonce: check.nonce }, { skip: !check.nonce });
  const repo = view.data?.repo ?? null;
  const row = view.data?.row ?? null;
  if (view.isLoading) return null;
  if (view.isError && !view.data) return legacy ? <>{legacy}</> : null;
  const checking = refreshing.isLoading || doctor.isFetching;
  const runCheck = async () => {
    await refresh({ taskId, chainId });
    setCheck({ nonce: Date.now(), dismissed: false });
  };
  const showCheck = !!check.nonce && !check.dismissed && !doctor.isFetching && (doctor.isError || doctor.data?.report.ok === false);
  const header = <div className="flex flex-wrap items-start justify-between gap-3">
    <div className="flex min-w-0 items-center gap-2">
      <Text role="heading" as="h2">Delivery</Text>
      {repo ? (row ? <ShownStateChip row={row.worktree === 'failed' ? { ...row, state: 'attention', shown_state: 'attention' } : row} debugId="ticket-delivery-state" />
        : <DeliveryStatePill state="working" debugId="ticket-delivery-state" />) : null}
    </div>
    {repo ? <TaskDeliveryActions chainId={chainId} taskId={taskId} row={row} refreshing={checking} onRefresh={() => void runCheck()} /> : null}
  </div>;
  if (!repo) {
    return <>
      <section aria-label="Delivery" data-debug-id="ticket-delivery" className="flex flex-col gap-3 rounded-[var(--radius-lg)] border border-subtle bg-surface p-4">
        {header}
        {editing
          ? <RepoPicker taskId={taskId} chainId={chainId} currentRepoId="" currentDest="" commits={0} onDone={() => setEditing(false)} />
          : <div className="flex flex-wrap items-center justify-between gap-3">
              <Text role="body-sm" tone="muted">{deliverySentence(null, null)}</Text>
              <Button size="sm" variant="secondary" data-debug-id="ticket-delivery-set-repo" onClick={() => setEditing(true)}>Set repo</Button>
            </div>}
      </section>
      {legacy}
    </>;
  }
  const changed = (row?.commits ?? 0) > 0 || (row?.files ?? 0) > 0;
  const copyPath = async () => {
    if (!row?.worktree_path) return;
    try { await navigator.clipboard.writeText(row.worktree_path); setCopied(true); setTimeout(() => setCopied(false), 1500); } catch { /* clipboard denied */ }
  };
  return <section aria-label="Delivery" data-debug-id="ticket-delivery" className="flex flex-col gap-4 rounded-[var(--radius-lg)] border border-subtle bg-surface p-4">
    {header}
    <Text role="body">{deliverySentence(row, repo)}</Text>
    {row?.worktree === 'preparing' ? <div aria-hidden="true" className="h-1 overflow-hidden rounded-full bg-neutral-soft"><div className="h-1 w-1/3 animate-pulse rounded-full bg-info" /></div> : null}
    {refreshing.isError ? <Text role="caption" tone="danger" data-debug-id="ticket-delivery-refresh-error">{String((refreshing.error as any)?.error || 'Could not re-check')}</Text> : null}
    {showCheck ? <DeliveryDoctor data={doctor.data} error={doctor.isError ? doctor.error : undefined} onClose={() => setCheck((c) => ({ ...c, dismissed: true }))} /> : null}
    <Steps row={row} />
    {row ? <dl className="grid grid-cols-2 gap-3 sm:grid-cols-4">
      <Stat label="Commits" value={row.commits} />
      <Stat label="Files changed" value={row.files} />
      <Stat label="Additions" value={`+${row.adds}`} tone={changed ? 'success' : undefined} />
      <Stat label="Deletions" value={`−${row.dels}`} tone={changed ? 'danger' : undefined} />
    </dl> : null}
    {row?.head_sha ? <TaskChanges taskId={taskId} head={row.head_sha} commits={row.commits} files={row.files} /> : null}
    {editing
      ? <RepoPicker taskId={taskId} chainId={chainId} currentRepoId={repo.repo_id} currentDest={view.data?.repo?.dest === row?.dest_ref ? '' : (row?.dest_ref || '')}
          commits={row?.commits ?? 0} onDone={() => setEditing(false)} />
      : <dl className="grid grid-cols-[6rem_minmax(0,1fr)] items-center gap-x-3 gap-y-2">
          <dt><Text role="label" tone="muted">Repo</Text></dt>
          <dd className="flex min-w-0 items-center gap-3">
            <Text role="code" className="truncate" title={repo.remote_url || repo.name}>{repo.name}</Text>
            <Button size="sm" variant="ghost" data-debug-id="ticket-delivery-change" onClick={() => setEditing(true)}>Change</Button>
          </dd>
          {row?.worktree_path ? <>
            <dt><Text role="label" tone="muted">Worktree</Text></dt>
            <dd className="flex min-w-0 items-center gap-2">
              <span className="shrink-0 rounded-[var(--radius-sm)] bg-neutral-soft px-1.5 text-caption text-primary">{machine(row.bridge_id)}</span>
              <Text role="code" className="min-w-0 flex-1 truncate" title={row.worktree_path}>{row.worktree_path}</Text>
              <IconButton icon={copied ? 'check' : 'copy'} label="Copy worktree path" size="sm" data-debug-id="ticket-delivery-copy-path" onClick={() => void copyPath()} />
            </dd>
          </> : null}
          <dt><Text role="label" tone="muted">Branch</Text></dt>
          <dd className="min-w-0">
            <Text role="code" className="break-all">{row?.branch || `heimdall/${taskId}`}</Text>
            <Text role="caption" tone="muted"> into </Text>
            <Text role="code">{row?.dest_ref || repo.dest || 'repo default'}</Text>
          </dd>
        </dl>}
    {row ? <Text role="caption" tone="faint" data-debug-id="ticket-delivery-asof">
      {[relativeAge(row.observed_at) && `As of ${relativeAge(row.observed_at)}`, sourceLabel(row.source), row.bridge_id && machine(row.bridge_id)].filter(Boolean).join(' · ')}
    </Text> : null}
  </section>;
}

/**
 * The chain popover's Delivery row: a summary when closed; per repo and
 * destination when open, a state bar, counts, totals and the tasks.
 */
export function ChainDeliverySection({ chainId, isMobile = false, onOpenTicket, taskLabel }: {
  chainId: string; isMobile?: boolean; onOpenTicket?: (taskId: string) => void;
  /** The ticket's key and title, from the chain's task list. */
  taskLabel?: (taskId: string) => React.ReactNode;
}) {
  const [open, setOpen] = useState(false);
  const rows = useGetChainDeliveryRowsQuery({ chainId });
  const repos = useListReposQuery(undefined, { skip: !open });
  const tasks = rows.data?.tasks ?? [];
  const summary = chainSummary(tasks);
  const groups = useMemo(() => groupChainRows(tasks, repos.data || []), [tasks, repos.data]);
  if (!tasks.length) return null;
  const toneText = summary.tone === 'danger' ? 'text-danger' : summary.tone === 'warning' ? 'text-warning' : summary.tone === 'success' ? 'text-success' : 'text-muted';
  return <>
    <button type="button" aria-expanded={open} data-debug-id="chain-side-panel-delivery-toggle" onClick={() => setOpen((v) => !v)}
      className={`flex items-center gap-2.5 rounded-[var(--radius-md)] px-2 text-left text-body-sm text-primary hover:bg-neutral-soft focus-visible:outline-none focus-visible:shadow-focus ${isMobile ? 'min-h-11' : 'h-8'} ${open ? 'bg-neutral-soft' : ''}`}>
      <Icon name="git-branch" size={15} className="text-muted" />
      Delivery
      <span className={`ml-auto text-caption font-medium ${toneText}`}>{summary.text}</span>
      <Icon name={open ? 'chevron-up' : 'chevron-down'} size={12} className="text-faint" />
    </button>
    {open ? <div data-debug-id="chain-side-panel-delivery" className="flex max-h-[50vh] flex-col gap-4 overflow-y-auto px-2 pb-2 pt-1">
      {groups.map((g) => <div key={g.key} className="flex flex-col gap-2.5">
        <div className="flex flex-col gap-0.5 rounded-[var(--radius-md)] border border-subtle bg-surface-raised px-3 py-2.5">
          <Text role="caption" tone="faint">Lands in</Text>
          <Text role="code">{g.dest || 'repo default'}</Text>
          <Text role="code-sm" tone="muted" className="truncate" title={g.remoteUrl}>{g.repoName}</Text>
        </div>
        <div aria-hidden="true" className="flex h-1.5 gap-0.5 overflow-hidden rounded-full">
          {g.segments.map((s) => <div key={s.state} style={{ flex: `${s.count} 1 0` }} className={SEGMENT_BG[stateMeta(s.state).tone]} />)}
        </div>
        <div className="flex flex-wrap gap-x-3 gap-y-1">
          {g.segments.map((s) => <span key={s.state} className="inline-flex items-center gap-1.5 text-caption text-muted">
            <span aria-hidden="true" className={`size-1.5 rounded-full ${SEGMENT_BG[stateMeta(s.state).tone]}`} />{stateMeta(s.state).label} {s.count}
          </span>)}
        </div>
        <Text role="caption" tone="muted">
          {countsText(g.totals)} · <span className="text-success">+{g.totals.adds}</span> <span className="text-danger">−{g.totals.dels}</span>
        </Text>
        <ul className="flex flex-col">
          {g.tasks.map((t) => <li key={t.task_id}>
            <button type="button" data-debug-id={`chain-side-panel-delivery-task-${t.task_id}`} onClick={() => onOpenTicket?.(t.task_id)}
              className="flex min-h-7 w-full items-center gap-2 rounded-[var(--radius-sm)] px-1 text-left hover:bg-neutral-soft focus-visible:outline-none focus-visible:shadow-focus">
              <span className="min-w-0 flex-1 truncate text-body-sm text-primary">{taskLabel ? taskLabel(t.task_id) : <Text role="code-sm" tone="muted">{t.branch || t.task_id}</Text>}</span>
              <DeliveryStatePill state={shownState(t)} />
            </button>
          </li>)}
        </ul>
      </div>)}
      <DeliveryDisclosure label="All commits" debugId="chain-side-panel-delivery-commits-toggle">
        {() => <ChainCommits chainId={chainId} taskLabel={taskLabel} />}
      </DeliveryDisclosure>
    </div> : null}
  </>;
}

const SEGMENT_BG: Record<string, string> = {
  success: 'bg-success', info: 'bg-info', warning: 'bg-warning', danger: 'bg-danger', neutral: 'bg-strong', pending: 'bg-info',
};
