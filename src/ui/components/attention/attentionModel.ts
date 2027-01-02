// Cards and the ticket placement section share only their active helpers.
import type { AttentionBlockerItem, AttentionCounts, AttentionItem, AttentionRange, AttentionWireKind, PlacementTarget, PlacementRecoveryInput } from '../../api/endpoints/attention';

type PlacementCandidate = { agentId: string; name: string; source: 'fleet' };

/** The deck's tabs. Action cards sit in Messages, fix cards in Tickets, failing automations in Automations, anything an agent has under Assigned. */
export type DeckTab = 'agent_blocker' | 'message' | 'task' | 'memory' | 'automation' | 'assigned';

export const DECK_TABS: ReadonlyArray<{ id: DeckTab; label: string }> = [
  // Live agent blockers first: an agent is stalled until someone answers.
  { id: 'agent_blocker', label: 'Permissions' },
  { id: 'message', label: 'Messages' },
  { id: 'task', label: 'Tickets' },
  { id: 'memory', label: 'Memories' },
  { id: 'automation', label: 'Automations' },
  { id: 'assigned', label: 'Assigned' },
];

/** An agent has the card: it waits for that agent, not for the user. */
export function isAssigned(item: AttentionItem): boolean {
  return item.assignment?.status === 'assigned';
}

/**
 * The key a card is hidden under while an action on it is pending/settled. It
 * names the request the user saw, so a new attempt, question or proposal under
 * the same card is shown again at once. Assigning does not settle a request: the
 * card an agent has, or returned, is a key of its own.
 */
export function hideKey(item: AttentionItem): string {
  const key = requestHideKey(item);
  return item.assignment ? `${key}@${item.assignment.status}:${item.assignment.request_id}` : key;
}

/** The key of the same request before it was assigned. */
export function requestHideKey(item: AttentionItem): string {
  const guard = item.kind === 'task' ? item.action_refs.block_id || item.action_refs.attempt_no
    : item.kind === 'message' ? item.action_refs.message_id
    : item.kind === 'agent_blocker' ? undefined : item.attention_since;
  return guard ? `${item.card_id}#${guard}` : item.card_id;
}

const TAB_KINDS: Record<DeckTab, readonly (AttentionWireKind | 'assigned')[]> = {
  agent_blocker: ['agent_blocker'], message: ['message', 'approval'], task: ['task'], memory: ['memory'], automation: ['automation'], assigned: ['assigned'],
};

export function tabOf(item: AttentionItem): DeckTab {
  if (isAssigned(item)) return 'assigned';
  return item.kind === 'approval' ? 'message' : item.kind;
}

/** Per-tab counts: the server's exact counts minus the cards hidden locally (one tab entry per hidden card). */
export function tabCounts(counts: AttentionCounts, hiddenTabs: readonly DeckTab[]): Record<DeckTab, number> {
  const result = {} as Record<DeckTab, number>;
  for (const { id } of DECK_TABS) {
    const total = TAB_KINDS[id].reduce((sum, kind) => sum + (counts[kind] ?? 0), 0);
    result[id] = Math.max(0, total - hiddenTabs.filter((tab) => tab === id).length);
  }
  return result;
}

/** Tabs whose cards wait for the user: the deck never moves to Assigned by itself. */
export function tabNeedsUser(tab: DeckTab, counts: Record<DeckTab, number>): boolean {
  return tab !== 'assigned' && counts[tab] > 0;
}

/** The tab to open on: the first one with something in it. */
export function defaultTab(counts: Record<DeckTab, number>): DeckTab {
  return DECK_TABS.find((t) => tabNeedsUser(t.id, counts))?.id ?? 'message';
}

/** Where the deck goes when the current tab runs out; null = stay. */
export function nextLiveTab(current: DeckTab, counts: Record<DeckTab, number>): DeckTab | null {
  const start = DECK_TABS.findIndex((t) => t.id === current);
  for (let i = 1; i < DECK_TABS.length; i += 1) {
    const { id } = DECK_TABS[(start + i) % DECK_TABS.length];
    if (tabNeedsUser(id, counts)) return id;
  }
  return null;
}

const URGENCY_RANK: Record<string, number> = { error: 0, warn: 1, info: 2 };

/** The hub's order: urgency, then oldest first. */
export function compareUrgency(a: AttentionItem, b: AttentionItem): number {
  return (URGENCY_RANK[a.urgency] ?? 2) - (URGENCY_RANK[b.urgency] ?? 2) ||
    (a.attention_since < b.attention_since ? -1 : a.attention_since > b.attention_since ? 1 : 0) ||
    (a.card_id < b.card_id ? -1 : a.card_id > b.card_id ? 1 : 0);
}

/**
 * One order over two separately paged kinds. A row past the last loaded row of a
 * kind that still has pages waits, so a later page never lands before it.
 */
