import { useRef, useState } from 'react';
import { Button, Modal } from '@ui';
import { decryptEmbeddedVaultTokens } from '../../utils/vaultContent';
import { containsVaultArmored } from '../../utils/vaultCrypto';
import { useTicketOwnerActionMutation } from '../../api/endpoints/tasks';
import type { DeliveryRef, DeliveryDetailRef, TicketAction, TicketActionResult } from '../../api/workDelivery';

type GitAction = 'commit' | 'push' | 'merge';
type Scope = { chainId: string; taskId: string };
const labels: Record<TicketAction, string> = {
  send_for_review: 'Send for review',
  complete: 'Complete',
  commit: 'Commit',
  push: 'Push',
  merge: 'Merge with parent',
};

const resultText: Record<string, string> = {
  merge_conflict: 'Merge conflict. The parent was not changed. This work needs integration.',
  push_rejected: 'Push rejected by the upstream. This work needs integration.',
  parent_not_clean: 'The local parent worktree has changes. Clean it before merging.',
  ticket_not_clean: 'The ticket worktree has changes. Commit them before merging.',
  target_changed: 'The target changed. Close this dialog and confirm the new target.',
  worktree_unavailable: 'The ticket worktree is not available on its bridge.',
  no_upstream: 'The ticket branch has no upstream.',
  parent_unavailable: 'The local parent branch is not available.',
};

function useTicketAction(scope: Scope) {
  const [mutate] = useTicketOwnerActionMutation();
  const active = useRef(false);
  const [pending, setPending] = useState(false);
  const [error, setError] = useState('');
  async function run(input: Parameters<typeof mutate>[0]['input']) {
    if (active.current) return;
    active.current = true;
    setPending(true);
    setError('');
    try {
      const res = await mutate({ ...scope, input }).unwrap();
      if (res.ok) return res;
      setError(resultText[res.code] ?? `${labels[input.action]} did not finish (${res.code.replaceAll('_', ' ')}).`);
    } catch (e: unknown) {
      const message = (e as { error?: unknown } | null)?.error;
      setError(typeof message === 'string' ? message : 'The action did not finish. Check the ticket before trying again.');
    } finally {
      active.current = false;
      setPending(false);
    }
  }
  return { run, pending, error, clear: () => setError('') };
}

export function TicketWorkflowActions({ state, ...scope }: Scope & { state: string }) {
  const io = useTicketAction(scope);
  const [request, setRequest] = useState<{ id: string; action: 'send_for_review' | 'complete' }>();
  const action = state === 'in_progress' ? 'send_for_review' : state === 'in_review' ? 'complete' : undefined;
  if (!action && !request) return null;
  return <div className="ml-auto shrink-0">
    {action && <Button size="sm" variant="secondary" disabled={io.pending} onClick={() => {
      io.clear();
      setRequest({ id: crypto.randomUUID(), action });
    }}>{labels[action]}</Button>}
    {request && <Modal open onOpenChange={(open) => { if (!open && !io.pending) setRequest(undefined); }} title={labels[request.action]}>
      <Modal.Body>
        <p>{request.action === 'complete'
          ? 'Mark this ticket done and record your decision as a user override of the review gate?'
          : 'Submit this ticket for review on behalf of its current worker?'}</p>
        {io.error && <p role="alert" className="mt-2 text-danger">{io.error}</p>}
      </Modal.Body>
      <Modal.Footer>
        <Button variant="secondary" disabled={io.pending} onClick={() => setRequest(undefined)}>Cancel</Button>
        <Button disabled={io.pending} onClick={() => {
          void io.run({ action: request.action, request_id: request.id }).then((result) => { if (result) setRequest(undefined); });
        }}>{labels[request.action]}</Button>
      </Modal.Footer>
    </Modal>}
  </div>;
}

export function ticketGitDisabled(action: GitAction, refs: DeliveryRef[], partial: boolean, diagnostics?: DeliveryDetailRef[], directoryId?: string) {
  const current = refs.filter((ref) => Boolean(ref.destination_ref) && ref.provider === 'git');
  if (partial || current.length > 1) return 'No single ticket worktree is known.';
  const ref = current[0];
  if (!ref || !ref.head_sha || ref.offline) return 'No online ticket worktree is reported.';
  if (action === 'commit') {
    const dirty = directoryId && ref.directory_id === directoryId ? diagnostics?.find((detail) =>
      detail.clone_id === String(ref.clone_id) && detail.bridge_id === ref.bridge_id &&
      detail.branch === ref.branch && detail.head_sha === ref.head_sha)?.dirty_files : undefined;
    if (typeof dirty !== 'number') return 'The selected worktree’s uncommitted file count is unavailable.';
    if (dirty <= 0) return 'No uncommitted work is reported.';
  }
  if (action === 'push' && ref.bucket !== 'unpushed') return 'No unpushed work is reported.';
  if (action === 'merge' && (ref.bucket !== 'not_landed' || ref.landed_local)) return 'No work is ready to merge into the local parent.';
  return '';
}

