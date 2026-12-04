import { useRef, useState } from 'react';
import { Button, Text } from '@ui';
import {
  useFetchChainDeliveryQuery, useFetchTaskDeliveryQuery, useFetchDeliveryDetailsQuery,
  useLazyFetchChainDeliveryQuery, useLazyFetchTaskDeliveryQuery,
} from '../../api/endpoints/tasks';
import type { ChainDelivery, DeliveryBucket, DeliveryDetailRef, DeliveryDetails, DeliveryDetailsRequest, DeliveryDirectory, DeliveryRef, DeliveryTask, TaskDelivery } from '../../api/workDelivery';
import { keyFor } from '../tasks/ticketModel';
import type { TaskNameSources } from '../tasks/taskNames';
import { VaultText } from '../vault/VaultText';
import { DeliveryStatus, DeliveryTime } from './DeliveryStatus';
import { TicketGitActions } from './TicketActions';

const causes: Record<string, string> = {
  conflict: 'Conflict', diverged: 'Diverged', push_rejected: 'Push rejected',
  stale_base: 'Stale base', wrong_base: 'Wrong base',
};

function refLabel(ref: DeliveryRef) {
  if (ref.submitted_head_sha) {
    if (ref.offline || ref.bucket === 'unknown') return 'Unverified';
    if (ref.bucket === 'not_landed') return 'Pending';
  }
  if (ref.offline) return 'Device offline';
  if (ref.provider === 'jj') return 'Unsupported repository';
  if (ref.landed_local && ref.bucket === 'not_landed') return 'Landed locally only';
  if (ref.bucket === 'needs_integration' && ref.cause) return causes[ref.cause];
  return undefined;
}

function refIdentity(ref: { clone_id: number | string; branch: string }) {
  return `${ref.clone_id}:${ref.branch}`;
}

function DeviceTable({ refs, diagnostics, unavailable, directoryId, historicalRefs }: {
  refs: DeliveryRef[];
  diagnostics?: DeliveryDetailRef[] | null;
  unavailable?: Extract<DeliveryDetails, { status: 'unavailable' }>;
  directoryId?: string;
  historicalRefs: ReadonlySet<string>;
}) {
  if (!refs.length) return <p className="px-3 py-2 text-caption text-muted">No registered work refs.</p>;
  const byRef = new Map((diagnostics || []).map((detail) => [refIdentity(detail), detail]));
  return <div className="delivery-table-scroll" tabIndex={0} role="region" aria-label="Device details">
    <table className="delivery-table">
      <thead><tr><th scope="col">Device</th><th scope="col">Delivery</th><th scope="col">Branch / head</th><th scope="col" className="whitespace-nowrap">Ahead / behind</th><th scope="col">Uncommitted</th><th scope="col">As of</th></tr></thead>
      <tbody>{refs.map((ref) => {
        const identity = refIdentity(ref);
        const historical = historicalRefs.has(identity);
        const lookup = byRef.get(identity);
        // Don't combine measurements from a newer head with a saved older ref.
        const detail = !historical && !ref.offline && lookup?.head_sha === ref.head_sha ? lookup : undefined;
        const evidence = ref.submitted_head_sha ? (ref.bucket === 'landed' && !ref.offline ? 'ancestor' : null) : detail?.landed_evidence;
        const refUnavailable = ref.directory_id === directoryId ? unavailable : undefined;
        return <tr key={refIdentity(ref)}>
          <td>{ref.device || ref.bridge_id}</td>
          <td><DeliveryStatus status={ref.offline || ref.provider === 'jj' ? 'unknown' : ref.bucket}
            label={refLabel(ref)}
            explanation={historical ? 'Saved observation. This directory has no configured destination.'
              : ref.offline ? 'Device offline. These are the last saved branch and head.'
              : ref.provider === 'jj' ? 'jj repositories are not supported for Git delivery tracking.'
              : ref.submitted_head_sha ? 'Checks whether the configured destination contains the accepted commit.' : undefined} />
            {ref.stale_base_possible && !ref.offline && <span className="block text-warning">Possible stale base</span>}
            {evidence && evidence !== 'none' && <span className="block text-muted">{evidence === 'ancestor' ? 'Ancestor match' : 'Content match'}</span>}
            {detail?.cross_copy?.state === 'different' && <span className="block text-warning">Copies differ</span>}
          </td>
          <td><code title={ref.head_sha || undefined}>{ref.branch || '—'}{ref.head_sha && ` · ${ref.head_sha.slice(0, 8)}`}</code>
            {ref.submitted_head_sha && <span className="block text-muted">
              Submitted <code title={ref.submitted_head_sha}>{ref.submitted_head_sha.slice(0, 8)}</code>
              {ref.submitted_dest_sha && <> · Destination <code title={ref.submitted_dest_sha}>{ref.submitted_dest_sha.slice(0, 8)}</code></>}
            </span>}
            {detail?.diffstat && <span className="block text-muted">
              {detail.diffstat.files}{detail.diffstat.truncated ? '+' : ''} files · +{detail.diffstat.insertions} / −{detail.diffstat.deletions}
            </span>}
          </td>
          <td className="tabular-nums">{detail?.ahead ?? '—'} / {detail?.behind ?? '—'}</td>
          <td className="tabular-nums">{detail?.dirty_files ?? '—'}</td>
          <td>{historical ? <span>Saved report · </span> : (ref.offline || refUnavailable) && <span>Unavailable · </span>}
            <DeliveryTime value={detail?.as_of || ref.reported_at || refUnavailable?.as_of || undefined} />
          </td>
        </tr>;
      })}</tbody>
    </table>
  </div>;
}

