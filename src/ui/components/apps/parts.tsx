/** Small shared pieces for the Apps screens (and their dev mock). */
import { useState, type ReactNode } from 'react';
import { Button, Checkbox, Modal, Text, type ButtonVariant } from './ui';

export function ago(at: number, now: number): string {
  const seconds = Math.max(0, Math.round((now - at) / 1000));
  if (seconds < 60) return 'just now';
  const minutes = Math.round(seconds / 60);
  if (minutes < 60) return `${minutes} min ago`;
  const hours = Math.round(minutes / 60);
  if (hours < 24) return `${hours}h ago`;
  return `${Math.round(hours / 24)}d ago`;
}

/** One label/value line; stacks on a phone. */
export function Fact({ label, children }: { label: string; children: ReactNode }) {
  return (
    <div className="flex min-w-0 flex-col gap-0.5">
      <dt className="text-label text-muted">{label}</dt>
      <dd className="m-0 min-w-0 break-words text-body text-primary">{children}</dd>
    </div>
  );
}

export function FactList({ children }: { children: ReactNode }) {
  return <dl className="m-0 grid grid-cols-1 gap-4 sm:grid-cols-2 lg:grid-cols-3">{children}</dl>;
}

export function Mono({ children }: { children: ReactNode }) {
  return <Text as="code" role="code-sm" className="break-all">{children}</Text>;
}

/** Scrollable machine output, reachable by keyboard. */
export function OutputBox({ label, lines, empty, live = false }: { label: string; lines: string[]; empty: string; live?: boolean }) {
  return (
    <div
      role="log"
      aria-label={label}
      aria-live={live ? 'polite' : 'off'}
      tabIndex={0}
      className="max-h-64 overflow-auto rounded-[var(--radius-md)] border border-subtle bg-canvas p-3 font-mono text-code-sm text-primary outline-none focus-visible:shadow-focus"
    >
      {lines.length === 0
        ? <span className="text-muted">{empty}</span>
        : lines.map((line, i) => <div key={i} className="whitespace-pre-wrap break-words">{line}</div>)}
    </div>
  );
}

export interface ConfirmProps {
  open: boolean;
  onOpenChange: (open: boolean) => void;
  title: string;
  confirmLabel: string;
  variant?: ButtonVariant;
  /** When set, the action stays blocked until this box is ticked. */
  acknowledge?: string;
  onConfirm: () => void;
  children: ReactNode;
}

export function ConfirmDialog({ open, onOpenChange, title, confirmLabel, variant = 'primary', acknowledge, onConfirm, children }: ConfirmProps) {
  const [ticked, setTicked] = useState(false);
  const change = (next: boolean) => {
    if (!next) setTicked(false);
    onOpenChange(next);
  };
  return (
    <Modal className="apps-scope" open={open} onOpenChange={change} title={title} size="sm" data-debug-id="apps-confirm">
      <Modal.Body className="flex flex-col gap-3 text-body text-primary">
        {children}
        {acknowledge ? <Checkbox checked={ticked} onChange={setTicked} label={acknowledge} /> : null}
      </Modal.Body>
      <Modal.Footer>
        <Button variant="ghost" onClick={() => change(false)}>Cancel</Button>
        <Button
          variant={variant}
          disabled={Boolean(acknowledge) && !ticked}
          data-debug-id="apps-confirm-action"
          onClick={() => { change(false); onConfirm(); }}
        >
          {confirmLabel}
        </Button>
      </Modal.Footer>
    </Modal>
  );
}

export async function copyText(text: string): Promise<boolean> {
  try {
    await navigator.clipboard.writeText(text);
    return true;
  } catch {
    return false;
  }
}
