import { useEffect, useId, useMemo, useRef, useState } from 'react';
import { Button, Drawer, Icon, IconButton, type IconName } from '@ui';
import { useLazyListArtifactsQuery, useListArtifactsQuery } from '../../api/endpoints/artifacts';
import { useListChainPrsQuery } from '../../api/endpoints/delivery';
import { useFetchTaskSummariesQuery } from '../../api/endpoints/tasks';
import type { TaskWire } from '../../api/taskWire';
import type { AuxContent } from '../../store/auxTabId';
import { buildRouteHash } from '../../utils/appLocation';
import { VaultText } from '../vault/VaultText';
import { maskVaultArmored } from '../../utils/vaultContent';
import { openInAttentionTray } from '../chat/ChainSidePanel';
import { boardGroupFor, keyFor, ticketKeys, ticketTabTitle, type BoardGroupKey } from '../tasks/ticketModel';
import { useTicketClock } from '../tasks/useTicketClock';
import type { useChainGroups } from './useChainGroups';
import {
  groupProjectChains, projectChainGlyph, projectChainLine, projectChainMeta,
  type ProjectChainGroupId, type ProjectChainRow,
} from './projectChains';

/** Resolved chains shown before "Show N more". */
export const RESOLVED_LIMIT = 5;
/** The project's newest artifacts on top; a chain's own are read when it is opened. */
export const ARTIFACT_STRIP = 12;
const CHAIN_ARTIFACT_LIMIT = 50;

export type ProjectChains = ReturnType<typeof useChainGroups>;

export interface ProjectChainsPanelProps {
  projectId: string;
  /** The project's own chain: its conversation is this chat, so it is not listed. */
  homeChainId: string;
  data: ProjectChains;
  isMobile?: boolean;
  open: boolean;
  onOpenChange: (open: boolean) => void;
  onOpenTab: (content: AuxContent, title?: string) => void;
  /** The chain the chat is filtered to, if any. */
  filterChainId: string;
  onFilter: (chainId: string) => void;
  /** Open one chain here (a chain line in the chat was tapped). */
  focus: { chainId: string; nonce: number } | null;
}

/** A project's chains beside its coordinator's chat, grouped by what they need. */
export function ProjectChainsPanel(props: ProjectChainsPanelProps) {
  const { isMobile = false, open, onOpenChange } = props;
  if (isMobile) {
    return (
      <Drawer open={open} onOpenChange={onOpenChange} side="bottom" variant="sheet" title="Chains">
        <Drawer.Body>
          {open ? <PanelBody {...props}
            onOpenTab={(content, title) => { onOpenChange(false); props.onOpenTab(content, title); }}
            onFilter={id => { onOpenChange(false); props.onFilter(id); }} /> : null}
        </Drawer.Body>
      </Drawer>
    );
  }
  if (!open) return null;
  return (
    <aside aria-label="Chains" data-debug-id="project-chains-panel"
      className="m-3 ml-0 flex max-h-[calc(100%-1.5rem)] w-[340px] shrink-0 flex-col self-start overflow-hidden rounded-[var(--radius-lg)] border border-subtle bg-surface">
      <div className="flex items-center justify-between gap-2 px-4 pb-1 pt-3">
        <h2 className="font-[family-name:var(--font-display)] text-[20px] font-medium leading-7 text-primary">Chains</h2>
        <IconButton icon="close" label="Hide chains" size="sm" variant="ghost" onClick={() => onOpenChange(false)} data-debug-id="project-chains-close" />
      </div>
      <div className="min-h-0 overflow-y-auto px-4 pb-4"><PanelBody {...props} /></div>
    </aside>
  );
}

const artifactId = (a: any) => String(a?.artifact_id || a?.artifactId || '');
const artifactName = (a: any) => maskVaultArmored(String(a?.name || 'Artifact'));

