/**
 * RuntimeSection — section 1 of the Agent settings panel (see DESIGN.md).
 *
 * A card with the runtime status pill and detail line, the current configuration
 * (`<bridge>` · Provider · `<model>` · PTY|ACP, then the project folder), and the
 * lifecycle actions: Restart / Stop while running, Start when stopped. Force restart
 * is always visible, Force stop for anything that is not confirmed stopped; both are
 * confirmed in ForceStopDialog.
 *
 * `runtimeSectionView` is the pure status model (exported for tests).
 */
import React, { useState } from 'react';
import { Button, Icon, IconButton, Text, type Tone } from '@ui';
import { agentStopReasonLabel } from '../../utils/agentStatus';
import { runtimeTransportLabel, type RuntimeTransport } from '../../api/runtimeTransport';
import { FORCE_OFFLINE_NOTE, ForceStopDialog, type ForceAction } from './ForceStopDialog';

export type RuntimePillState = 'running' | 'restarting' | 'stopped';

export interface RuntimeSectionViewInput {
  runtimeStatus: string;
  startupStatus?: string;
  activityStatus?: string;
  /** ISO time the current run started (instance.started_at). */
  startedAt?: string;
  stopReason?: string;
  /** Raw reconfiguration operations, newest first. Phases this UI does not know are ignored. */
  operations?: ReadonlyArray<{ phase?: unknown }>;
  /** A reconfiguration this client accepted (or the hub reports) is moving the runtime. */
  operationInFlight?: boolean;
  /** A Restart request this client sent is still pending. */
  restartPending?: boolean;
  now?: number;
}

export interface RuntimeSectionView {
  state: RuntimePillState;
  label: 'Running' | 'Restarting' | 'Stopped' | 'Blocked';
  tone: Tone;
  detail: string;
}

const WORKING_ACTIVITY = new Set(['active', 'busy', 'working']);
const STOPPED_STATUSES = new Set(['', 'stopped', 'failed', 'unreachable']);

/**
 * Only a stop the hub recorded leaves nothing to kill. A failed or unreachable
 * runtime may still have a process, so Force stop stays available.
 */
export function forceStopVisible(runtimeStatus: string, operationBlocksInput = false): boolean {
  const status = String(runtimeStatus || '').toLowerCase();
  return operationBlocksInput || (status !== '' && status !== 'stopped');
}

/** "2h 14m", "14m", "3d 2h", "<1m"; '' for an unknown or future start. */
export function formatUptime(startedAt: string | undefined, now: number): string {
  const started = Date.parse(String(startedAt || ''));
  if (!Number.isFinite(started) || started > now) return '';
  const minutes = Math.floor((now - started) / 60000);
  if (minutes < 1) return '<1m';
  const days = Math.floor(minutes / 1440);
  const hours = Math.floor((minutes % 1440) / 60);
  const mins = minutes % 60;
  if (days > 0) return hours ? `${days}d ${hours}h` : `${days}d`;
  if (hours > 0) return mins ? `${hours}h ${mins}m` : `${hours}h`;
  return `${mins}m`;
}

/** A reconfiguration queued for the next idle (T4 `waiting_for_idle`, apply 'after_turn'). */
export function restartQueued(operations: RuntimeSectionViewInput['operations']): boolean {
  return (operations || []).some((op) => String(op?.phase ?? '').toLowerCase() === 'waiting_for_idle');
}

export function runtimeSectionView(input: RuntimeSectionViewInput): RuntimeSectionView {
  const status = String(input.runtimeStatus || '').toLowerCase();
  const startup = String(input.startupStatus || '').toLowerCase();
  const activity = String(input.activityStatus || '').toLowerCase();
  const now = input.now ?? Date.now();

  if (input.operationInFlight || input.restartPending) {
    return { state: 'restarting', label: 'Restarting', tone: 'info', detail: 'Applying your changes' };
  }
  if (status === 'stopping') {
    return { state: 'restarting', label: 'Restarting', tone: 'info', detail: 'Stopping…' };
  }
  if (STOPPED_STATUSES.has(status)) {
    const reason = agentStopReasonLabel('stopped', input.stopReason);
    const detail = reason
      || (status === 'failed' ? 'Stopped after an error'
        : status === 'unreachable' ? 'Bridge unreachable'
          : 'Stopped');
    return { state: 'stopped', label: 'Stopped', tone: 'neutral', detail };
  }
  if (startup === 'starting' || status === 'starting' || status === 'pending') {
    return { state: 'restarting', label: 'Restarting', tone: 'info', detail: 'Starting…' };
  }
  if (status === 'blocked') {
    return { state: 'stopped', label: 'Blocked', tone: 'warning', detail: 'The provider needs you before it can run' };
  }
  const uptime = formatUptime(input.startedAt, now);
  const suffix = uptime ? ` · up ${uptime}` : '';
  if (restartQueued(input.operations)) {
    return { state: 'running', label: 'Running', tone: 'info', detail: 'Restart queued after this turn' };
  }
  const doing = WORKING_ACTIVITY.has(activity) ? 'Working on a turn' : 'Idle';
  return { state: 'running', label: 'Running', tone: 'info', detail: `${doing}${suffix}` };
}

