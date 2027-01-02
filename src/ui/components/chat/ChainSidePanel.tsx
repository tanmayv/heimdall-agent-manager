import React, { useMemo, useState } from 'react';
import { Button, Drawer, Icon, IconButton, StatusDot, type IconName } from '@ui';
import { useFetchTaskChainSummaryQuery, useFetchTaskSummariesQuery } from '../../api/endpoints/tasks';
import type { TaskWire } from '../../api/taskWire';
import type { AuxContent } from '../../store/auxTabId';
import { VaultText } from '../vault/VaultText';
import { maskVaultArmored } from '../../utils/vaultContent';
import { formatAgo, keyFor, ticketKeys, ticketTabTitle, type TicketAsk } from '../tasks/ticketModel';
import { useTaskActions } from '../tasks/useTaskActions';
import { useTicketClock } from '../tasks/useTicketClock';
import { ChainTokenUsageFigure, ChainTokenUsageSection, chainTokenUsageOpenable, useChainTokenUsage } from '../taskchain/ChainTokenUsage';
import { usePaneVisible } from '../workbench/paneVisibility';
import { ChainDeliverySection } from '../delivery/DeliveryPanels';
import {
  NEEDS_YOU_ACTIONS,
  NEEDS_YOU_LABELS,
  chainAgents,
  chainPanelProgress,
  needsYouItems,
  overviewBadge,
  type OverviewBadge,
} from './chainPanelModel';

/** The chain's tickets and members, shared by the header badge and the panel (one cached query each). */
export function useChainPanelData(chainId: string) {
  const summary = useFetchTaskChainSummaryQuery({ chainId }, { skip: !chainId });
  const list = useFetchTaskSummariesQuery({ chainId }, { skip: !chainId });
  const tasks: TaskWire[] = useMemo(() => (list.currentData?.tasks || []) as TaskWire[], [list.currentData?.tasks]);
  const members: any[] = useMemo(() => summary.currentData?.chain?.members || [], [summary.currentData?.chain?.members]);
  const needsYou = useMemo(() => needsYouItems(tasks), [tasks]);
  const agents = useMemo(() => chainAgents(members, tasks), [members, tasks]);
  const progress = useMemo(() => chainPanelProgress(tasks), [tasks]);
  const badge: OverviewBadge = overviewBadge(needsYou.length, agents.running.length);
  return {
    tasks,
    members,
    needsYou,
    agents,
    progress,
    badge,
    isLoading: summary.isLoading || list.isLoading,
  };
}

export interface ChainSidePanelProps {
  chainId: string;
  isMobile?: boolean;
  open: boolean;
  onOpenChange: (open: boolean) => void;
  /** The conversation's own agent (marked in the list). */
  agentInstanceId?: string;
  /** Project Explorer (the VCS / project experiment) is on: show Files and Changes. */
  showExplorer?: boolean;
  onOpenTab: (content: AuxContent, title?: string) => void;
  onOpenAgentChat?: (agentInstanceId: string, name: string) => void;
}

/**
 * The chain overview beside the conversation (desktop) or as a slide-up sheet
 * (mobile): cards for what needs you, the agents working and their tickets,
 * and links into the side pane. Quiet by design: one gold action at most.
 */
export function ChainSidePanel({ chainId, isMobile = false, open, onOpenChange, agentInstanceId, showExplorer = false, onOpenTab, onOpenAgentChat }: ChainSidePanelProps) {
  if (isMobile) {
    return (
      <Drawer open={open} onOpenChange={onOpenChange} side="bottom" variant="sheet" title="Chain overview">
        <Drawer.Body>
          {open ? (
            <ChainPanelBody
              chainId={chainId}
              isMobile
              agentInstanceId={agentInstanceId}
              showExplorer={showExplorer}
              onOpenTab={(content, title) => {
                onOpenChange(false);
                onOpenTab(content, title);
              }}
              onOpenAgentChat={onOpenAgentChat ? (id, name) => {
                onOpenChange(false);
                onOpenAgentChat(id, name);
              } : undefined}
            />
          ) : null}
        </Drawer.Body>
      </Drawer>
    );
  }
  if (!open) return null;
  return (
    <aside
      aria-label="Chain overview"
      data-debug-id="chain-side-panel"
      className="m-3 ml-0 flex max-h-[calc(100%-1.5rem)] w-[340px] shrink-0 flex-col self-start overflow-hidden rounded-[var(--radius-lg)] border border-subtle bg-surface"
    >
      <ChainPanelBody
        chainId={chainId}
        agentInstanceId={agentInstanceId}
        showExplorer={showExplorer}
        onOpenTab={onOpenTab}
        onOpenAgentChat={onOpenAgentChat}
        onClose={() => onOpenChange(false)}
      />
    </aside>
  );
}