function DirectoryOptions({ directories, directoryId, onSelect }: {
  directories: { id: string; label: string }[];
  directoryId: string;
  onSelect: (id: string) => void;
}) {
  if (directories.length < 2) return null;
  const occurrences = new Map<string, number>();
  for (const { label } of directories) occurrences.set(label, (occurrences.get(label) || 0) + 1);
  return <div className="flex flex-wrap items-center gap-1.5 px-3 py-2" role="group" aria-label="Load details from a directory">
    <Text role="caption" tone="muted">Load details from a directory</Text>
    {directories.map(({ id, label }) => <Button key={id} type="button" size="sm" variant={directoryId === id ? 'primary' : 'secondary'}
      data-debug-id={`delivery-directory-${id}`} aria-pressed={directoryId === id} onClick={() => onSelect(id)}>
      {label}{(occurrences.get(label) || 0) > 1 ? ` · ${id}` : ''}
    </Button>)}
  </div>;
}

function useDeliveryDetails(chainId: string, directories: { id: string; label: string }[], taskId?: string) {
  const [selection, setSelection] = useState('');
  const directoryId = directories.length === 1 ? directories[0].id
    : directories.some(({ id }) => id === selection) ? selection : '';
  const args: DeliveryDetailsRequest = { chainId, directoryId, taskId };
  const query = useFetchDeliveryDetailsQuery(args, { skip: !directoryId || !chainId });
  return { data: query.currentData, loading: query.isFetching, setSelection, directoryId };
}

function useTaskDeviceDetails(chainId: string, task?: DeliveryTask, configuredDirectories?: ReadonlySet<string>) {
  const refs = task?.refs || [];
  const dirs = new Map<string, string>();
  const historicalRefs = new Set<string>();
  for (const ref of refs) {
    const configured = configuredDirectories ? configuredDirectories.has(ref.directory_id || '') : Boolean(ref.destination_ref);
    if (!configured) historicalRefs.add(refIdentity(ref));
    else if (ref.directory_id && !ref.offline && ref.provider === 'git') dirs.set(ref.directory_id, ref.device || ref.directory_id);
  }
  const directories = [...dirs].map(([id, label]) => ({ id, label }));
  return { refs, directories, historicalRefs, ...useDeliveryDetails(chainId, directories, task?.task_id) };
}

