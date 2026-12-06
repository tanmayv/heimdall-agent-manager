/**
 * Home Agents widget: every running agent as an animated pixel critter (one per
 * provider), with its context reading. A tile opens the agent's view in place;
 * Change opens the Agent settings panel's sections (the same ones the conversation
 * shows) inside the widget. Rules live in agentsWidgetModel.ts.
 */
import { useEffect, useMemo, useRef, useState } from 'react';
import { Button, IconButton, Link, Text } from '@ui';
import { useListAgentInstancesQuery } from '../../api/endpoints/agents';
import { useGetAttentionQuery } from '../../api/endpoints/attention';
import { useListBridgesQuery } from '../../api/endpoints/bridgeSupport';
import { useFetchTaskSummariesQuery } from '../../api/endpoints/tasks';
import { buildRouteHash } from '../../utils/appLocation';
import { navigateTo } from '../shells/shellModel';
import { keyFor, ticketKeys } from '../tasks/ticketModel';
import { VaultText } from '../vault/VaultText';
import { agentRuntimeSections, usePanelNow } from '../agentSettings/AgentRuntimeSections';
import { useAgentRuntimeConfig } from '../agentSettings/useAgentRuntimeConfig';
import { AGENTS_PAGE_SIZE, agentTiles, agentsSummary, spritePixels, type AgentTile, type AttentionRef } from './agentsWidgetModel';
import { HomeSelect } from './HomeSelect';
import { WidgetHeading, WidgetState } from './WidgetShared';

const CONTEXT_FILL: Record<AgentTile['context']['tone'], string> = {
  info: 'var(--color-info)',
  accent: 'var(--color-accent)',
  danger: 'var(--color-warning)',
};

export function AgentAvatar({ tile, size = 40, animate = true }: { tile: Pick<AgentTile, 'sprite' | 'color' | 'state'>; size?: number; animate?: boolean }) {
  const body = useMemo(() => spritePixels(tile.sprite, 'X'), [tile.sprite]);
  const eyes = useMemo(() => spritePixels(tile.sprite, 'O'), [tile.sprite]);
  const motion = !animate ? '' : tile.state === 'working' ? 'home-agent-bob' : tile.state === 'needs' ? 'home-agent-hop' : '';
  return (
    <span className="home-agent-avatar" aria-hidden="true">
      <svg className={motion} width={size} height={size * 0.8} viewBox="0 0 10 8" shapeRendering="crispEdges">
        {body.map((p) => <rect key={`${p.x}-${p.y}`} x={p.x} y={p.y} width="1" height="1" fill={tile.color} />)}
        <g className={animate ? 'home-agent-blink' : undefined}>
          {eyes.map((p) => <rect key={`${p.x}-${p.y}`} x={p.x} y={p.y} width="1" height="1" fill="#141414" />)}
        </g>
      </svg>
      {animate && tile.state === 'working' ? <span className="home-agent-sparks">{[0, 1, 2].map((i) => <i key={i} style={{ background: tile.color, animationDelay: `${i * 0.25}s` }} />)}</span> : null}
      {animate && tile.state === 'needs' ? <span className="home-agent-alert">!</span> : null}
      {animate && tile.state === 'idle' ? <span className="home-agent-zz">z</span> : null}
    </span>
  );
}

function ContextBar({ tile, thick = false }: { tile: AgentTile; thick?: boolean }) {
  const pct = tile.context.pct ?? 0;
  return (
    <span className={thick ? 'home-agent-context-bar is-thick' : 'home-agent-context-bar'} aria-hidden="true">
      <span style={{ width: `${pct}%`, background: CONTEXT_FILL[tile.context.tone] }} />
    </span>
  );
}

/** Pauses the critters while the widget is off screen. */
function useOnScreen<T extends Element>() {
  const ref = useRef<T>(null);
  const [visible, setVisible] = useState(true);
  useEffect(() => {
    const node = ref.current;
    if (!node || typeof IntersectionObserver === 'undefined') return;
    const observer = new IntersectionObserver((entries) => setVisible(Boolean(entries.at(-1)?.isIntersecting)));
    observer.observe(node);
    return () => observer.disconnect();
  }, []);
  return { ref, visible };
}