export function TicketGitActions({ refs, partial = false, title, diagnostics, directoryId, ...scope }: Scope & {
  refs: DeliveryRef[]; partial?: boolean; title: string; diagnostics?: DeliveryDetailRef[]; directoryId?: string;
}) {
  const io = useTicketAction(scope);
  const [dialog, setDialog] = useState<{ action: GitAction; id: string; confirmation?: TicketActionResult }>();
  const [message, setMessage] = useState('');
  const [frozen, setFrozen] = useState(false);
  const [status, setStatus] = useState('');
  const [openingCommit, setOpeningCommit] = useState(false);
  const opening = useRef(false);
  async function open(action: GitAction) {
    io.clear();
    setStatus('');
    setFrozen(false);
    const id = crypto.randomUUID();
    if (action === 'commit') {
      if (opening.current) return;
      opening.current = true;
      setOpeningCommit(true);
      const text = containsVaultArmored(title) ? await decryptEmbeddedVaultTokens(title).catch(() => '') : title;
      setMessage(containsVaultArmored(text) ? '' : text);
      setDialog({ action, id });
      opening.current = false;
      setOpeningCommit(false);
      return;
    }
    const confirmation = await io.run({ action, preview: true });
    if (confirmation?.branch && confirmation.target && confirmation.bridge) setDialog({ action, id, confirmation });
  }
  async function apply() {
    if (!dialog) return;
    setFrozen(true);
    const result = await io.run({
      action: dialog.action,
      request_id: dialog.id,
      ...(dialog.confirmation ? {
        bridge: dialog.confirmation.bridge, branch: dialog.confirmation.branch, target: dialog.confirmation.target,
      } : { message: message.trim() }),
    });
    if (result) {
      setDialog(undefined);
      setStatus(dialog.action === 'merge' ? 'Merged into the local parent. Nothing was pushed.'
        : dialog.action === 'push' ? 'Pushed to the confirmed upstream.' : 'Committed in the ticket worktree.');
    }
  }
  return <span className="ml-auto inline-flex flex-wrap justify-end gap-1" data-delivery-actions-slot>
    {(['commit', 'push', 'merge'] as const).map((action) => {
      const reason = ticketGitDisabled(action, refs, partial, diagnostics, directoryId);
      return <Button key={action} type="button" size="sm" variant="secondary"
        disabled={Boolean(reason) || openingCommit || io.pending || Boolean(dialog)} title={reason || undefined}
        onClick={(event) => { event.preventDefault(); event.stopPropagation(); void open(action); }}>{labels[action]}</Button>;
    })}
    {!dialog && io.error && <span role="alert" className="text-caption text-danger">{io.error}</span>}
    {status && <span role="status" className="text-caption text-muted">{status}</span>}
    {dialog && <Modal open onOpenChange={(open) => { if (!open && !io.pending) setDialog(undefined); }} title={labels[dialog.action]}>
      <Modal.Body>
        {dialog.confirmation
          ? <p>{dialog.action === 'push' ? 'Push' : 'Merge'} <code>{dialog.confirmation.branch}</code> into <code>{dialog.confirmation.target}</code>?
            {dialog.action === 'merge' && ' This updates only the local parent. It does not push.'}</p>
          : <label className="grid gap-2">Commit message
            <input autoFocus className="rounded-sm border border-subtle bg-surface p-2" value={message} onChange={(e) => setMessage(e.target.value)}
              disabled={io.pending || frozen} maxLength={1024} />
          </label>}
        {io.error && <p role="alert" className="mt-2 text-danger">{io.error}</p>}
      </Modal.Body>
      <Modal.Footer>
        <Button variant="secondary" disabled={io.pending} onClick={() => setDialog(undefined)}>Cancel</Button>
        <Button disabled={io.pending || (!dialog.confirmation && !message.trim())}
          onClick={() => void apply()}>{labels[dialog.action]}</Button>
      </Modal.Footer>
    </Modal>}
  </span>;
}
