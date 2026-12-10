// Delivery details for repo tasks, fetched from the task's machine on demand:
// commits, changed files with their diffs, the doctor report, destination
// branches and every commit in a chain. Nothing here loads until opened.

import React, { useState } from 'react';
import { Button, Icon, IconButton, Input, Select, Text } from '@ui';
import {
  type DeliveryCheck,
  type DeliveryCommit,
  type DeliveryDoctor as DeliveryDoctorData,
  useGetChainDeliveryCommitsQuery,
  useGetTaskDeliveryBranchesQuery,
  useGetTaskDeliveryCommitsQuery,
  useGetTaskDeliveryDiffQuery,
  useGetTaskDeliveryFilesQuery,
} from '../../api/endpoints/delivery';
import { diffLineKind, shortSha } from './deliveryModel';

function errorText(error: unknown): string {
  return String((error as any)?.error || (error as any)?.message || 'The machine could not answer');
}

function Disclosure({ label, count, debugId, children, defaultOpen = false }: {
  label: string; count?: number; debugId: string; children: () => React.ReactNode; defaultOpen?: boolean;
}) {
  const [open, setOpen] = useState(defaultOpen);
  return <div className="flex flex-col gap-2">
    <button type="button" aria-expanded={open} data-debug-id={debugId} onClick={() => setOpen((v) => !v)}
      className="flex h-8 items-center gap-2 rounded-[var(--radius-md)] px-1 text-left text-body-sm font-medium text-primary hover:bg-neutral-soft focus-visible:outline-none focus-visible:shadow-focus">
      <Icon name={open ? 'chevron-down' : 'chevron-right'} size={12} className="text-faint" />
      {label}
      {count !== undefined ? <span className="text-caption text-muted">{count}</span> : null}
    </button>
    {open ? children() : null}
  </div>;
}

function Loading({ what }: { what: string }) {
  return <Text role="caption" tone="muted">Asking the task's machine for {what}…</Text>;
}

export function CommitRows({ commits, debugPrefix }: { commits: DeliveryCommit[]; debugPrefix: string }) {
  return <ul className="flex flex-col divide-y divide-[var(--color-border-subtle)] rounded-[var(--radius-md)] border border-subtle">
    {commits.map((c) => <li key={c.sha} data-debug-id={`${debugPrefix}-${c.sha.slice(0, 12)}`} className="flex min-w-0 items-baseline gap-3 px-3 py-2">
      <Text role="code-sm" tone="muted" className="shrink-0" title={c.sha}>{shortSha(c.sha)}</Text>
      <span className="min-w-0 flex-1">
        <span className="block truncate text-body-sm text-primary" title={c.subject}>{c.subject || '(no message)'}</span>
        <span className="block truncate text-caption text-muted">
          {c.author}{c.at ? ` · ${new Date(c.at * 1000).toLocaleString()}` : ''}{c.parents.length > 1 ? ' · merge' : ''}
        </span>
      </span>
      <span className="shrink-0 text-caption"><span className="text-success">+{c.adds}</span> <span className="text-danger">−{c.dels}</span></span>
    </li>)}
  </ul>;
}

export function TaskCommits({ taskId, head }: { taskId: string; head: string }) {
  const q = useGetTaskDeliveryCommitsQuery({ taskId, head });
  if (q.isLoading) return <Loading what="its commits" />;
  if (q.isError) return <Text role="caption" tone="danger" data-debug-id="ticket-delivery-commits-error">{errorText(q.error)}</Text>;
  const commits = q.data?.commits ?? [];
  if (!commits.length) return <Text role="caption" tone="muted">No commits since the task's base.</Text>;
  return <div className="flex flex-col gap-1.5" data-debug-id="ticket-delivery-commits">
    <CommitRows commits={commits} debugPrefix="ticket-delivery-commit" />
    {q.data?.truncated ? <Text role="caption" tone="muted">Showing the newest {commits.length}. Run ham-ctl hub delivery commits --task-id {taskId} for the rest.</Text> : null}
  </div>;
}

function Patch({ taskId, head, path }: { taskId: string; head: string; path: string }) {
  const q = useGetTaskDeliveryDiffQuery({ taskId, head, path });
  if (q.isLoading) return <Loading what="the diff" />;
  if (q.isError) return <Text role="caption" tone="danger">{errorText(q.error)}</Text>;
  const lines = (q.data?.patch || '').split('\n');
  const LINE_CLASS: Record<string, string> = {
    add: 'bg-success-soft text-success', del: 'bg-danger-soft text-danger', hunk: 'text-info', meta: 'text-faint', context: 'text-primary',
  };
  return <div className="flex flex-col gap-1">
    <pre data-debug-id="ticket-delivery-diff" className="max-h-96 overflow-auto rounded-[var(--radius-md)] border border-subtle bg-surface-raised py-2 font-mono text-[12px] leading-5">
      {lines.map((line, i) => <div key={i} className={`whitespace-pre px-3 ${LINE_CLASS[diffLineKind(line)]}`}>{line || ' '}</div>)}
    </pre>
    {q.data?.truncated ? <Text role="caption" tone="muted">The diff is long; this is its start.</Text> : null}
  </div>;
}

