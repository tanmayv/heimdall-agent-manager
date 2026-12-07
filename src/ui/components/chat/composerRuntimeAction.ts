/**
 * While the composer is empty its send button is the agent's runtime control
 * (ComposerRuntimeButton.tsx). Pure (tests/ui_composer_runtime_action_test.ts).
 *
 *   working  -> interrupt   (white, dark square)
 *   idle     -> stop        (red, white square)
 *   stopped  -> start       (green, play)
 *   anything else (starting, stopping, switching, or stuck there) -> force_stop (orange, dark square; asks once)
 */
export type ComposerRuntimeKind = 'interrupt' | 'stop' | 'start' | 'force_stop';

export interface ComposerRuntimeInput {
  /** No draft, attachment or quote: anything to send makes the button Send again. */
  empty: boolean;
  agentInstanceId: string;
  needsStart: boolean;
  isStarting: boolean;
  runtimeStopping: boolean;
  /** A configuration change in flight (or ended needing recovery). */
  operationBlocksInput: boolean;
  /** A start, stop, restart or reconfigure request has not answered yet. */
  runtimeActionBusy: boolean;
  isWorking: boolean;
}

export function composerRuntimeAction(input: ComposerRuntimeInput): ComposerRuntimeKind | null {
  if (!input.empty || !input.agentInstanceId) return null;
  if (input.operationBlocksInput || input.isStarting || input.runtimeStopping || input.runtimeActionBusy) return 'force_stop';
  if (input.needsStart) return 'start';
  return input.isWorking ? 'interrupt' : 'stop';
}

export const COMPOSER_RUNTIME_LABEL: Record<ComposerRuntimeKind, string> = {
  interrupt: 'Interrupt', stop: 'Stop agent', start: 'Start agent', force_stop: 'Force stop',
};