const PROVIDER_NAMES: Record<string, string> = {
  claude: 'Claude Code',
  codex: 'Codex',
  gemini: 'Gemini CLI',
  opencode: 'OpenCode',
};

export function providerDisplayName(provider: string): string {
  const key = String(provider || '').trim();
  if (!key) return '—';
  return PROVIDER_NAMES[key.toLowerCase()] || key.charAt(0).toUpperCase() + key.slice(1);
}

export interface RuntimeSectionProps {
  view: RuntimeSectionView;
  bridgeLabel: string;
  provider: string;
  model: string;
  transport: RuntimeTransport;
  /** Project folder on the current bridge (instance.project_path). */
  folder?: string;
  agentLabel?: string;
  /** Lifecycle buttons are unavailable (another action or a reconfiguration is in flight). */
  actionsDisabled?: boolean;
  /** Force stop is offered (forceStopVisible). Force restart always is. */
  showForceStop?: boolean;
  /** A force action (or another change) is in flight. */
  forceDisabled?: boolean;
  /** The instance's bridge is not connected: force actions cannot be confirmed. */
  bridgeOffline?: boolean;
  /** Which action this client is waiting on, for the button spinner. */
  pendingAction?: 'start' | 'stop' | 'restart' | 'force_stop' | 'force_restart' | null;
  /** Inline feedback from the last action (hub error or acknowledgement). */
  statusMessage?: string;
  /** Touch layout: every control at least 44px. */
  touch?: boolean;
  onStart: () => void;
  onStop: () => void;
  onRestart: () => void;
  onForceStop: () => void;
  onForceRestart: () => void;
}

const STATUS_DOT: Record<Tone, string> = {
  neutral: 'bg-[var(--color-text-faint)]', info: 'bg-info', success: 'bg-success', warning: 'bg-warning', danger: 'bg-danger', pending: 'bg-warning',
};