const go = (path: string, search = '') => navigateTo(buildRouteHash(path, search));

function AgentTileButton({ tile, onOpen, animate }: { tile: AgentTile; onOpen: () => void; animate: boolean }) {
  return (
    <button type="button" role="listitem" className="home-agent-tile" data-state={tile.state} data-debug-id={`home-agents-tile-${tile.id}`}
      aria-label={`${tile.name}, ${tile.providerLabel}, ${tile.stateLabel}${tile.context.pct !== null ? `, context ${tile.context.pct}%` : ''}`} onClick={onOpen}>
      <ContextBar tile={tile} />
      {tile.context.pct !== null ? <span className="home-agent-context-pct">{tile.context.pct}%</span> : null}
      <span className="home-agent-stage"><AgentAvatar tile={tile} animate={animate} /></span>
      <Text role="label" className="home-agent-name"><VaultText value={tile.name} fallback="Agent" /></Text>
      <span className={`home-agent-state is-${tile.state}`}>{tile.stateLabel}</span>
    </button>
  );
}

function WorkingOn({ tile, chainId }: { tile: AgentTile; chainId: string }) {
  const summaries = useFetchTaskSummariesQuery({ chainId }, { skip: !chainId || !tile.taskId });
  if (!tile.taskId) return <Text role="body-sm" tone="muted">No ticket</Text>;
  const tasks = summaries.data?.tasks || [];
  const task = tasks.find((row: any) => row.task_id === tile.taskId);
  const key = task ? keyFor(ticketKeys(tasks), tile.taskId) : '';
  return (
    <Link variant="standalone" tone="muted" href={buildRouteHash(`/chains/${encodeURIComponent(chainId)}/tasks/${encodeURIComponent(tile.taskId)}`, '')} data-debug-id="home-agents-ticket" className="home-agent-ticket">
      {tile.taskRole === 'review' ? 'Review · ' : ''}{key ? <span className="font-mono">{key} </span> : null}<VaultText value={String(task?.title || '')} fallback="Ticket" />
    </Link>
  );
}

function AgentView({ tile, chainId, bridgeLabel, position, onBack, onStep, onChange }: {
  tile: AgentTile; chainId: string; bridgeLabel: string; position: string;
  onBack: () => void; onStep: (delta: number) => void; onChange: () => void;
}) {
  return (
    <div className="home-agent-view" data-debug-id="home-agents-view">
      <div className="home-agent-view-head">
        <IconButton icon="chevron-left" label="All agents" size="sm" variant="ghost" data-debug-id="home-agents-back" onClick={onBack} />
        <AgentAvatar tile={tile} size={36} />
        <div className="min-w-0 flex-1">
          <Text as="h3" role="title" className="home-agent-view-name"><VaultText value={tile.name} fallback="Agent" /></Text>
          <Text role="caption" tone="muted"><span className={`home-agent-state is-${tile.state}`}>{tile.stateLabel}</span>{tile.uptime ? ` · ${tile.uptime}` : ''}</Text>
        </div>
        <Text role="caption" tone="muted" className="tabular-nums">{position}</Text>
        <IconButton icon="chevron-left" label="Previous agent" size="sm" variant="ghost" data-debug-id="home-agents-previous-agent" onClick={() => onStep(-1)} />
        <IconButton icon="chevron-right" label="Next agent" size="sm" variant="ghost" data-debug-id="home-agents-next-agent" onClick={() => onStep(1)} />
      </div>
      <div className="home-agent-view-context">
        <Text role="label" tone="muted">Context</Text>
        <ContextBar tile={tile} thick />
        <Text role="code-sm" tone="muted">{tile.context.tokens}</Text>
        <Text role="label" className="tabular-nums">{tile.context.pct !== null ? `${tile.context.pct}%` : '—'}</Text>
      </div>
      <div className="home-agent-view-stats">
        <div><Text role="caption" tone="muted">Tokens out</Text><Text role="code">{tile.outputTokens}</Text></div>
        <div><Text role="caption" tone="muted">Tool calls</Text><Text role="code">{tile.toolCalls}</Text></div>
        <div><Text role="caption" tone="muted">Compactions</Text><Text role="code">{tile.compactions}</Text></div>
      </div>
      <dl className="home-agent-view-facts">
        <dt>Working on</dt><dd><WorkingOn tile={tile} chainId={chainId} /></dd>
        <dt>Runs as</dt>
        <dd className="home-agent-runs-as">
          <Text role="body-sm">{tile.providerLabel}</Text><Text role="code-sm" tone="muted">{tile.model || '—'}</Text>
          <Button variant="ghost" size="sm" data-debug-id="home-agents-change" className="ml-auto" onClick={onChange}>Change</Button>
        </dd>
        <dt>Bridge</dt><dd><Text role="code-sm" tone="muted" className="truncate">{bridgeLabel}{tile.folder ? ` · ${tile.folder}` : ''}</Text></dd>
      </dl>
      <div className="home-agent-view-actions">
        <Button variant="primary" size="sm" data-debug-id="home-agents-open-chat" onClick={() => go(`/conversations/${encodeURIComponent(tile.id)}`)}>Open chat</Button>
        <Button variant="secondary" size="sm" data-debug-id="home-agents-terminal" onClick={() => go(`/conversations/${encodeURIComponent(tile.id)}`, 'panel=terminal')}>Terminal</Button>
      </div>
    </div>
  );
}

