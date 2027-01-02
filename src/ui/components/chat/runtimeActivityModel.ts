/**
 * The one line the conversation shows about the agent's runtime, where "Working…"
 * shows (RuntimeActivityLine.tsx): only the current step, in words. Pure
 * (tests/ui_runtime_activity_test.ts).
 *
 * Progress steps shimmer; a step that can be called off carries an x; failures are
 * amber and carry the one action that helps.
 */
import { isCancelledReconfiguration, type InstanceConfiguration, type InstanceReconfiguration } from '../../api/endpoints/agents';
import type { LifecycleAction, LifecycleResult } from '../../hooks/useAgentLifecycle';
import { providerDisplayName } from '../agentSettings/RuntimeSection';

export type RuntimeLineAction = 'restart_now' | 'retry' | 'force_stop' | 'try_again' | 'restart';

export interface RuntimeLine {
  /** Changes per step, so each step enters as a new line. */
  key: string;
  text: string;
  tone: 'progress' | 'done' | 'warning';
  action?: { id: RuntimeLineAction; label: string };
  /** The step can be called off (the x): a change queued after this turn. */
  cancellable?: boolean;
}

export interface RuntimeActivityInput {
  runtimeStatus: string;
  startupStatus: string;
  /** The lifecycle request in flight, if any. */
  pending: LifecycleAction | null;
  /** The last lifecycle answer (a failure is shown until the next request). */
  lastResult: { action: LifecycleAction; result: LifecycleResult } | null;
  operation: InstanceReconfiguration | null | undefined;
  /** A change that finished within the last few seconds ("Now on …" shows briefly). */
  operationJustFinished: boolean;
  /** Why the last run could not go on (the instance's last_error), and where it runs. */
  lastError?: { cause?: string; fault_kind?: string } | null;
  provider?: string;
  bridgeLabel?: string;
  /** The composer's Interrupt: in flight, or why it failed. */
  interrupt?: { pending: boolean; error?: string } | null;
}

const VERB: Partial<Record<LifecycleAction, string>> = {
  start: 'start the agent', stop: 'stop the agent', restart: 'restart the agent',
  force_stop: 'force stop the agent', force_restart: 'force restart the agent',
};

function who(config: InstanceConfiguration): string {
  return [providerDisplayName(config.provider), config.model].filter(Boolean).join(' · ');
}
function where(config: InstanceConfiguration): string {
  return config.bridge_label || config.bridge_id || '';
}

/** What the change does, in a few words: the new runtime, or the setting that changes. */
function changeWords(op: InstanceReconfiguration): { target: string; permission: string; onlyPermission: boolean; moves: boolean } {
  const { source: from, destination: to } = op;
  const runtimeChanged = from.provider !== to.provider || from.model !== to.model || (from.provider_profile || '') !== (to.provider_profile || '');
  const moves = from.bridge_id !== to.bridge_id;
  const permissionChanged = (from.permission_mode || '') !== (to.permission_mode || '');
  const permission = !permissionChanged ? '' : to.permission_mode === 'yolo' ? 'bypass permissions' : 'approvals';
  return { target: who(to), permission, onlyPermission: permissionChanged && !runtimeChanged && !moves, moves };
}