function PanelBody({ projectId, homeChainId, data, isMobile = false, onOpenTab, filterChainId, onFilter, focus }: ProjectChainsPanelProps) {
  const now = useTicketClock();
  const [shut, setShut] = useState<ReadonlySet<string>>(() => new Set(['idle']));
  const [expanded, setExpanded] = useState<ReadonlySet<string>>(() => new Set());
  const [allResolved, setAllResolved] = useState(false);
  const chains = useMemo(() => [...data.chainsById.values()], [data.chainsById]);
  const groups = groupProjectChains(chains, data.indicatorsOf, homeChainId);
  const total = data.groups.reduce((sum, group) => sum + group.total, 0);
  const artifactsQuery = useListArtifactsQuery({ projectId, limit: ARTIFACT_STRIP }, { skip: !projectId });
  const artifacts: any[] = artifactsQuery.data?.artifacts || [];
  const made = chains.reduce((sum, chain) => sum + (data.indicatorsOf(chain)?.artifacts ?? 0), 0);
  useRefetchOnChange(artifactsQuery, data.status === 'ready' ? made : null);
  const openArtifact = (artifact: any) => onOpenTab({ type: 'artifact', artifactId: artifactId(artifact) }, artifactName(artifact));

  const flip = (set: ReadonlySet<string>, id: string) => {
    const next = new Set(set);
    if (next.has(id)) next.delete(id); else next.add(id);
    return next;
  };

  // Opened from the chat: show the chain's group, expand it and bring it into view.
  const body = useRef<HTMLDivElement>(null);
  const focusGroup = focus ? groups.find(g => g.rows.some(row => row.chain.chainId === focus.chainId))?.id : undefined;
  const handled = useRef(0);
  useEffect(() => {
    if (!focus || !focusGroup || handled.current === focus.nonce) return;
    handled.current = focus.nonce;
    setShut(current => current.has(focusGroup) ? flip(current, focusGroup) : current);
    setExpanded(current => current.has(focus.chainId) ? current : flip(current, focus.chainId));
    if (focusGroup === 'resolved') setAllResolved(true);
    const frame = requestAnimationFrame(() => {
      const row = body.current?.querySelector<HTMLElement>(`[data-chain-id="${CSS.escape(focus.chainId)}"]`);
      row?.scrollIntoView?.({ block: 'nearest' });
      row?.querySelector<HTMLElement>('button')?.focus({ preventScroll: true });
    });
    return () => cancelAnimationFrame(frame);
  }, [focus, focusGroup]);

  return (
    <div ref={body} className="flex flex-col gap-1">
      {artifacts.length ? (
        <>
          <GroupHeader id="artifacts" label="Artifacts" open={!shut.has('artifacts')} isMobile={isMobile} onToggle={() => setShut(s => flip(s, 'artifacts'))} />
          {shut.has('artifacts') ? null : (
            <ul aria-label="Artifacts" id="project-chains-artifacts" className="chat-scrollbar -mx-4 mb-2 flex gap-2 overflow-x-auto px-4 pb-2">
              {artifacts.map(artifact => (
                <li key={artifactId(artifact)} className="shrink-0">
                  <button type="button" data-debug-id={`project-chains-artifact-${artifactId(artifact)}`} onClick={() => openArtifact(artifact)}
                    className="flex h-[72px] w-[140px] flex-col justify-between rounded-[var(--radius-lg)] border border-subtle bg-surface-raised p-2.5 text-left hover:border-strong focus-visible:outline-none focus-visible:shadow-focus">
                    <Icon name="file" size={15} className="text-muted" />
                    <span className="w-full truncate text-body-sm text-primary"><VaultText value={artifact?.name} fallback="Artifact" /></span>
                  </button>
                </li>
              ))}
            </ul>
          )}
        </>
      ) : null}
      {groups.map(group => {
        const open = !shut.has(group.id);
        const capped = group.id === 'resolved' && !allResolved && group.rows.length > RESOLVED_LIMIT;
        const rows = capped ? group.rows.slice(0, RESOLVED_LIMIT) : group.rows;
        return (
          <section key={group.id} aria-label={group.label} data-debug-id={`project-chains-group-${group.id}`} className="flex flex-col pb-1">
            <GroupHeader id={group.id} label={`${group.label} ${group.rows.length}`} open={open} isMobile={isMobile} onToggle={() => setShut(s => flip(s, group.id))} />
            {open ? (
              <ul id={`project-chains-${group.id}`}>
                {rows.map(row => (
                  <ChainRow key={row.chain.chainId} row={row} group={group.id} now={now} isMobile={isMobile}
                    expanded={expanded.has(row.chain.chainId)} onToggle={() => setExpanded(s => flip(s, row.chain.chainId))}
                    filtered={filterChainId === row.chain.chainId}
                    onFilter={() => onFilter(filterChainId === row.chain.chainId ? '' : row.chain.chainId)}
                    onOpenTab={onOpenTab} onOpenArtifact={openArtifact} />
                ))}
              </ul>
            ) : null}
            {open && capped ? (
              <button type="button" data-debug-id="project-chains-more-resolved" onClick={() => setAllResolved(true)}
                className={`self-start rounded-[var(--radius-md)] text-body-sm text-muted hover:text-primary ${isMobile ? 'min-h-11' : 'min-h-8'}`}>
                Show {group.rows.length - RESOLVED_LIMIT} more
              </button>
            ) : null}
          </section>
        );
      })}
      {data.status === 'loading' ? <p role="status" className="py-2 text-body-sm text-muted">Loading chains…</p> : null}
      {data.status === 'error' ? (
        <p role="status" className="flex items-center gap-2 py-2 text-body-sm text-muted">Could not load the chains.
          <Button size="sm" variant="ghost" data-debug-id="project-chains-retry" onClick={data.reload}>Retry</Button>
        </p>
      ) : null}
      {data.status === 'ready' && !groups.length ? (
        <p data-debug-id="project-chains-empty" className="py-2 text-body-sm text-muted">No chains yet. Tell the coordinator what you want and it opens one for it.</p>
      ) : null}
      {total > chains.length ? <p className="py-1 text-caption text-muted">Showing the {chains.length} most recent of {total} chains.</p> : null}
    </div>
  );
}

