// Network calls for attention card actions, sent at once. The caller seals any
// chat answer before sending and invalidates caches after success.
import { cookieMutation } from '../../api/cookieFetch';
import type { AttentionAssignInput, AttentionTaskRefs, PlacementRecoveryInput } from '../../api/endpoints/attention';
import type { QuestionSubmission } from '../../components/chat/multiQuestion';
import { takeAppLink } from '../appLinkReveal';
import { taskCancelBody } from '../../api/taskCancel';

/** Targeted repair preserves unrelated named/role reviews and user approval. */
export const recoverCardPlacement = (cardId: string, input: PlacementRecoveryInput) =>
  cookieMutation(`/cards/${encodeURIComponent(cardId)}/placement-recovery`, 'POST', input);

/** A card action may be the last thing before the page closes, so it must outlive it. */
const send = (path: string, body: object = {}): Promise<unknown> =>
  cookieMutation(path, 'POST', body, { keepalive: true });

const enc = encodeURIComponent;

/**
 * Primary action: runs the card's operations. On a task card that is Approve
 * (task.review) or, with `{note}`, Answer (task.answer) — checked server-side
 * against the card's guard, so a stale card never acts on a newer attempt.
 */
export const acceptCard = (cardId: string, body: {
  note?: string; expected_block?: string; expected_attempt_no?: number;
  option_id?: string; expected_message_id?: string; question_answer?: QuestionSubmission;
} = {}) =>
  send(`/cards/${enc(cardId)}/accept`, body).then(takeAppLink);

/**
 * Rejects the card's source: a memory proposal is rejected; a task review card
 * becomes Request changes with `{summary}` (a gate re-plans with it).
 */
export const rejectCard = (cardId: string, body: { summary?: string; findings?: unknown[]; expected_attempt_no?: number } = {}) =>
  send(`/cards/${enc(cardId)}/reject`, body);

/** Removes only the user's card. Its ticket, message or memory is untouched. */
export const discardCard = (cardId: string) =>
  send(`/cards/${enc(cardId)}/discard`);

export const cancelTask = (refs: AttentionTaskRefs) =>
  send(`/task-chains/${enc(refs.chain_id)}/tasks/${enc(refs.task_id)}/cancel`, taskCancelBody('Cancelled from the attention deck'));

export const markConversationRead = (conversationId: string) =>
  send(`/chats/${enc(conversationId)}/read`);

export const assignAttentionCard = (cardId: string, input: AttentionAssignInput) =>
  send(`/attention/${enc(cardId)}/assign`, input);

export const takeBackAttentionCard = (cardId: string, requestId: string) =>
  send(`/attention/${enc(cardId)}/take-back`, { request_id: requestId });
