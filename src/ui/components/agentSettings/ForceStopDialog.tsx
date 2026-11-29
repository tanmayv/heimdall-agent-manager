/**
 * ForceStopDialog — the small confirmation for "Force stop" and "Force restart" in
 * the Runtime card. Both kill the process at once, so they are confirmed; Stop and
 * Restart are not.
 */
import React from 'react';
import { Button, Modal, Text } from '@ui';

export type ForceAction = 'stop' | 'restart';

export interface ForceStopDialogProps {
  open: boolean;
  onOpenChange: (open: boolean) => void;
  onConfirm: () => void;
  action?: ForceAction;
  /** Agent label shown in the question, e.g. "coordinator #41". */
  agentLabel?: string;
}

export const FORCE_STOP_NOTE = 'Kills the process now. The current turn is lost.';
export const FORCE_RESTART_NOTE = 'Kills the process now, clears its runtime state and starts a new run. The current turn is lost.';
export const FORCE_OFFLINE_NOTE = 'Force stop and Force restart need the bridge to be connected.';

/** Confirming closes the dialog at once; progress shows in the Runtime card. */
export function ForceStopDialog({ open, onOpenChange, onConfirm, action = 'stop', agentLabel }: ForceStopDialogProps) {
  const label = action === 'restart' ? 'Force restart' : 'Force stop';
  return (
    <Modal
      open={open}
      onOpenChange={onOpenChange}
      title={agentLabel ? `${label} ${agentLabel}?` : `${label} the agent?`}
      size="sm"
      data-debug-id="agent-panel-force-stop-dialog"
    >
      <Modal.Body>
        <Text role="body-sm" tone="muted">{action === 'restart' ? FORCE_RESTART_NOTE : FORCE_STOP_NOTE}</Text>
      </Modal.Body>
      <Modal.Footer>
        <Button variant="ghost" data-debug-id="agent-panel-force-stop-cancel" onClick={() => onOpenChange(false)}>
          Cancel
        </Button>
        <Button
          variant="danger"
          data-debug-id="agent-panel-force-stop-confirm"
          onClick={() => {
            onConfirm();
            onOpenChange(false);
          }}
        >
          {label}
        </Button>
      </Modal.Footer>
    </Modal>
  );
}

export default ForceStopDialog;