function TaskDevices({ details }: { details: ReturnType<typeof useTaskDeviceDetails> }) {
  const { refs, directories, historicalRefs, data, loading, setSelection, directoryId } = details;
  return <>
    <DirectoryOptions directories={directories} directoryId={directoryId} onSelect={setSelection} />
    {loading && <p role="status" className="px-3 py-1 text-caption text-muted">Loading device observations…</p>}
    {data?.status === 'unavailable' && <p role="status" className="px-3 py-1 text-caption text-muted">{unavailableLabel(data)}</p>}
    <DeviceTable refs={refs} historicalRefs={historicalRefs} directoryId={directoryId} diagnostics={data?.status === 'ok' ? data.refs : undefined}
      unavailable={data?.status === 'unavailable' ? data : undefined} />
  </>;
}

function actionObservations(details: ReturnType<typeof useTaskDeviceDetails>) {
  return {
    refs: details.refs.filter((ref) => !details.historicalRefs.has(refIdentity(ref))),
    diagnostics: details.data?.status === 'ok' ? details.data.refs : undefined,
    directoryId: details.directoryId,
  };
}

function unavailableLabel(data: Extract<DeliveryDetails, { status: 'unavailable' }>) {
  switch (data.unavailable_reason) {
    case 'bridge_offline': return 'Bridge offline';
    case 'not_cached': return 'No cached device observations';
    case 'unsupported_vcs': return 'Unsupported repository';
    default: return 'Device details unavailable';
  }
}

type OrphanProps = { chainId: string; directories: DeliveryDirectory[]; deviceLabels: ReadonlyMap<string, string> };
function OrphanWorktrees({ chainId, directories, deviceLabels }: OrphanProps) {
  const [open, setOpen] = useState(false);
  return <details className="delivery-row" onToggle={(e) => setOpen(e.currentTarget.open)}>
    <summary>Orphan worktrees</summary>
    {open && <OrphanDetails chainId={chainId} directories={directories} deviceLabels={deviceLabels} />}
  </details>;
}

function OrphanDetails({ chainId, directories, deviceLabels }: OrphanProps) {
  const options = directories.map((dir) => ({ id: dir.directory_id, label: dir.destination_ref }));
  const { data, loading, setSelection, directoryId } = useDeliveryDetails(chainId, options);
  return <div className="grid gap-1 px-3 py-2 text-caption text-muted">
    <p>Work beyond the destination with no registered ticket.</p>
    <DirectoryOptions directories={options} directoryId={directoryId} onSelect={setSelection} />
    {loading ? <p role="status">Loading orphan worktrees…</p> : data?.status === 'unavailable' ?
      <p>{unavailableLabel(data)}{data.as_of && <> · as of <DeliveryTime value={data.as_of} /></>}</p>
      : data && (data.orphans?.length ? <ul className="grid gap-1">
        {data.orphans.map((orphan) => <li key={JSON.stringify([orphan.clone_id, orphan.kind, orphan.name, orphan.path])} className="flex flex-wrap gap-1.5">
          <DeliveryStatus status="not_landed" label={orphan.kind === 'worktree' ? 'Orphan worktree' : 'Orphan branch'} />
          <span>{deviceLabels.get(orphan.bridge_id) || orphan.bridge_id}</span>
          <code title={orphan.path || undefined}>{orphan.name} · {orphan.head_sha.slice(0, 8)}</code>
          <span>{orphan.ahead ?? '—'} ahead · No linked ticket</span>
          <DeliveryTime value={orphan.as_of} />
        </li>)}
      </ul> : <p>No orphan worktrees reported.</p>)}
  </div>;
}

function CenterState({ title, children }: { title: string; children?: React.ReactNode }) {
  return <div className="delivery-panel grid justify-items-center gap-1.5 px-4 py-6 text-center">
    <Text as="h3" role="title">{title}</Text>
    {children}
  </div>;
}
function LoadingDelivery() {
  return <CenterState title="Loading delivery…">
    <div role="status" aria-label="Loading delivery" className="my-1 grid w-full max-w-64 gap-1.5">
      {[0, 1, 2].map((i) => <span key={i} className="h-2 rounded-pill bg-neutral-soft motion-safe:animate-pulse" />)}
    </div>
  </CenterState>;
}