export function RuntimeSection(props: RuntimeSectionProps) {
  const { view, touch = false, actionsDisabled = false, pendingAction = null } = props;
  // The action outlives the open flag, so a closing dialog keeps its title.
  const [forceAction, setForceAction] = useState<ForceAction>('stop');
  const [confirmOpen, setConfirmOpen] = useState(false);
  const [moreOpen, setMoreOpen] = useState(false);
  const ask = (action: ForceAction) => { setForceAction(action); setConfirmOpen(true); };
  const forceDisabled = Boolean(props.forceDisabled || props.bridgeOffline);
  const stopped = view.state === 'stopped';
  const configParts = [
    { key: 'bridge', text: props.bridgeLabel || 'no bridge', mono: true },
    { key: 'provider', text: providerDisplayName(props.provider), mono: false },
    { key: 'model', text: props.model || '—', mono: true },
    { key: 'transport', text: runtimeTransportLabel(props.transport), mono: false },
  ];

  return (
    <section
      data-debug-id="agent-panel-runtime"
      aria-labelledby="agent-panel-runtime-heading"
      className="flex flex-col gap-3"
    >
      <Text as="h3" role="overline" tone="muted" id="agent-panel-runtime-heading" className="sr-only">
        Runtime
      </Text>
      <div className="flex flex-col gap-3">
        <div className="flex min-w-0 flex-wrap items-center gap-x-2 gap-y-1">
          <span
            role="status"
            data-debug-id="agent-panel-runtime-status"
            data-state={view.state}
            className="inline-flex items-center gap-2 text-[13px] font-medium text-primary"
          >
            {view.state === 'restarting' ? (
              <span aria-hidden="true" className="inline-block h-2.5 w-2.5 rounded-full border border-info border-t-transparent motion-safe:animate-spin" />
            ) : (
              <span aria-hidden="true" className={`h-2 w-2 rounded-full ${STATUS_DOT[view.tone]} ${view.state === 'running' ? 'shadow-[0_0_0_4px_var(--color-info-soft)]' : ''}`} />
            )}
            {view.label}
          </span>
          <Text as="span" role="body-sm" tone="muted" data-debug-id="agent-panel-runtime-detail" className="min-w-0 text-[13px]">
            {view.detail}
          </Text>
        </div>

        {/* The sections below show bridge, model and connection; this summary is for screen readers. */}
        <div data-debug-id="agent-panel-runtime-config" className="sr-only">
          {configParts.map((part, index) => (
            <React.Fragment key={part.key}>
              {index > 0 ? <span aria-hidden="true">·</span> : null}
              <Text as="span" role={part.mono ? 'code' : 'body-sm'} data-debug-id={`agent-panel-runtime-${part.key}`}>
                {part.text}
              </Text>
            </React.Fragment>
          ))}
        </div>
        {props.folder ? <Text as="span" role="code-sm" className="sr-only" data-debug-id="agent-panel-runtime-folder">{props.folder}</Text> : null}

        <div className="flex min-w-0 flex-wrap items-center gap-1.5" data-debug-id="agent-panel-runtime-actions">
          {stopped ? (
            <Button
              variant="secondary"
              size="sm"
              data-debug-id="agent-panel-runtime-start"
              className={`${touch ? 'min-h-11' : ''} min-w-0`}
              leading={<Icon name="play" size="sm" />}
              disabled={actionsDisabled}
              loading={pendingAction === 'start'}
              onClick={props.onStart}
            >
              Start
            </Button>
          ) : (
            <>
              <Button
                variant="secondary"
                size="sm"
                data-debug-id="agent-panel-runtime-restart"
                className={`${touch ? 'min-h-11' : ''} min-w-0`}
                leading={<Icon name="refresh" size="sm" />}
                disabled={actionsDisabled || view.state !== 'running'}
                loading={pendingAction === 'restart'}
                onClick={props.onRestart}
              >
                Restart
              </Button>
              <Button
                variant="secondary"
                size="sm"
                data-debug-id="agent-panel-runtime-stop"
                className={`${touch ? 'min-h-11' : ''} min-w-0`}
                leading={<Icon name="stop" size="sm" />}
                // Never blocked by the agent's state: a stuck start, stop or switch is
                // exactly when it is needed (the panel makes it a force stop then).
                disabled={!props.onStop}
                loading={pendingAction === 'stop' || pendingAction === 'force_stop'}
                onClick={props.onStop}
              >
                Stop
              </Button>
            </>
          )}
          <span className="ml-auto">
            <IconButton
              icon="more-horizontal"
              label={moreOpen ? 'Hide force actions' : 'Force restart or stop'}
              size="sm"
              variant="ghost"
              aria-expanded={moreOpen}
              aria-controls="agent-panel-runtime-force-actions"
              className={touch ? 'min-h-11 min-w-11' : undefined}
              data-debug-id="agent-panel-runtime-more"
              onClick={() => setMoreOpen((v) => !v)}
            />
          </span>
        </div>
        {/* Rare and destructive: tucked behind ⋯, each still asks to confirm. */}
        <div id="agent-panel-runtime-force-actions" hidden={!moreOpen} className={moreOpen ? 'flex min-w-0 flex-wrap gap-1.5' : 'hidden'} data-debug-id="agent-panel-runtime-force-actions">
          <Button
            variant="ghost"
            size="sm"
            data-debug-id="agent-panel-runtime-force-restart"
            className={`${touch ? 'min-h-11' : ''} min-w-0 !text-danger`}
            disabled={forceDisabled}
            loading={pendingAction === 'force_restart'}
            onClick={() => ask('restart')}
          >
            Force restart
          </Button>
          {props.showForceStop ? (
            <Button
              variant="ghost"
              size="sm"
              data-debug-id="agent-panel-runtime-force-stop"
              className={`${touch ? 'min-h-11' : ''} min-w-0 !text-danger`}
              disabled={forceDisabled}
              loading={pendingAction === 'force_stop'}
              onClick={() => ask('stop')}
            >
              Force stop
            </Button>
          ) : null}
          {props.bridgeOffline ? (
            <Text role="caption" tone="muted" data-debug-id="agent-panel-runtime-force-offline" className="basis-full">
              {FORCE_OFFLINE_NOTE}
            </Text>
          ) : null}
        </div>
        {props.statusMessage ? (
          <Text role="caption" tone="muted" data-debug-id="agent-panel-runtime-message">
            {props.statusMessage}
          </Text>
        ) : null}
      </div>
      <ForceStopDialog
        open={confirmOpen}
        onOpenChange={setConfirmOpen}
        onConfirm={() => (forceAction === 'restart' ? props.onForceRestart : props.onForceStop)()}
        action={forceAction}
        agentLabel={props.agentLabel}
      />
    </section>
  );
}

export default RuntimeSection;