export function mergePagedItems(sources: ReadonlyArray<{ items: readonly AttentionItem[]; more: boolean }>): AttentionItem[] {
  const limits = sources.filter((s) => s.more && s.items.length).map((s) => s.items[s.items.length - 1]);
  return sources.flatMap((s) => s.items).sort(compareUrgency)
    .filter((item) => limits.every((limit) => compareUrgency(item, limit) <= 0));
}

/** What the deck does next to reach the card it was opened on. */
export type FocusStep = 'wait' | 'tab' | 'show' | 'more' | 'widen' | 'done';

/**
 * The card may sit on another tab, on a later page, or outside the shown time
 * range. `at` is its place in the loaded list, -1 when it is not there.
 */
export function focusStep(s: { onTab: boolean; at: number; fresh: boolean; more: boolean; pageFailed: boolean; range: AttentionRange }): FocusStep {
  if (!s.onTab) return 'tab';
  if (s.at >= 0) return 'show';
  if (!s.fresh) return 'wait';
  if (s.more && !s.pageFailed) return 'more';
  return s.range === 'all' ? 'done' : 'widen';
}

export function clampIndex(index: number, length: number): number {
  return length <= 0 ? 0 : Math.min(Math.max(index, 0), length - 1);
}

/** Wraps around. */
export function stepIndex(index: number, delta: number, length: number): number {
  return length <= 0 ? 0 : (((index + delta) % length) + length) % length;
}

/** Stable across observation refreshes; each failed worker or reviewer agent has its own draft. */
export function placementTargetKey(cardId: string, target: PlacementTarget): string {
  const f = target.failure;
  return [cardId, f.phase, f.agent_id].join(':');
}

/**
 * Same rule as the hub's placement recovery: the replacement is an active
 * durable agent with a chain fleet row that is not paused (REQ-SCHED-1/2).
 */
export function placementIdentityCandidates(target: PlacementTarget, fleets: readonly any[], agents: readonly any[], excluded: readonly string[] = []): PlacementCandidate[] {
  return agents.filter((a) => {
    const id = String(a.agent_id || a.id || '');
    if (!id.startsWith('agt_') || id === target.failure.agent_id || excluded.includes(id) || (a.state || 'active') !== 'active') return false;
    const row = fleets.find((f) => (f.agent_id || f.agentId) === id);
    return Boolean(row) && row.paused !== true;
  }).map((a) => ({ agentId: String(a.agent_id || a.id), name: String(a.name || a.display_name || a.slug || 'Agent'), source: 'fleet' as const }))
    .sort((a, b) => a.name.localeCompare(b.name));
}

/** Copy only observation guards, never arbitrary card operations or stale destinations. */
export function placementRecoveryInput(target: PlacementTarget, action: 'bridge' | 'identity', destination: string): PlacementRecoveryInput {
  const g = target.guard;
  const guard = {
    expected_attempt: g.expected_attempt, phase: g.phase, agent_id: g.agent_id,
    fingerprint: g.fingerprint, configuration: g.configuration, expected_assignment: g.expected_assignment,
  };
  if (action === 'bridge' && target.bridge_action === 'change_bridge') {
    return { ...guard, action: 'change_bridge', scope: g.phase === 'work' ? 'ticket' : 'chain_fleet', bridge_id: destination };
  }
  if (action === 'identity') {
    return { ...guard, action: target.identity_action, scope: 'ticket', replacement_agent_id: destination };
  }
  throw new Error('Use the native fleet or coordinator configuration for this target');
}

/** A terminal prompt is answered only in the agent terminal (no Allow / Deny). */
export function isTerminalPromptItem(item: AttentionBlockerItem): boolean {
  return item.details.blocker_kind === 'terminal_prompt';
}

/** A drag/swipe this far (px) commits a card change; less snaps back. */
export const SWIPE_COMMIT_PX = 60;
/** ...or a quick flick: at least this far, released within FLICK_MS. */
export const FLICK_PX = 25;
export const FLICK_MS = 250;

/** Movement (px) before a gesture is classified as a swipe or a scroll. */
export const SWIPE_SLOP_PX = 10;
/** A gesture is a swipe only when it is this many times more horizontal than vertical. */
export const SWIPE_AXIS_RATIO = 2;

/**
 * Direction lock for a card gesture. Scrolling the card's content wins: the
 * gesture is a swipe only once it is clearly horizontal; anything else past the
 * slop is a scroll and the card stays put for the rest of it.
 */
export function swipeAxis(dx: number, dy: number): 'pending' | 'x' | 'y' {
  const ax = Math.abs(dx);
  const ay = Math.abs(dy);
  if (Math.max(ax, ay) < SWIPE_SLOP_PX) return 'pending';
  return ax >= SWIPE_AXIS_RATIO * ay ? 'x' : 'y';
}

/** Left swipe = next card, right swipe = previous; navigation only, never an action. */
export function swipeDelta(dx: number, ms = Infinity): -1 | 0 | 1 {
  const far = Math.abs(dx) >= SWIPE_COMMIT_PX || (Math.abs(dx) >= FLICK_PX && ms <= FLICK_MS);
  if (!far) return 0;
  return dx < 0 ? 1 : -1;
}