/** The Agent settings panel's sections for one instance, laid out across the widget. */
function AgentSettingsView({ tile, onBack }: { tile: AgentTile; onBack: () => void }) {
  const config = useAgentRuntimeConfig({ instanceId: tile.id, agentId: tile.agentId, settingsOpen: true, panelOpen: true });
  const now = usePanelNow(true);
  const parts = agentRuntimeSections(config, { agentLabel: tile.name, now, touch: false });
  return (
    <div className="home-agent-settings" data-debug-id="home-agents-settings">
      <div className="home-agent-view-head">
        <IconButton icon="chevron-left" label={`Back to ${tile.name}`} size="sm" variant="ghost" data-debug-id="home-agents-settings-back" onClick={onBack} />
        <AgentAvatar tile={tile} size={30} />
        <Text as="h3" role="title" className="home-agent-view-name min-w-0 flex-1 truncate"><VaultText value={tile.name} fallback="Agent" /></Text>
        <Text role="caption" tone="muted">Agent settings</Text>
      </div>
      <div className="home-agent-settings-body">
        {parts.runtime}
        {parts.sections}
      </div>
      {parts.footer}
    </div>
  );
}

type View = { kind: 'grid' } | { kind: 'agent'; id: string } | { kind: 'settings'; id: string };

export function AgentsWidget() {
  const [bridgeFilter, setBridgeFilter] = useState('');
  const [page, setPage] = useState(0);
  const [view, setView] = useState<View>({ kind: 'grid' });
  const { ref, visible } = useOnScreen<HTMLElement>();
  const now = usePanelNow(true);
  const instancesQuery = useListAgentInstancesQuery({ runtimeStatus: 'running', limit: 200 });
  const attention = useGetAttentionQuery({ since: 'all', view: 'light' });
  const bridgesQuery = useListBridgesQuery(undefined);
  const instances: any[] = instancesQuery.data?.instances || [];
  const refs: AttentionRef[] = useMemo(
    () => (attention.data?.items || []).filter((item) => !item.snoozed).map((item) => item.action_refs as AttentionRef),
    [attention.data?.items],
  );
  const bridgeLabel = (id: string) => {
    const row = (bridgesQuery.data?.bridges || []).find((b: any) => String(b?.bridge_id || b?.id || '') === id);
    return String(row?.label || row?.machine_hostname || id || '');
  };
  const all = agentTiles(instances, refs, now);
  const tiles = bridgeFilter ? all.filter((tile) => tile.bridgeId === bridgeFilter) : all;
  const bridgeIds = [...new Set(all.map((tile) => tile.bridgeId).filter(Boolean))];
  const pages = Math.max(1, Math.ceil(tiles.length / AGENTS_PAGE_SIZE));
  const pageIndex = Math.min(page, pages - 1);
  const shown = tiles.slice(pageIndex * AGENTS_PAGE_SIZE, (pageIndex + 1) * AGENTS_PAGE_SIZE);
  // An open agent keeps its view while it restarts (and briefly leaves the running list).
  const lastOpen = useRef<AgentTile | null>(null);
  const found = view.kind === 'grid' ? null : all.find((tile) => tile.id === view.id) ?? null;
  if (found) lastOpen.current = found;
  const current = view.kind === 'grid' ? null : found ?? (lastOpen.current?.id === view.id ? lastOpen.current : null);
  const step = (delta: number) => {
    if (!current || !tiles.length) return;
    const at = tiles.findIndex((tile) => tile.id === current.id);
    const next = tiles[(at + delta + tiles.length) % tiles.length];
    setView({ kind: 'agent', id: next.id });
  };
  const loading = !instancesQuery.data && !instancesQuery.isError;

  return (
    <section ref={ref} data-debug-id="home-widget-agents" className="home-agents" aria-labelledby="home-agents-title">
      <WidgetHeading id="home-agents-title" title="Agents">
        <Text role="body-sm" tone="muted">{agentsSummary(all)}</Text>
        {bridgeIds.length > 1 ? <HomeSelect value={bridgeFilter} onChange={(next) => { setBridgeFilter(next); setPage(0); }} aria-label="Bridge" size="sm" data-debug-id="home-agents-bridge"
          options={[{ value: '', label: 'All bridges' }, ...bridgeIds.map((id) => ({ value: id, label: bridgeLabel(id) }))]} /> : null}
      </WidgetHeading>
      <div className="home-card home-agents-card">
        {loading || instancesQuery.isError ? (
          <WidgetState status={loading ? 'loading' : 'error'} name="Agents" message={instancesQuery.isError ? 'Unable to load agents' : undefined} onRetry={() => { void instancesQuery.refetch(); }} />
        ) : current && view.kind === 'settings' ? (
          <AgentSettingsView key={current.id} tile={current} onBack={() => setView({ kind: 'agent', id: current.id })} />
        ) : current ? (
          <AgentView tile={current} chainId={String(instances.find((row) => row.agent_instance_id === current.id)?.chain_id || '')}
            bridgeLabel={bridgeLabel(current.bridgeId)} position={tiles.some((tile) => tile.id === current.id) ? `${tiles.findIndex((tile) => tile.id === current.id) + 1} of ${tiles.length}` : ''}
            onBack={() => setView({ kind: 'grid' })} onStep={step} onChange={() => setView({ kind: 'settings', id: current.id })} />
        ) : !tiles.length ? (
          <div className="home-widget-state"><Text role="body-sm" tone="muted">No agents running</Text><Text role="body-sm" tone="muted">Start a conversation and its agent shows up here.</Text></div>
        ) : (
          <>
            <div role="list" aria-label="Running agents" className="home-agents-grid">
              {shown.map((tile) => <AgentTileButton key={tile.id} tile={tile} animate={visible} onOpen={() => setView({ kind: 'agent', id: tile.id })} />)}
            </div>
            <footer className="home-widget-footer">
              <div className="home-legend">
                <Text role="caption" tone="muted"><i aria-hidden="true" style={{ background: 'var(--color-info)' }} />Working</Text>
                <Text role="caption" tone="muted"><i aria-hidden="true" style={{ background: 'var(--color-accent)' }} />Needs you</Text>
                <Text role="caption" tone="muted"><i aria-hidden="true" style={{ background: 'var(--color-text-faint)' }} />Idle</Text>
              </div>
              {tiles.length > AGENTS_PAGE_SIZE ? <div className="home-chain-pagination">
                <Text role="caption" tone="muted" aria-live="polite">{pageIndex * AGENTS_PAGE_SIZE + 1}–{Math.min(tiles.length, (pageIndex + 1) * AGENTS_PAGE_SIZE)} of {tiles.length}</Text>
                <IconButton icon="chevron-left" label="Previous agents" size="sm" disabled={pageIndex === 0} data-debug-id="home-agents-previous" onClick={() => setPage(pageIndex - 1)} />
                <IconButton icon="chevron-right" label="Next agents" size="sm" disabled={pageIndex >= pages - 1} data-debug-id="home-agents-next" onClick={() => setPage(pageIndex + 1)} />
              </div> : null}
            </footer>
          </>
        )}
      </div>
    </section>
  );
}

export default AgentsWidget;
