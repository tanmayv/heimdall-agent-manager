import type { ReplyObservation } from './CallManager';

// A tap on the existing authenticated user event stream. No new stream or chat storage.
const listeners = new Set<(event: ReplyObservation) => void>();
export function observeAssistantOutput(listener: (event: ReplyObservation) => void) {
  listeners.add(listener);
  return () => { listeners.delete(listener); };
}
export function publishAssistantOutput(raw: any) {
  if (!listeners.size || raw?.event !== 'assistant_segment' || raw.kind !== 'text' ||
      !raw.conversation_id || !raw.message_id || !raw.turn_id || !raw.body || !Array.isArray(raw.input_ids)) return;
  const event: ReplyObservation = {
    conversationId: raw.conversation_id,
    messageId: raw.message_id,
    turnId: raw.turn_id,
    launchEpoch: typeof raw.launch_epoch === 'string' ? raw.launch_epoch : undefined,
    sealed: raw.body,
    inputIds: raw.input_ids.filter((id: unknown) => typeof id === 'string'),
    revision: Number(raw.revision) || 0,
    segmentComplete: raw.message_status === 'complete',
    final: raw.message_status === 'failed' || raw.message_status === 'complete' && Boolean(raw.stop_reason),
  };
  for (const listener of listeners) listener(event);
}

// Delivery events carry message IDs, not the turn handle or voice metadata.
const deliveryListeners = new Set<(conversationId: string, messageIds: string[]) => void>();
export function observeInputDeliveries(listener: (conversationId: string, messageIds: string[]) => void) {
  deliveryListeners.add(listener);
  return () => { deliveryListeners.delete(listener); };
}
export function publishInputDeliveries(conversationId: string, rawIds: unknown) {
  if (!deliveryListeners.size || !Array.isArray(rawIds)) return;
  const ids = rawIds.filter((id): id is string => typeof id === 'string' && !!id);
  if (ids.length) for (const listener of deliveryListeners) listener(conversationId, ids);
}

function messageMetadata(row: any) {
  const metadata = row.metadata ?? row.metadata_json;
  if (typeof metadata !== 'string') return metadata;
  try { return JSON.parse(metadata); } catch { return undefined; }
}

export function deliveryObservation(row: any) {
  const delivery = row?.acp_delivery;
  if (row?.direction !== 'user_to_agent' || !row.message_id || !delivery?.turn_id || !delivery.launch_epoch) return;
  const utteranceId = messageMetadata(row)?.voice?.utterance_id;
  return {
    input: row.message_id,
    turnId: delivery.turn_id,
    launchEpoch: delivery.launch_epoch,
    utteranceId: typeof utteranceId === 'string' ? utteranceId : undefined,
  };
}

export function durableReplyObservation(conversationId: string, raw: any): ReplyObservation | undefined {
  if (raw?.direction !== 'agent_to_user' || !raw.message_id || !raw.body ||
    (raw.message_type && raw.message_type !== 'text')) return;
  const metadata = messageMetadata(raw);
  const ids = metadata?.reply_origin?.answered_message_ids;
  if (!Array.isArray(ids)) return;
  return { conversationId, messageId: raw.message_id, sealed: raw.body, inputIds: ids.filter(id => typeof id === 'string'),
    final: true, interrupted: metadata?.voice?.interrupted === true };
}
