// Network calls for deferred attention actions. The caller seals any chat
// answer before sending. Uses fetch keepalive when flushing on page exit, which
// RTK mutations cannot do. Callers invalidate caches after success.
import { apiUrl, cookieMutation } from '../../api/cookieFetch';
import type { AttentionAssignInput, AttentionTaskRefs, PlacementRecoveryInput } from '../../api/endpoints/attention';
import type { QuestionSubmission } from '../../components/chat/multiQuestion';
import { taskCancelBody } from '../../api/taskCancel';

/** Targeted repair preserves unrelated named/role reviews and user approval. */
export const recoverCardPlacement = (cardId: string, input: PlacementRecoveryInput) =>
  cookieMutation(`/cards/${encodeURIComponent(cardId)}/placement-recovery`, 'POST', input);

async function send(path: string, method: string, body: unknown, keepalive: boolean): Promise<void> {
  const res = await fetch(apiUrl(path), {
    method,
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify(body ?? {}),
    credentials: 'include',
    keepalive,
  });
  if (!res.ok) {
    let message = `Request failed (${res.status})`;
    try {
      const parsed = JSON.parse(await res.text());
      if (parsed?.error?.message) message = parsed.error.message;
    } catch { /* keep the status line */ }
    throw new Error(message);
  }
}

const enc = encodeURIComponent;

/**
 * Primary action: runs the card's operations. On a task card that is Approve
 * (task.review) or, with `{note}`, Answer (task.answer) — checked server-side
 * against the card's guard, so a stale card never acts on a newer attempt.
 */
export const acceptCard = (cardId: string, keepalive: boolean, body: {
  note?: string; expected_block?: string; expected_attempt_no?: number;
  option_id?: string; expected_message_id?: string; question_answer?: QuestionSubmission;
} = {}) =>
  send(`/cards/${enc(cardId)}/accept`, 'POST', body, keepalive);

/**
 * Rejects the card's source: a memory proposal is rejected; a task review card
 * becomes Request changes with `{summary}` (a gate re-plans with it).
 */
export const rejectCard = (cardId: string, keepalive: boolean, body: { summary?: string; findings?: unknown[]; expected_attempt_no?: number } = {}) =>
  send(`/cards/${enc(cardId)}/reject`, 'POST', body, keepalive);

/** Removes only the user's card. Its ticket, message or memory is untouched. */
export const discardCard = (cardId: string, keepalive: boolean) =>
  send(`/cards/${enc(cardId)}/discard`, 'POST', {}, keepalive);

export const cancelTask = (refs: AttentionTaskRefs, keepalive: boolean) =>
  send(`/task-chains/${enc(refs.chain_id)}/tasks/${enc(refs.task_id)}/cancel`, 'POST', taskCancelBody('Cancelled from the attention deck'), keepalive);

export const markConversationRead = (conversationId: string, keepalive: boolean) =>
  send(`/chats/${enc(conversationId)}/read`, 'POST', {}, keepalive);

export const assignAttentionCard = (cardId: string, input: AttentionAssignInput, keepalive = false) =>
  send(`/attention/${enc(cardId)}/assign`, 'POST', input, keepalive);

export const takeBackAttentionCard = (cardId: string, requestId: string, keepalive = false) =>
  send(`/attention/${enc(cardId)}/take-back`, 'POST', { request_id: requestId }, keepalive);