export function TaskFiles({ taskId, head }: { taskId: string; head: string }) {
  const q = useGetTaskDeliveryFilesQuery({ taskId, head });
  const [openPath, setOpenPath] = useState('');
  if (q.isLoading) return <Loading what="the changed files" />;
  if (q.isError) return <Text role="caption" tone="danger" data-debug-id="ticket-delivery-files-error">{errorText(q.error)}</Text>;
  const files = q.data?.files ?? [];
  if (!files.length) return <Text role="caption" tone="muted">No changed files.</Text>;
  return <ul className="flex flex-col gap-1" data-debug-id="ticket-delivery-files">
    {files.map((f) => <li key={f.path} className="flex flex-col gap-1">
      <button type="button" aria-expanded={openPath === f.path} disabled={f.binary}
        data-debug-id={`ticket-delivery-file-${f.path}`} onClick={() => setOpenPath((p) => (p === f.path ? '' : f.path))}
        className="flex min-h-7 w-full min-w-0 items-center gap-2 rounded-[var(--radius-sm)] px-1 text-left hover:bg-neutral-soft disabled:cursor-default disabled:hover:bg-transparent focus-visible:outline-none focus-visible:shadow-focus">
        <Icon name="file" size={13} className="shrink-0 text-faint" />
        <Text role="code-sm" className="min-w-0 flex-1 truncate" title={f.path}>{f.path}</Text>
        {f.binary
          ? <span className="shrink-0 text-caption text-muted">binary</span>
          : <span className="shrink-0 text-caption"><span className="text-success">+{f.adds}</span> <span className="text-danger">−{f.dels}</span></span>}
      </button>
      {openPath === f.path ? <Patch taskId={taskId} head={head} path={f.path} /> : null}
    </li>)}
  </ul>;
}

/** The changes section of a submitted repo task: commits, then files. */
export function TaskChanges({ taskId, head, commits, files }: { taskId: string; head: string; commits: number; files: number }) {
  if (!head) return null;
  return <div className="flex flex-col gap-1" data-debug-id="ticket-delivery-changes">
    <Disclosure label="Commits" count={commits} debugId="ticket-delivery-commits-toggle">{() => <TaskCommits taskId={taskId} head={head} />}</Disclosure>
    <Disclosure label="Files" count={files} debugId="ticket-delivery-files-toggle">{() => <TaskFiles taskId={taskId} head={head} />}</Disclosure>
  </div>;
}

function CheckRow({ check }: { check: DeliveryCheck }) {
  const [copied, setCopied] = useState(false);
  const copy = async () => {
    try { await navigator.clipboard.writeText(check.fix); setCopied(true); setTimeout(() => setCopied(false), 1500); } catch { /* clipboard denied */ }
  };
  return <li className="flex items-start gap-2.5 py-1.5" data-debug-id={`ticket-delivery-check-${check.name.replace(/\s+/g, '-')}`}>
    <Icon name={check.ok ? 'check' : 'alert'} size={14} className={`mt-0.5 shrink-0 ${check.ok ? 'text-success' : 'text-danger'}`} />
    <span className="flex min-w-0 flex-1 flex-col gap-0.5">
      <span className="text-body-sm text-primary">{check.name}<span className="sr-only">{check.ok ? ': ok' : ': problem'}</span></span>
      <span className="break-words text-caption text-muted">{check.detail}</span>
      {check.fix ? <span className="flex min-w-0 items-center gap-1.5">
        <Text role="code-sm" className="min-w-0 flex-1 break-all">{check.fix}</Text>
        <IconButton icon={copied ? 'check' : 'copy'} label="Copy the fix" size="sm" onClick={() => void copy()} />
      </span> : null}
    </span>
  </li>;
}