function refsAcrossPages(rows: DeliveryTask[]) {
  const tasks = new Map<string, DeliveryTask>();
  for (const row of rows) {
    const previous = tasks.get(row.task_id);
    if (!previous) {
      tasks.set(row.task_id, row);
      continue;
    }
    const refs = new Map((previous.refs || []).map((ref) => [`${ref.clone_id}:${ref.branch}`, ref]));
    for (const ref of row.refs || []) refs.set(`${ref.clone_id}:${ref.branch}`, ref);
    tasks.set(row.task_id, { ...row, refs: [...refs.values()] });
  }
  return [...tasks.values()];
}

function ChainDeliveryRow({ chainId, task, keyLabel, configuredDirectories }: {
  chainId: string;
  task: DeliveryTask;
  keyLabel?: string;
  configuredDirectories: ReadonlySet<string>;
}) {
  const [open, setOpen] = useState(false);
  const details = useTaskDeviceDetails(chainId, open ? task : undefined, configuredDirectories);
  return <details className="delivery-row" data-offline-record={task.refs?.some((ref) => ref.offline) || undefined}
    onToggle={(e) => setOpen(e.currentTarget.open)}>
    <summary><span className="delivery-line">
      <span className="min-w-0 break-words">{keyLabel && <code className="mr-1 text-caption font-normal text-muted">{keyLabel}</code>}
        <VaultText value={task.title} fallback="Untitled ticket" /></span>
      <DeliveryStatus status={task.bucket || 'no_work'} />
    </span></summary>
    {open && <>
      <div className="flex justify-end px-3 pb-2"><TicketGitActions chainId={chainId} taskId={task.task_id}
        {...actionObservations(details)}
        title={task.title} /></div>
      <TaskDevices details={details} />
    </>}
  </details>;
}

