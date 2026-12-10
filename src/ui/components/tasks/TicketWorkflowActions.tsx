// Owner workflow actions on a ticket: send for review, complete.
import { useRef, useState } from 'react';
import { Button, Modal } from '@ui';
import { useTicketOwnerActionMutation } from '../../api/endpoints/tasks';
import type { TicketAction } from '../../api/endpoints/tasks';

type Scope = { chainId: string; taskId: string };
const labels: Record<TicketAction, string> = {
  send_for_review: 'Send for review',
  complete: 'Complete',
};

const resultText: Record<string, string> = {};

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