function ChainPanelBody({
  chainId,
  isMobile = false,
  agentInstanceId,
  showExplorer = false,
  onOpenTab,
  onOpenAgentChat,
  onClose,
}: {
  chainId: string;
  isMobile?: boolean;
  agentInstanceId?: string;
  showExplorer?: boolean;
  onOpenTab: (content: AuxContent, title?: string) => void;
  onOpenAgentChat?: (agentInstanceId: string, name: string) => void;
  onClose?: () => void;
}) {
  const data = useChainPanelData(chainId);
  const { tasks, needsYou, agents, progress } = data;
  const keys = useMemo(() => ticketKeys(tasks), [tasks]);
  const [showIdle, setShowIdle] = useState(false);
  // The Token usage row shows the chain total while closed, so the chain's usage
  // is read here (the one ?include=tasks query per chain). Its viewer (and the
  // paced refetches on token events) is registered only while the pane is on
  // screen; a hidden pane catches up with one stale refetch when shown again.
  const tokenUsage = useChainTokenUsage(chainId, usePaneVisible());
  const tokensOpenable = chainTokenUsageOpenable(tokenUsage);
  const [showTokens, setShowTokens] = useState(false);
  const tokensOpen = showTokens && tokensOpenable;
  const openTickets = tasks.filter((t) => {
    const s = String(t.state || '').toLowerCase();
    return s !== 'done' && s !== 'cancelled';
  }).length;
  const donePct = progress.total ? (progress.done / progress.total) * 100 : 0;
  const flightPct = progress.total ? (progress.inFlight / progress.total) * 100 : 0;

  const openTicket = (task: TaskWire, focus?: 'decision') =>
    onOpenTab(
      { type: 'ticket', chainId, taskId: task.task_id, ...(focus ? { focus } : {}) },
      ticketTabTitle(keyFor(keys, task.task_id), String(task.title || '')),
    );

  const rowPad = isMobile ? 'min-h-11 py-2' : 'py-2';

  return (
    <div className="flex min-h-0 flex-col">
      <div className="flex flex-col gap-2 border-b border-subtle px-4 pb-3 pt-3.5">
        <div className="flex items-baseline gap-2">
          <span className="text-title text-primary">Progress</span>
          <span className="text-caption text-faint" data-debug-id="chain-side-panel-progress">
            {progress.total ? `${progress.done}/${progress.total} done` : 'No tickets yet'}
          </span>
          {onClose ? (
            <span className="ml-auto">
              <IconButton icon="close" label="Hide chain overview" size="sm" variant="ghost" onClick={onClose} data-debug-id="chain-side-panel-close" />
            </span>
          ) : null}
        </div>
        {progress.total > 0 && (
          <div
            role="img"
            aria-label={`${progress.done} of ${progress.total} tickets done, ${progress.inFlight} in progress or review`}
            className="flex h-[3px] overflow-hidden rounded-pill bg-neutral-soft"
          >
            <span className="h-full bg-success" style={{ width: `${donePct}%` }} />
            <span className="h-full bg-info" style={{ width: `${flightPct}%` }} />
          </div>
        )}
      </div>

      <div className="flex min-h-0 flex-col overflow-y-auto">
        {data.isLoading && !tasks.length ? (
          <p className="px-4 py-6 text-caption text-muted">Loading the chain…</p>
        ) : null}

        {needsYou.length > 0 && (
          <section aria-label="Needs you" data-debug-id="chain-side-panel-needs-you" className="flex flex-col px-2 pt-3">
            <h3 className="px-2 pb-1 text-overline uppercase text-faint">Needs you · {needsYou.length}</h3>
            {needsYou.map(({ task, ask }, i) => (
              <NeedsYouCard
                key={task.task_id}
                chainId={chainId}
                task={task}
                ask={ask}
                ticketKey={keyFor(keys, task.task_id)}
                primary={i === 0}
                isMobile={isMobile}
                onOpenTicket={openTicket}
              />
            ))}
          </section>
        )}

        <section aria-label="Running" data-debug-id="chain-side-panel-running" className="flex flex-col px-2 pb-1 pt-3">
          <h3 className="px-2 pb-1.5 text-overline uppercase text-faint">Running · {agents.running.length}</h3>
          {agents.running.length === 0 ? (
            <p className="px-2 pb-1 text-caption text-muted">No agent is on a ticket right now.</p>
          ) : (
            agents.running.map((a) => {
              const key = keyFor(keys, a.current.task.task_id);
              const name = maskVaultArmored(a.name);
              return (
                <div key={a.instanceId} className={`group flex items-start gap-2.5 rounded-[var(--radius-md)] px-2 ${rowPad} hover:bg-neutral-soft`}>
                  <span className="mt-1.5"><StatusDot size="sm" tone="info" label="Working" /></span>
                  <button
                    type="button"
                    data-debug-id={`chain-side-panel-agent-${a.instanceId}`}
                    onClick={() => onOpenAgentChat?.(a.instanceId, name)}
                    className="min-w-0 flex-1 text-left focus-visible:outline-none focus-visible:shadow-focus"
                    title={`Open ${name}`}
                  >
                    <span className="flex items-baseline gap-2">
                      <span className={`truncate text-body-sm font-semibold ${a.instanceId === agentInstanceId ? 'text-accent' : 'text-primary'}`}>{name}</span>
                      <span className="ml-auto shrink-0 text-caption text-faint">{a.attemptLabel}</span>
                    </span>
                    <span className="block truncate text-caption text-muted">
                      <span className="font-mono text-faint">{key}</span>{' '}
                      <VaultText value={a.current.task.title} fallback="Untitled ticket" as="span" />
                    </span>
                  </button>
                  <span className="opacity-0 transition-opacity group-hover:opacity-100 group-focus-within:opacity-100">
                    <IconButton
                      icon="terminal"
                      label={`Open ${name} terminal`}
                      size="sm"
                      variant="ghost"
                      data-debug-id={`chain-side-panel-pty-${a.instanceId}`}
                      onClick={() => onOpenTab({ type: 'agentPty', agentInstanceId: a.instanceId }, `${name} terminal`)}
                    />
                  </span>
                </div>
              );
            })
          )}
          {agents.idle.length > 0 && (
            <>
              <button
                type="button"
                aria-expanded={showIdle}
                data-debug-id="chain-side-panel-idle-toggle"
                onClick={() => setShowIdle((v) => !v)}
                className={`flex items-center gap-2.5 rounded-[var(--radius-md)] px-2 ${rowPad} text-left text-caption text-muted hover:bg-neutral-soft hover:text-primary`}
              >
                <span className="ml-[1px] inline-block size-1.5 rounded-full border border-strong" aria-hidden="true" />
                {agents.idle.length} idle {agents.idle.length === 1 ? 'agent' : 'agents'}
                <Icon name={showIdle ? 'chevron-up' : 'chevron-down'} size={12} className="ml-auto" />
              </button>
              {showIdle &&
                agents.idle.map((m) => {
                  const name = maskVaultArmored(m.name);
                  return (
                    <button
                      key={m.instanceId}
                      type="button"
                      onClick={() => onOpenAgentChat?.(m.instanceId, name)}
                      className={`flex items-center gap-2.5 rounded-[var(--radius-md)] px-2 ${isMobile ? 'min-h-11' : 'py-1.5'} pl-6 text-left text-caption text-muted hover:bg-neutral-soft hover:text-primary`}
                    >
                      <span className="truncate">{name}</span>
                      <span className="ml-auto shrink-0 text-faint">{m.status}</span>
                    </button>
                  );
                })}
            </>
          )}
        </section>
      </div>

      <nav aria-label="Chain sections" className="flex flex-col border-t border-subtle p-2">
        <PanelLink icon="tasks" label="Tickets" meta={`${openTickets} open`} isMobile={isMobile} debugId="chain-side-panel-tickets" onClick={() => onOpenTab({ type: 'tasks' })} />
        {showExplorer ? (
          <>
            <PanelLink icon="git-branch" label="Changes" isMobile={isMobile} debugId="chain-side-panel-changes" onClick={() => onOpenTab({ type: 'vcs' })} />
            <PanelLink icon="folder" label="Files" isMobile={isMobile} debugId="chain-side-panel-files" onClick={() => onOpenTab({ type: 'files' })} />
          </>
        ) : null}
        <ChainDeliverySection
          chainId={chainId}
          isMobile={isMobile}
          onOpenTicket={(taskId) => {
            const task = tasks.find((t) => t.task_id === taskId);
            if (task) openTicket(task);
          }}
          taskLabel={(taskId) => {
            const task = tasks.find((t) => t.task_id === taskId);
            return <><span className="font-mono text-faint">{keyFor(keys, taskId)}</span>{' '}<VaultText value={task?.title || ''} fallback="Untitled ticket" as="span" /></>;
          }}
        />
        {/* The row always shows the chain total; it opens only when there is a total (not loading, failed or 0). */}
        {tokensOpenable ? (
          <button
            type="button"
            aria-expanded={tokensOpen}
            data-debug-id="chain-side-panel-token-usage-toggle"
            onClick={() => setShowTokens((v) => !v)}
            className={`flex items-center gap-2.5 rounded-[var(--radius-md)] px-2 text-left text-body-sm text-primary hover:bg-neutral-soft focus-visible:outline-none focus-visible:shadow-focus ${isMobile ? 'min-h-11' : 'min-h-8'}`}
          >
            <Icon name="zap" size={15} className="text-muted" />
            Token usage
            <span className="ml-auto flex min-w-0 items-center gap-2">
              <ChainTokenUsageFigure data={tokenUsage} />
              <Icon name={tokensOpen ? 'chevron-up' : 'chevron-down'} size={12} className="text-muted" />
            </span>
          </button>
        ) : (
          <div data-debug-id="chain-side-panel-token-usage-row" className={`flex items-center gap-2.5 px-2 text-body-sm text-primary ${isMobile ? 'min-h-11' : 'min-h-8'}`}>
            <Icon name="zap" size={15} className="text-muted" />
            Token usage
            <span className="ml-auto flex min-w-0 items-center gap-2"><ChainTokenUsageFigure data={tokenUsage} /></span>
          </div>
        )}
        {tokensOpen ? (
          <div data-debug-id="chain-side-panel-token-usage" className="max-h-[40vh] overflow-y-auto pb-1 pt-1">
            <ChainTokenUsageSection
              data={tokenUsage}
              onOpenTicket={(taskId) => {
                const task = tasks.find((t) => t.task_id === taskId);
                if (task) openTicket(task);
              }}
              taskLabel={(taskId, title) => {
                // A ticket of another chain has no key here: its title only.
                const task = tasks.find((t) => t.task_id === taskId);
                const key = task ? keyFor(keys, taskId) : '';
                return <>{key ? <><span className="font-mono text-faint">{key}</span>{' '}</> : null}<VaultText value={task?.title || title} fallback="Untitled ticket" as="span" /></>;
              }}
            />
          </div>
        ) : null}
      </nav>
    </div>
  );
}