export function ChainDeliveryView({ chainId, keys, bridges }: {
  chainId: string;
  keys: Map<string, string>;
  bridges?: TaskNameSources['bridges'];
}) {
  const query = useFetchChainDeliveryQuery({ chainId });
  const [getNext, nextRequest] = useLazyFetchChainDeliveryQuery();
  const [pages, setPages] = useState<ChainDelivery[]>([]);
  const ticketsPanel = useRef<HTMLDivElement>(null);
  const data = query.currentData;
  const cursor = (pages.at(-1) || data)?.next_cursor;
  const rows = refsAcrossPages([...(data?.items || []), ...pages.flatMap((p) => p.items || [])]);
  const refs = rows.flatMap((row) => row.refs || []);
  const offlineRefs = refs.filter((ref) => ref.offline);
  const offlineDevices = [...new Set(offlineRefs.map((ref) => ref.device || ref.bridge_id))].filter(Boolean);
  const lastOfflineReport = offlineRefs.map((ref) => ref.reported_at).sort().at(-1);
  const unsupportedRefs = refs.filter((ref) => ref.provider === 'jj');
  const unsupportedDevices = [...new Set(unsupportedRefs.map((ref) => ref.device || ref.bridge_id))].filter(Boolean);
  const directories = data?.directories || [];
  const destinations = directories.filter((dir) => dir.destination_ref);
  const configuredDirectories = new Set(destinations.map((dir) => dir.directory_id));
  const hasMissingDestination = !destinations.length || destinations.length < directories.length;
  // Reuse bridge names the chain already fetched, including chains without tickets.
  const deviceLabels = new Map(refs.filter((ref) => ref.device).map((ref) => [ref.bridge_id, ref.device]));
  for (const bridge of bridges || []) {
    const id = bridge.bridge_id || bridge.bridgeId || bridge.id;
    const label = bridge.label || bridge.name || bridge.machine_hostname;
    if (id && label) deviceLabels.set(id, label);
  }
  const retry = () => {
    setPages([]);
    void query.refetch();
  };
  const openSavedReport = () => {
    const row = ticketsPanel.current?.querySelector<HTMLDetailsElement>('details[data-offline-record]');
    if (!row) return;
    row.open = true;
    row.querySelector('summary')?.focus();
    row.scrollIntoView?.({ block: 'nearest' });
  };

  return <section aria-label="Delivery" className="grid min-w-0 gap-2.5 p-4">
    <header className="flex items-start justify-between gap-2">
      <div><Text as="h2" role="heading">Delivery</Text>
        <Text as="p" role="caption" tone="muted">Expand a ticket for device details.</Text></div>
      <div data-delivery-actions-slot className="ml-auto" />
    </header>
    {!data ? query.isError
      ? <CenterState title="Could not load delivery"><Button size="sm" variant="secondary" onClick={retry}>Retry</Button></CenterState>
      : <LoadingDelivery />
      : <>
        {hasMissingDestination && <CenterState title="No destination set">
          <Text role="caption" tone="muted">{destinations.length
            ? 'Some directories have no destination. Their saved reports are historical.'
            : 'Set a destination ref for this chain to track where work lands.'}</Text>
        </CenterState>}
        {unsupportedRefs.length > 0 && unsupportedRefs.length === refs.length && <CenterState title="Unsupported repository">
          <DeliveryStatus status="unknown" />
          <Text role="caption" tone="muted">Delivery tracking is unavailable for jj repositories{unsupportedDevices.length > 0 && ` on ${unsupportedDevices.join(', ')}`}. Saved ticket reports remain available below.</Text>
        </CenterState>}
        {offlineRefs.length > 0 && offlineRefs.length === refs.length && <CenterState title="Bridge offline">
          <DeliveryStatus status="unknown" />
          <Text role="caption" tone="muted">Unavailable{offlineDevices.length > 0 && ` on ${offlineDevices.join(', ')}`}
            {lastOfflineReport && <> · Latest saved report <DeliveryTime value={lastOfflineReport} /></>}</Text>
          <div className="flex gap-1.5"><Button size="sm" variant="secondary"
            disabled={query.isFetching || nextRequest.isFetching} onClick={retry}>Retry</Button>
            <Button size="sm" variant="secondary" onClick={openSavedReport}>View saved report</Button></div>
        </CenterState>}
        {!rows.length && destinations.length > 0 && <CenterState title="No delivery data">
          <Text role="caption" tone="muted">No tickets have been reported.</Text>
        </CenterState>}
        {(rows.length > 0 || destinations.length > 0) && <div ref={ticketsPanel} className="delivery-panel">
          {rows.map((task) => <ChainDeliveryRow key={task.task_id} chainId={chainId} task={task}
            keyLabel={keyFor(keys, task.task_id)} configuredDirectories={configuredDirectories} />)}
          {destinations.length > 0 && <OrphanWorktrees chainId={chainId} directories={destinations} deviceLabels={deviceLabels} />}
        </div>}
        {cursor && <div className="flex flex-wrap items-center gap-2">
          <Button size="sm" variant="secondary" disabled={nextRequest.isFetching || query.isFetching} onClick={() => {
            void getNext({ chainId, cursor }).unwrap().then((next) => setPages((cur) => [...cur, next]), () => {});
          }}>{nextRequest.isError ? 'Retry next page' : 'More tickets'}</Button>
          {nextRequest.isError && <Text role="caption" tone="danger">Could not load the next page.</Text>}
        </div>}
      </>}
  </section>;
}

