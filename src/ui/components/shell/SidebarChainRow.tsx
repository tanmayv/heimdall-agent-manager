import { useEffect, useState } from 'react';
import { Icon } from '@ui';
import { fetchChainSidebarAgents, type ChainIndicators, type ChainSidebarAgent } from '../../api/endpoints/chainIndicators';
import { buildRouteHash } from '../../utils/appLocation';
import { navigateToHash } from '../../utils/conversationUrl';
import { VaultText } from '../vault/VaultText';
import {
  canExpand, chainVerdict, isStale, rightSlot, rowDescription, shortAge, VERDICT_META, WARNING_FILL, type RowHidden,
} from './sidebarChainModel';

export interface SidebarChainRowProps {
  chainId: string;
  title: string;
  href: string;
  updatedAt: string;
  indicators?: ChainIndicators;
  current: boolean;
  currentPath: string;
  hidden: RowHidden;
  now: number;
  expanded: boolean;
  onToggle: (open: boolean) => void;
  onOpen: (event: React.MouseEvent<HTMLAnchorElement>) => void;
  onNavigate?: () => void;
}

/** One compact chain row: glyph, title, a work-to-land mark and one right slot.
 * The glyph expands the chain's agents. */
export function SidebarChainRow(props: SidebarChainRowProps) {
  const { chainId, title, href, updatedAt, indicators: ind, current, hidden, now, expanded, onToggle } = props;
  const verdict = chainVerdict(ind);
  const meta = VERDICT_META[verdict];
  const stale = isStale(ind?.lastActivityAt || updatedAt, now);
  const slot = rightSlot(ind, updatedAt, now);
  const land = !hidden.landMark && (ind?.toLand ?? 0) > 0;
  const expandable = canExpand(ind);
  const unreadAnywhere = Boolean(ind && (ind.unread > 0 || ind.unreadOther > 0));
  const descriptionId = `sidebar-chain-desc-${chainId}`;
  const onKeyDown = (event: React.KeyboardEvent<HTMLAnchorElement>) => {
    if (!expandable) return;
    if (event.key === 'ArrowRight' && !expanded) { event.preventDefault(); onToggle(true); }
    if (event.key === 'ArrowLeft' && expanded) { event.preventDefault(); onToggle(false); }
  };
  const glyph = <Icon name={meta.icon} size="sm" className={meta.tone} />;
  return (
    <li data-chain-row={chainId}>
      <div className={`grid grid-cols-[1rem_minmax(0,1fr)] items-center gap-x-2 rounded-lg px-1.5 hover:bg-neutral-soft [&:has(>a:focus-visible)]:ring-2 [&:has(>a:focus-visible)]:ring-inset [&:has(>a:focus-visible)]:ring-accent ${current ? 'bg-neutral-soft' : ''}`}>
        {expandable ? (
          <button type="button" data-debug-id={'sidebar-chain-expand-' + chainId}
            aria-expanded={expanded} aria-label={`${expanded ? 'Hide' : 'Show'} agents of this chain`}
            title={meta.label} onClick={() => onToggle(!expanded)}
            className="-mx-3.5 grid h-11 w-11 place-items-center rounded focus-visible:outline focus-visible:outline-2 focus-visible:outline-accent md:mx-0 md:h-4 md:w-4">
            {glyph}
          </button>
        ) : (
          <span className="grid h-4 w-4 place-items-center" title={meta.label} aria-hidden="true">{glyph}</span>
        )}
        <a href={href} onClick={props.onOpen} onKeyDown={onKeyDown}
          data-debug-id={'sidebar-chain-row-' + chainId} data-verdict={verdict}
          aria-current={current ? 'page' : undefined} aria-describedby={descriptionId}
          title="Open coordinator conversation"
          className="flex min-h-11 min-w-0 flex-col justify-center py-1.5 md:min-h-0 md:py-[5px] focus-visible:outline-none">
          <span className="flex min-w-0 items-center gap-2">
            <span data-debug-id={'sidebar-chain-title-' + chainId}
              className={`min-w-0 flex-1 truncate text-[13px] leading-[18px] ${unreadAnywhere ? 'font-semibold text-primary' : stale && verdict !== 'needs_you' ? 'text-muted' : 'text-primary'}`}>
              <VaultText value={title} fallback={chainId} />
            </span>
            {land ? <span data-debug-id={'sidebar-chain-land-' + chainId} title="Work to land" className={`h-1.5 w-1.5 shrink-0 rotate-45 rounded-[1px] ${WARNING_FILL}`} /> : null}
            <RightSlot slot={slot} chainId={chainId} />
          </span>
          <span id={descriptionId} className="sr-only">{rowDescription(ind, verdict)}</span>
        </a>
      </div>
      {expanded ? <ChainAgents chainId={chainId} indicators={ind} currentPath={props.currentPath} now={now} onNavigate={props.onNavigate} /> : null}
    </li>
  );
}

function RightSlot({ slot, chainId }: { slot: ReturnType<typeof rightSlot>; chainId: string }) {
  if (slot.kind === 'unread') {
    return <span data-debug-id={'sidebar-chain-unread-' + chainId}
      className="inline-flex h-4 min-w-4 shrink-0 items-center justify-center rounded-full bg-accent px-1 text-[11px] font-medium leading-none text-accent-fg tabular-nums">
      {slot.count > 99 ? '99+' : slot.count}
    </span>;
  }
  if (slot.kind === 'unread_inside') {
    return <span data-debug-id={'sidebar-chain-unread-inside-' + chainId} className="h-1.5 w-1.5 shrink-0 rounded-full bg-accent" />;
  }
  return <span className="shrink-0 text-[11px] tabular-nums text-muted">{slot.text}</span>;
}