const ASK_TONE: Record<TicketAsk, string> = {
  review: 'text-review',
  answer: 'text-accent',
  agent_down: 'text-danger',
  publish: 'text-muted',
};
const ASK_DOT: Record<TicketAsk, string> = {
  review: 'bg-review',
  answer: 'bg-accent',
  agent_down: 'bg-danger',
  publish: 'bg-faint',
};

/** Open this ticket's card, or the chain's most urgent one, in the "What needs you" tray (AppShell listens). */
export const OPEN_ATTENTION_EVENT = 'heimdall:open-attention';
export function openInAttentionTray(chainId: string, taskId = ''): void {
  window.dispatchEvent(new CustomEvent(OPEN_ATTENTION_EVENT, { detail: { chainId, taskId } }));
}

/**
 * One needs-you card in the chain panel, the tray's look made compact: kind,
 * key and age, the title, and the action. Clicking the card opens it in the
 * tray; its buttons act in place and never open it.
 */
function NeedsYouCard({ chainId, task, ask, ticketKey, primary, isMobile, onOpenTicket }: {
  chainId: string;
  task: TaskWire;
  ask: TicketAsk;
  ticketKey: string;
  primary: boolean;
  isMobile: boolean;
  onOpenTicket: (task: TaskWire, focus?: 'decision') => void;
}) {
  const actions = useTaskActions(chainId, task.task_id, String(task.title || ''), task);
  const now = useTicketClock();
  const ago = formatAgo(task.updated_at || task.created_at, now);
  const stop = (e: React.SyntheticEvent) => e.stopPropagation();
  const size = isMobile ? 'md' : 'sm';
  const open = () => openInAttentionTray(chainId, task.task_id);
  return (
    <div
      data-debug-id={`chain-side-panel-needs-you-${task.task_id}`}
      onClick={open}
      className="group flex cursor-pointer flex-col gap-1.5 border-b border-subtle px-2 py-2.5 last:border-b-0 hover:bg-neutral-soft/50"
    >
      <div className="flex items-center gap-1.5 text-caption text-faint">
        <span aria-hidden="true" className={`size-1.5 shrink-0 rounded-full ${ASK_DOT[ask]}`} />
        <span className={`font-semibold ${ASK_TONE[ask]}`}>{NEEDS_YOU_LABELS[ask]}</span>
        <span className="font-mono">{ticketKey}</span>
        {ago ? <span className="ml-auto">{ago}</span> : null}
      </div>
      <button
        type="button"
        onClick={(e) => {
          stop(e);
          open();
        }}
        aria-label={`Open ${ticketKey} in What needs you`}
        className="rounded-sm text-left focus-visible:outline-none focus-visible:shadow-focus"
      >
        <VaultText
          value={task.title}
          fallback="Untitled ticket"
          className="line-clamp-2 font-[family-name:var(--font-display)] text-[15px] leading-[21px] text-primary"
        />
      </button>
      <div className="mt-0.5 flex flex-wrap gap-1.5" onClick={stop}>
        {ask === 'review' ? (
          <>
            <Button size={size} variant={primary ? 'primary' : 'secondary'} disabled={actions.busy} onClick={() => void actions.approve()} data-debug-id={`chain-side-panel-approve-${task.task_id}`}>
              Approve
            </Button>
            <Button size={size} variant="ghost" onClick={() => onOpenTicket(task, 'decision')} data-debug-id={`chain-side-panel-changes-${task.task_id}`}>
              Request changes
            </Button>
          </>
        ) : ask === 'publish' ? (
          <Button size={size} variant={primary ? 'primary' : 'secondary'} disabled={actions.busy} onClick={() => void actions.publish()} data-debug-id={`chain-side-panel-publish-${task.task_id}`}>
            Publish
          </Button>
        ) : (
          <Button size={size} variant={primary ? 'primary' : 'secondary'} onClick={() => onOpenTicket(task, ask === 'answer' ? 'decision' : undefined)} data-debug-id={`chain-side-panel-act-${task.task_id}`}>
            {NEEDS_YOU_ACTIONS[ask]}
          </Button>
        )}
      </div>
      {actions.error ? <p role="alert" className="text-caption text-danger">{actions.error}</p> : null}
    </div>
  );
}