function TicketDeliveryBody({ task, details, data, cursor, more, nextRequest, onOpenTicket }: {
  task: DeliveryTask;
  details: ReturnType<typeof useTaskDeviceDetails>;
  data: TaskDelivery;
  cursor?: string;
  more: (cursor: string) => void;
  nextRequest: { isFetching: boolean; isError: boolean };
  onOpenTicket: (id: string) => void;
}) {
  const refs = task.refs || [];
  const integration = refs.find((ref) => !ref.offline && ref.destination_ref && ref.bucket === 'needs_integration');
  const link = task.integration_task_id || task.integration_source_task_id;
  const destinations = [...new Set(refs.map((ref) => ref.destination_ref).filter(Boolean))];
  return <div className="grid min-w-0 gap-2">
    {destinations.length > 0 && <p className="px-3 text-caption text-muted">Destination <code>{destinations.join(', ')}</code></p>}
    {refs.some((ref) => !ref.destination_ref) && <aside className="mx-3 grid gap-1 rounded-sm border border-subtle p-2">
      <Text as="h3" role="title">No destination set</Text>
      <Text role="caption" tone="muted">
        {destinations.length > 0
          ? 'Some work refs have no configured destination. Their saved reports are historical.'
          : 'Set a destination ref to track where this work lands. The saved report below is historical.'}
      </Text>
    </aside>}
    {integration && <aside className="mx-3 grid gap-1 rounded-sm border-l-2 border-warning bg-warning-soft p-2">
      <Text as="h3" role="title">Integration needed{integration.cause && causes[integration.cause] ? ` · ${causes[integration.cause]}` : ''}</Text>
      <Text role="caption" tone="muted"><code>{integration.branch}</code>{integration.destination_ref && <> into <code>{integration.destination_ref}</code></>}</Text>
    </aside>}
    {link && <button type="button" className="mx-3 w-fit text-caption text-accent underline"
      data-debug-id="delivery-linked-ticket" onClick={() => onOpenTicket(link)}>
      {task.integration_task_id ? 'Open linked integration ticket' : 'Open original ticket'}
    </button>}
    <TaskDevices details={details} />
    {cursor && <Button className="mx-3 mb-2 w-fit" size="sm" variant="secondary" disabled={nextRequest.isFetching} onClick={() => {
      more(cursor);
    }}>{nextRequest.isError ? 'Retry next page' : 'More work refs'}</Button>}
    {Boolean(data.checkpoints?.length) && <details className="mx-3 pb-3">
      <summary>Checkpoints</summary>
      <ol className="grid gap-1">
        {data.checkpoints?.map((point, i) => <li className="flex flex-wrap items-center gap-1.5 text-caption text-muted"
          key={`${point.clone_id}:${point.branch}:${point.stage}:${point.recorded_at}:${i}`}>
          <DeliveryStatus status={point.bucket} /><span>{point.stage.replaceAll('_', ' ')} · {point.device}</span>
          <code title={point.head_sha}>{point.branch} · {point.head_sha.slice(0, 8)}</code><DeliveryTime value={point.recorded_at} />
        </li>)}
      </ol>
    </details>}
  </div>;
}

export function TicketDeliverySection({ chainId, taskId, bucket, title = '', onOpenTicket }: {
  chainId: string;
  taskId: string;
  bucket?: DeliveryBucket;
  title?: string;
  onOpenTicket: (id: string) => void;
}) {
  const [open, setOpen] = useState(false);
  const query = useFetchTaskDeliveryQuery({ taskId }, { skip: !open });
  const [getNext, nextRequest] = useLazyFetchTaskDeliveryQuery();
  const [pages, setPages] = useState<TaskDelivery[]>([]);
  const data = query.currentData;
  const [task] = data ? refsAcrossPages([data.task, ...pages.map((page) => page.task)]) : [];
  const cursor = (pages.at(-1) || data)?.next_cursor;
  const details = useTaskDeviceDetails(chainId, open ? task : undefined);
  const more = (cursor: string) => {
    void getNext({ taskId, cursor }).unwrap().then((next) => setPages((cur) => [...cur, next]), () => {});
  };
  return <details className="delivery-panel delivery-row" aria-label="Ticket delivery" onToggle={(e) => setOpen(e.currentTarget.open)}>
    <summary><span className="delivery-line"><span>Delivery</span>
      <span className="ml-auto inline-flex items-center gap-1.5"><DeliveryStatus status={bucket || 'no_work'} />
        <TicketGitActions chainId={chainId} taskId={taskId} {...actionObservations(details)}
          partial={Boolean(cursor)} title={title} /></span>
    </span></summary>
    {open && (data && task ? <TicketDeliveryBody task={task} data={data} details={details} cursor={cursor}
      more={more} nextRequest={nextRequest} onOpenTicket={onOpenTicket} /> : query.isError
      ? <div className="flex items-center gap-2 px-3 pb-3"><Text role="caption" tone="danger">Could not load delivery.</Text>
          <Button size="sm" variant="secondary" onClick={() => void query.refetch()}>Retry</Button></div>
      : <LoadingDelivery />)}
  </details>;
}
