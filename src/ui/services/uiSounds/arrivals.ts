import type { UiSoundEvent } from './preferences.ts';

type Arrival = { event: Exclude<UiSoundEvent, 'sent'>; id: string };
const wireId = (value: unknown): string => typeof value === 'string' && /^[A-Za-z0-9_.:-]{1,200}$/.test(value) ? value : '';

function cardArrival(card: any): Arrival[] {
  const cardId = wireId(card?.card_id);
  if (card?.created !== true || !cardId) return [];
  const messageId = wireId(card.message_id);
  const requestId = wireId(card.request_id);
  const event = card.sound_kind === 'request_answer' ? 'requestAnswer' : card.sound_kind === 'other' ? 'actionCard' : null;
  if (!event) return [];
  return [{
    event,
    id: messageId ? `message:${messageId}` : requestId ? `card:${cardId}:${requestId}` : `card:${cardId}`,
  }];
}

// Only live push envelopes with explicit creation metadata can play. Neither
// history/refetch responses nor catalog replay/ordinary invalidations qualify.
export function uiSoundArrivals(payload: any): Arrival[] {
  if (payload?.type === 'attention_changed') {
    return Array.isArray(payload.cards) ? payload.cards.flatMap(cardArrival) : cardArrival(payload.first_arrival);
  }
  if (payload?.type === 'card_created' || (payload?.type === 'card_event' && payload.event === 'card_created')) {
    return cardArrival(payload);
  }
  if (payload?.type !== 'chat_event' || payload.created !== true || payload.direction !== 'agent_to_user' ||
      (payload.event !== 'chat_updated' && payload.event !== 'message_created') || payload.message_type === 'system') return [];
  const id = wireId(payload.message_id);
  if (!id) return [];
  if (payload.sound_kind === 'request_answer') return [{ event: 'requestAnswer', id: `message:${id}` }];
  const cards: Arrival[] = Array.isArray(payload.card_ids) ? payload.card_ids
    .map(wireId).filter((cardId: string) => cardId.startsWith('crd_'))
    .map((cardId: string) => ({ event: 'actionCard', id: `card:${cardId}` })) : [];
  return cards.length ? cards : [{ event: 'received', id: `message:${id}` }];
}