function PanelLink({ icon, label, meta, isMobile, debugId, onClick }: { icon: IconName; label: string; meta?: string; isMobile: boolean; debugId: string; onClick: () => void }) {
  return (
    <button
      type="button"
      data-debug-id={debugId}
      onClick={onClick}
      className={`flex items-center gap-2.5 rounded-[var(--radius-md)] px-2 text-left text-body-sm text-primary hover:bg-neutral-soft focus-visible:outline-none focus-visible:shadow-focus ${isMobile ? 'min-h-11' : 'h-8'}`}
    >
      <Icon name={icon} size={15} className="text-muted" />
      {label}
      {meta ? <span className="ml-auto text-caption text-faint">{meta}</span> : null}
      <Icon name="chevron-right" size={12} className={`${meta ? 'ml-1' : 'ml-auto'} text-faint`} />
    </button>
  );
}

/** Small count on the overview button: gold when something needs you, blue for agents working. */
export function OverviewBadgeDot({ badge }: { badge: OverviewBadge }) {
  if (!badge) return null;
  return (
    <span
      aria-hidden="true"
      data-debug-id="chain-overview-badge"
      data-tone={badge.tone}
      className={`pointer-events-none absolute -right-0.5 -top-0.5 grid h-[15px] min-w-[15px] place-items-center rounded-full px-1 text-[10px] font-semibold leading-none ring-2 ring-canvas ${
        badge.tone === 'attention' ? 'bg-accent text-accent-fg' : 'bg-info-soft text-info'
      }`}
    >
      {badge.count}
    </span>
  );
}