/** Counts arrive with the chains' live facts: when one changes, the list it counts is stale. */
function useRefetchOnChange(query: { isUninitialized: boolean; refetch: () => unknown }, count: number | null) {
  const before = useRef(count);
  const { isUninitialized, refetch } = query;
  useEffect(() => {
    if (count === null || before.current === count) return;
    const first = before.current === null;
    before.current = count;
    if (!first && !isUninitialized) void refetch();
  }, [count, isUninitialized, refetch]);
}

function GroupHeader({ id, label, open, isMobile, onToggle }: { id: string; label: string; open: boolean; isMobile: boolean; onToggle: () => void }) {
  return (
    <button type="button" aria-expanded={open} aria-controls={`project-chains-${id}`} data-debug-id={`project-chains-toggle-${id}`} onClick={onToggle}
      className={`flex items-center gap-1.5 self-start rounded-[var(--radius-md)] pr-2 text-overline uppercase text-faint hover:text-primary focus-visible:outline-none focus-visible:shadow-focus ${isMobile ? 'min-h-11' : 'min-h-8'}`}>
      {label}
      <Icon name={open ? 'chevron-down' : 'chevron-right'} size={12} />
    </button>
  );
}

const TICKET_STATE: Record<BoardGroupKey, { label: string; tone: string }> = {
  needs_you: { label: 'Needs you', tone: 'text-danger' },
  in_progress: { label: 'Working', tone: 'text-info' },
  in_review: { label: 'In review', tone: 'text-review' },
  up_next: { label: 'Up next', tone: 'text-muted' },
  held: { label: 'On hold', tone: 'text-muted' },
  finished: { label: 'Done', tone: 'text-success' },
};

