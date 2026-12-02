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
    final: raw.message_status === 'failed' || raw.message_status === 'complete' && Boolean(raw.stop_reason),
  };
  for (const listener of listeners) listener(event);
}

export function durableReplyObservation(conversationId: string, raw: any): ReplyObservation | undefined {
  if (raw?.direction !== 'agent_to_user' || !raw.message_id || !raw.body ||
    (raw.message_type && raw.message_type !== 'text')) return;
  let metadata = raw.metadata ?? raw.metadata_json;
  if (typeof metadata === 'string') {
    try { metadata = JSON.parse(metadata); } catch { return; }
  }
  const ids = metadata?.reply_origin?.answered_message_ids;
  if (!Array.isArray(ids)) return;
  return { conversationId, messageId: raw.message_id, sealed: raw.body, inputIds: ids.filter(id => typeof id === 'string'),
    final: true, interrupted: metadata?.voice?.interrupted === true };
}