/** The delivery check: every check from the task's machine, problems first. */
export function DeliveryDoctor({ data, error, onClose }: { data?: DeliveryDoctorData; error?: unknown; onClose: () => void }) {
  const checks = [...(data?.report.checks ?? [])].sort((a, b) => Number(a.ok) - Number(b.ok));
  const problems = checks.filter((c) => !c.ok).length;
  return <div data-debug-id="ticket-delivery-doctor" className="flex flex-col gap-2 rounded-[var(--radius-md)] border border-subtle bg-surface-raised p-3">
    <div className="flex items-center justify-between gap-2">
      <Text role="label">Delivery check{data?.bridge_id ? ` · ${data.bridge_id}` : ''}{problems ? ` · ${problems} ${problems === 1 ? 'problem' : 'problems'}` : ''}</Text>
      <IconButton icon="close" label="Close the check" size="sm" data-debug-id="ticket-delivery-doctor-close" onClick={onClose} />
    </div>
    {error ? <Text role="caption" tone="danger">{errorText(error)}</Text> : null}
    {checks.length ? <ul className="flex flex-col divide-y divide-[var(--color-border-subtle)]">{checks.map((c) => <CheckRow key={c.name} check={c} />)}</ul> : null}
  </div>;
}

/**
 * The destination field: the repo's branches from the task's machine, or a
 * typed name (a branch that does not exist yet, or when the machine is away).
 */
export function DestinationField({ taskId, enabled, value, onChange }: {
  taskId: string; enabled: boolean; value: string; onChange: (v: string) => void;
}) {
  const branches = useGetTaskDeliveryBranchesQuery({ taskId }, { skip: !enabled });
  const [typing, setTyping] = useState(false);
  const names = (branches.data?.branches ?? []).map((b) => b.name);
  const fallback = branches.data?.default_branch || '';
  const canPick = enabled && !typing && !branches.isError && names.length > 0 && (value === '' || names.includes(value));
  if (!canPick) {
    return <div className="flex flex-col gap-1">
      <Input value={value} onChange={onChange} width="full" placeholder={fallback ? `Repo default (${fallback})` : 'Repo default'}
        aria-label="Destination branch" data-debug-id="ticket-delivery-dest-input" />
      {enabled && branches.isFetching ? <Text role="caption" tone="muted">Loading branches…</Text> : null}
      {enabled && branches.isError ? <Text role="caption" tone="muted">Branches unavailable: {errorText(branches.error)}</Text> : null}
      {enabled && value && names.length && !names.includes(value)
        ? <Text role="caption" tone="warning" data-debug-id="ticket-delivery-dest-missing">origin has no branch {value} yet: the first merge will create it.</Text>
        : null}
      {typing && names.length ? <Button size="sm" variant="ghost" data-debug-id="ticket-delivery-dest-pick" onClick={() => { setTyping(false); onChange(''); }}>Pick from branches</Button> : null}
    </div>;
  }
  const options = [
    { value: '', label: fallback ? `Repo default (${fallback})` : 'Repo default', textValue: 'Repo default' },
    ...names.map((n) => ({ value: n, label: n, textValue: n })),
  ];
  return <div className="flex flex-col gap-1">
    <Select value={value} onChange={onChange} width="full" options={options} aria-label="Destination branch" data-debug-id="ticket-delivery-dest-select" />
    {branches.data?.note ? <Text role="caption" tone="muted">{branches.data.note}</Text> : null}
    <Button size="sm" variant="ghost" data-debug-id="ticket-delivery-dest-type" onClick={() => setTyping(true)}>Type a branch name</Button>
  </div>;
}

/** Every commit in the chain, task by task (the popover's "All commits"). */
export function ChainCommits({ chainId, taskLabel }: { chainId: string; taskLabel?: (taskId: string) => React.ReactNode }) {
  const q = useGetChainDeliveryCommitsQuery({ chainId });
  if (q.isLoading) return <Loading what="the chain's commits" />;
  if (q.isError) return <Text role="caption" tone="danger">{errorText(q.error)}</Text>;
  const items = q.data ?? [];
  const total = items.reduce((n, i) => n + (i.commits?.length ?? 0), 0);
  return <div className="flex flex-col gap-3" data-debug-id="chain-side-panel-delivery-commits">
    <Text role="caption" tone="muted">{total} {total === 1 ? 'commit' : 'commits'} across {items.length} {items.length === 1 ? 'task' : 'tasks'}</Text>
    {items.map((i) => <div key={i.task_id} className="flex flex-col gap-1.5">
      <span className="truncate text-body-sm font-medium text-primary">{taskLabel ? taskLabel(i.task_id) : i.task_id}</span>
      {i.error
        ? <Text role="caption" tone="muted">{i.error}</Text>
        : <CommitRows commits={i.commits ?? []} debugPrefix={`chain-side-panel-delivery-commit-${i.task_id}`} />}
    </div>)}
  </div>;
}

export { Disclosure as DeliveryDisclosure };