function ChainRow({ row, group, now, isMobile, expanded, onToggle, filtered, onFilter, onOpenTab, onOpenArtifact }: {
  row: ProjectChainRow; group: ProjectChainGroupId; now: number; isMobile: boolean;
  expanded: boolean; onToggle: () => void; filtered: boolean; onFilter: () => void;
  onOpenTab: ProjectChainsPanelProps['onOpenTab']; onOpenArtifact: (artifact: any) => void;
}) {
  const { chain, indicators } = row;
  const id = chain.chainId;
  const bodyId = useId();
  const glyph = projectChainGlyph(chain, indicators);
  const line = projectChainLine(chain, indicators);
  // The counts come with the chain's facts, so a closed row asks for nothing, except the
  // number and link of an open chain's only pull request. Lists load when the row opens.
  const prCount = indicators?.prs ?? 0;
  const artifactCount = indicators?.artifacts ?? 0;
  const prsQuery = useListChainPrsQuery({ chainId: id }, { skip: !prCount || !(expanded || (prCount === 1 && group !== 'resolved')) });
  const prs = prsQuery.data ?? [];
  const onlyPr = prCount === 1 ? prs[0] : undefined;
  const artifactsQuery = useListArtifactsQuery({ chainId: id, limit: CHAIN_ARTIFACT_LIMIT }, { skip: !expanded || artifactCount < 2 });
  const artifacts: any[] = artifactsQuery.data?.artifacts || [];
  useRefetchOnChange(prsQuery, prCount);
  useRefetchOnChange(artifactsQuery, artifactCount);
  const [loadArtifacts] = useLazyListArtifactsQuery();
  const openOnlyArtifact = async () => {
    const found = (await loadArtifacts({ chainId: id, limit: 1 })).data?.artifacts?.[0];
    if (found) onOpenArtifact(found);
  };
  const ticketsQuery = useFetchTaskSummariesQuery({ chainId: id }, { skip: !expanded });
  const tasks = useMemo(() => (ticketsQuery.currentData?.tasks || []) as TaskWire[], [ticketsQuery.currentData?.tasks]);
  const keys = useMemo(() => ticketKeys(tasks), [tasks]);
  const ask = group === 'waiting';
  const openPr = (url: string) => window.open(url, '_blank', 'noopener,noreferrer');
  const outputs: { key: string; icon: IconName; label: string; onClick: () => void }[] = [];
  // Several of a kind are listed in the opened row, so their count shows only while it is closed.
  if (prCount === 1 || (prCount && !expanded)) outputs.push({
    key: 'prs', icon: 'git-pull-request', label: onlyPr ? `PR #${onlyPr.number}` : prCount === 1 ? '1 PR' : `${prCount} PRs`,
    onClick: () => (onlyPr ? openPr(onlyPr.url) : onToggle()),
  });
  if (artifactCount === 1 || (artifactCount && !expanded)) outputs.push({
    key: 'artifacts', icon: 'file', label: artifactCount === 1 ? '1 artifact' : `${artifactCount} artifacts`,
    onClick: () => (artifactCount === 1 ? void openOnlyArtifact() : onToggle()),
  });
  const hangs = outputs.length > 0 || ask;
  const item = `flex w-full items-baseline gap-3 rounded-[var(--radius-sm)] text-left text-body-sm text-primary hover:text-accent focus-visible:outline-none focus-visible:shadow-focus ${isMobile ? 'min-h-11 items-center' : 'py-1.5'}`;
  return (
    <li data-chain-id={id} data-debug-id={`project-chain-${id}`} className="flex gap-3 py-2">
      <span className="flex w-[18px] shrink-0 flex-col items-center" title={glyph.label}>
        <span className="grid h-[22px] place-items-center"><Icon name={glyph.icon} size={16} className={glyph.tone} /></span>
        <span className="sr-only">{glyph.label}</span>
        {/* The quiet curve from a chain down to what it produced. */}
        {hangs ? <span aria-hidden="true" className="mb-3.5 mt-0.5 w-[17px] flex-1 translate-x-[8px] rounded-bl-[8px] border-b-[1.5px] border-l-[1.5px] border-strong" /> : null}
      </span>
      <div className="flex min-w-0 flex-1 flex-col">
        <button type="button" aria-expanded={expanded} aria-controls={bodyId} data-debug-id={`project-chain-toggle-${id}`} onClick={onToggle}
          className={`w-full rounded-[var(--radius-sm)] text-left focus-visible:outline-none focus-visible:shadow-focus ${isMobile ? 'min-h-11' : ''}`}>
          <span className="flex items-baseline gap-2">
            <span className="min-w-0 flex-1 truncate text-title text-primary"><VaultText value={chain.title} fallback={id} /></span>
            <span className="shrink-0 text-label tabular-nums text-muted">{projectChainMeta(chain, indicators, now)}</span>
            {indicators?.unreadOther ? <span role="img" aria-label="Unread messages from its agents" className="h-2 w-2 shrink-0 self-center rounded-full bg-accent" /> : null}
          </span>
          {line ? <span className="block truncate text-body-sm text-muted">{line}</span> : null}
        </button>
        <div id={bodyId} hidden={!expanded}>
          {expanded ? (
            <div className="mt-2 flex flex-col rounded-[var(--radius-md)] bg-surface-raised px-3 py-1.5">
              {ticketsQuery.isLoading ? <p role="status" className="py-1.5 text-body-sm text-muted">Loading tickets…</p> : null}
              {ticketsQuery.isError ? <p role="status" className="py-1.5 text-body-sm text-muted">Could not load the tickets.</p> : null}
              {!tasks.length && ticketsQuery.isSuccess ? <p className="py-1.5 text-body-sm text-muted">No tickets yet.</p> : null}
              {tasks.map(task => {
                const state = String(task.state) === 'cancelled' ? { label: 'Cancelled', tone: 'text-muted' } : TICKET_STATE[boardGroupFor(task)];
                return (
                  <button key={task.task_id} type="button" data-debug-id={`project-chain-ticket-${task.task_id}`} className={item}
                    onClick={() => onOpenTab({ type: 'ticket', chainId: id, taskId: task.task_id }, ticketTabTitle(keyFor(keys, task.task_id), String(task.title || '')))}>
                    <span className="min-w-0 flex-1"><VaultText value={task.title} fallback="Untitled ticket" /></span>
                    <span className={`shrink-0 text-label ${state.tone}`}>{state.label}</span>
                  </button>
                );
              })}
              {prs.length > 1 ? prs.map(pr => (
                <button key={pr.pr_id} type="button" data-debug-id={`project-chain-pr-${pr.pr_id}`} className={item} onClick={() => openPr(pr.url)}>
                  <span className="min-w-0 flex-1 truncate">PR #{pr.number} {pr.title}</span><span className="shrink-0 text-label text-muted">{pr.state}</span>
                </button>
              )) : null}
              {artifacts.length > 1 ? artifacts.map(artifact => (
                <button key={artifactId(artifact)} type="button" data-debug-id={`project-chain-artifact-${artifactId(artifact)}`} className={item} onClick={() => onOpenArtifact(artifact)}>
                  <span className="min-w-0 flex-1 truncate"><VaultText value={artifact?.name} fallback="Artifact" /></span><span className="shrink-0 text-label text-muted">Artifact</span>
                </button>
              )) : null}
              <div className="flex flex-wrap items-center gap-x-4">
                <button type="button" aria-pressed={filtered} data-debug-id={`project-chain-filter-${id}`} onClick={onFilter}
                  className={`rounded-[var(--radius-sm)] text-body-sm text-accent hover:underline focus-visible:outline-none focus-visible:shadow-focus ${isMobile ? 'min-h-11' : 'min-h-8'}`}>
                  {filtered ? 'Show the whole chat' : 'Show only this in chat'}
                </button>
                <a href={buildRouteHash(`/chains/${encodeURIComponent(id)}`, '')} data-debug-id={`project-chain-open-${id}`}
                  className={`inline-flex items-center rounded-[var(--radius-sm)] text-body-sm text-muted hover:text-primary hover:underline focus-visible:outline-none focus-visible:shadow-focus ${isMobile ? 'min-h-11' : 'min-h-8'}`}>
                  Open chain page
                </a>
              </div>
            </div>
          ) : null}
        </div>
        {hangs ? (
          <div className="mt-2 flex flex-wrap gap-1.5">
            {ask ? <Button size={isMobile ? 'md' : 'sm'} variant="primary" data-debug-id={`project-chain-ask-${id}`} onClick={() => openInAttentionTray(id)}>See what it needs</Button> : null}
            {outputs.map(output => (
              <Button key={output.key} size={isMobile ? 'md' : 'sm'} variant="secondary" leading={<Icon name={output.icon} size={14} className="text-muted" />}
                data-debug-id={`project-chain-${output.key}-${id}`} onClick={output.onClick}>{output.label}</Button>
            ))}
          </div>
        ) : null}
      </div>
    </li>
  );
}