type AgentsState = { status: 'loading' } | { status: 'error' } | { status: 'ready'; agents: ChainSidebarAgent[] };

/** The chain's other agents: running or unread ones shown, quiet stopped ones folded. */
function ChainAgents({ chainId, indicators, currentPath, now, onNavigate }: {
  chainId: string; indicators?: ChainIndicators; currentPath: string; now: number; onNavigate?: () => void;
}) {
  const [state, setState] = useState<AgentsState>({ status: 'loading' });
  const [showQuiet, setShowQuiet] = useState(false);
  const [retry, setRetry] = useState(0);
  // Refetch when the row's facts change (an agent started, a message arrived).
  const key = indicators ? [indicators.agentsRunning, indicators.agentsStopped, indicators.unreadOther, indicators.lastActivityAt].join(':') : '';
  useEffect(() => {
    const controller = new AbortController();
    void fetchChainSidebarAgents(chainId, controller.signal)
      .then(agents => { if (!controller.signal.aborted) setState({ status: 'ready', agents }); })
      .catch(() => { if (!controller.signal.aborted) setState({ status: 'error' }); });
    return () => controller.abort();
  }, [chainId, key, retry]);
  if (state.status === 'loading') return <p role="status" className="py-1 pl-8 text-[11px] text-muted">Loading agents…</p>;
  if (state.status === 'error') {
    return <p role="status" className="flex items-center gap-2 py-1 pl-8 text-[11px] text-muted">
      Could not load agents.
      <button type="button" data-debug-id={'sidebar-chain-agents-retry-' + chainId} onClick={() => setRetry(n => n + 1)} className="text-accent">Retry</button>
    </p>;
  }
  const others = state.agents.filter(a => !a.coordinator);
  const shown = others.filter(a => a.running || a.unread > 0);
  const quiet = others.filter(a => !a.running && a.unread === 0);
  if (!others.length) return <p className="py-1 pl-8 text-[11px] text-muted">No other agents.</p>;
  return (
    <ul aria-label="Agents" data-debug-id={'sidebar-chain-agent-list-' + chainId} className="pb-1">
      {shown.map(agent => <AgentRow key={agent.agentInstanceId} agent={agent} chainId={chainId} currentPath={currentPath} now={now} onNavigate={onNavigate} />)}
      {quiet.length && !showQuiet ? (
        <li>
          <button type="button" data-debug-id={'sidebar-chain-quiet-agents-' + chainId} onClick={() => setShowQuiet(true)}
            className="flex min-h-11 w-full items-center rounded-lg pl-8 text-left text-[11px] text-muted hover:bg-neutral-soft md:min-h-0 md:py-1">
            {quiet.length} stopped agent{quiet.length === 1 ? '' : 's'}
          </button>
        </li>
      ) : null}
      {showQuiet ? quiet.map(agent => <AgentRow key={agent.agentInstanceId} agent={agent} chainId={chainId} currentPath={currentPath} now={now} onNavigate={onNavigate} />) : null}
    </ul>
  );
}

function AgentRow({ agent, chainId, currentPath, now, onNavigate }: {
  agent: ChainSidebarAgent; chainId: string; currentPath: string; now: number; onNavigate?: () => void;
}) {
  const route = '/conversations/' + encodeURIComponent(agent.agentInstanceId);
  const current = currentPath === route;
  const name = agent.displayName || agent.role || agent.agentId || 'Agent';
  const open = (event: React.MouseEvent<HTMLAnchorElement>) => {
    if (event.button !== 0 || event.metaKey || event.ctrlKey || event.shiftKey || event.altKey) return;
    event.preventDefault();
    navigateToHash(buildRouteHash(route, ''));
    onNavigate?.();
  };
  return (
    <li>
      <a href={buildRouteHash(route, '')} onClick={open}
        data-debug-id={`sidebar-chain-agent-${chainId}-${agent.agentInstanceId}`}
        aria-current={current ? 'page' : undefined}
        title={agent.running ? "Running" : "Stopped"}
        className={`grid min-h-11 grid-cols-[1rem_minmax(0,1fr)_auto] items-center gap-x-2 rounded-lg pl-[22px] pr-1.5 text-[12px] hover:bg-neutral-soft focus-visible:outline focus-visible:outline-2 focus-visible:-outline-offset-2 focus-visible:outline-accent md:min-h-0 md:py-1 ${current ? 'bg-neutral-soft' : ''}`}>
        <span className="grid place-items-center" aria-hidden="true">
          <span className={`h-[5px] w-[5px] rounded-full ${agent.running ? 'bg-accent' : 'border border-muted'}`} />
        </span>
        <span className="min-w-0 truncate">
          <span className={agent.unread ? 'font-semibold text-primary' : 'text-muted'}><VaultText value={name} fallback={agent.agentInstanceId} /></span>
          {agent.currentTaskTitle ? <span className="text-muted"> · <VaultText value={agent.currentTaskTitle} fallback="" /></span> : null}
          <span className="sr-only">{agent.running ? ', running' : ', stopped'}</span>
        </span>
        {agent.unread ? (
          <span className="inline-flex h-4 min-w-4 items-center justify-center rounded-full bg-accent px-1 text-[11px] font-medium leading-none text-accent-fg tabular-nums"
            aria-label={`${agent.unread} unread`}>{agent.unread > 99 ? '99+' : agent.unread}</span>
        ) : <span className="text-[11px] tabular-nums text-muted">{shortAge(agent.lastActivityAt, now)}</span>}
      </a>
    </li>
  );
}