function operationLine(op: InstanceReconfiguration, justFinished: boolean): RuntimeLine | null {
  const c = changeWords(op);
  const key = (step: string) => `op:${op.operation_id}:${step}`;
  if (isCancelledReconfiguration(op)) return null;
  if (op.phase === 'waiting_for_idle') {
    return {
      key: key('queued'), tone: 'progress', cancellable: true, action: { id: 'restart_now', label: 'Restart now' },
      text: c.onlyPermission ? `Turning on ${c.permission} after this turn` : `Switching to ${c.target} after this turn`,
    };
  }
  if (op.failure_code === 'force_stopping') return { key: key('force'), tone: 'progress', text: 'Waiting for the bridge to confirm it stopped…' };
  if (op.phase === 'failed' || op.phase === 'recovery_required') {
    if (op.failure_code === 'recovery_stopped') return { key: key('stopped'), tone: 'done', text: 'Agent stopped' };
    if (!op.source_stopped) {
      return { key: key('unconfirmed'), tone: 'warning', text: "Couldn't confirm the old run stopped", action: { id: 'force_stop', label: 'Force stop' } };
    }
    const reason = op.failure_message ? `: ${op.failure_message}` : '';
    return {
      key: key('failed'), tone: 'warning',
      text: c.onlyPermission ? `Couldn't turn on ${c.permission}${reason}` : `Couldn't switch to ${c.target}${reason}`,
      action: op.phase === 'recovery_required' ? { id: 'retry', label: 'Retry' } : undefined,
    };
  }
  if (op.phase === 'ready') {
    if (!justFinished) return null;
    return {
      key: key('ready'), tone: 'done',
      text: c.onlyPermission ? `${c.permission.charAt(0).toUpperCase()}${c.permission.slice(1)} on` : `Now on ${c.target}${c.moves ? ` on ${where(op.destination)}` : ''}`,
    };
  }
  if (!op.source_stopped) {
    return {
      key: key('stopping'), tone: 'progress',
      text: c.onlyPermission ? 'Stopping agent…' : `Stopping ${providerDisplayName(op.source.provider)}${where(op.source) ? ` on ${where(op.source)}` : ''}…`,
    };
  }
  return {
    key: key('starting'), tone: 'progress',
    text: c.onlyPermission ? `Starting agent with ${c.permission}…` : `Starting ${c.target}${where(op.destination) ? ` on ${where(op.destination)}` : ''}…`,
  };
}

/** The provider refused the run because nobody is signed in to it on that machine. */
export function needsProviderSignIn(runtimeStatus: string, lastError: RuntimeActivityInput['lastError']): boolean {
  if (!['blocked', 'failed', 'stopped'].includes(String(runtimeStatus || '').toLowerCase())) return false;
  return lastError?.fault_kind === 'auth_required' || ['acp_auth_required', 'provider_not_logged_in'].includes(String(lastError?.cause || ''));
}

export function runtimeActivityLine(input: RuntimeActivityInput): RuntimeLine | null {
  const status = String(input.runtimeStatus || '').toLowerCase();
  const startup = String(input.startupStatus || '').toLowerCase();
  const failed = input.lastResult?.result.status === 'failed' ? input.lastResult : null;
  if (failed && !input.pending) {
    const verb = VERB[failed.action];
    if (verb) {
      return { key: `fail:${failed.action}`, tone: 'warning', text: `Couldn't ${verb}${failed.result.message ? `: ${failed.result.message}` : ''}`, action: { id: 'try_again', label: 'Try again' } };
    }
  }
  if (input.interrupt?.error) return { key: 'fail:interrupt', tone: 'warning', text: `Couldn't interrupt the turn: ${input.interrupt.error}` };
  if (input.interrupt?.pending) return { key: 'interrupting', tone: 'progress', text: 'Interrupting…' };
  if (input.operation) {
    const line = operationLine(input.operation, input.operationJustFinished);
    if (line) return line;
  }
  if (input.pending === 'force_stop' || input.pending === 'force_restart') return { key: 'force', tone: 'progress', text: 'Force stopping…' };
  if (status === 'stopping') return { key: 'stopping', tone: 'progress', text: 'Stopping agent…' };
  if (startup === 'starting' || status === 'starting' || status === 'pending') return { key: 'starting', tone: 'progress', text: 'Starting agent…' };
  if (input.pending === 'start') return { key: 'starting', tone: 'progress', text: 'Starting agent…' };
  if (input.pending === 'stop' || input.pending === 'restart') return { key: 'stopping', tone: 'progress', text: 'Stopping agent…' };
  if (input.pending === 'reconfigure' || input.pending === 'retry') return { key: 'applying', tone: 'progress', text: 'Applying the change…' };
  if (needsProviderSignIn(status, input.lastError)) {
    const name = providerDisplayName(input.provider || '') || 'The provider';
    return {
      key: 'sign-in', tone: 'warning', action: { id: 'restart', label: 'Restart' },
      text: `${name} is not signed in on ${input.bridgeLabel || 'this machine'}. Sign in there, then restart the agent, or pick another provider.`,
    };
  }
  return null;
}
