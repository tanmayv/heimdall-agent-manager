// Cards and the ticket placement section share only their active helpers.
import type { AttentionBlockerItem, AttentionItem, PlacementTarget, PlacementRecoveryInput } from '../../api/endpoints/attention';

type PlacementCandidate = { agentId: string; name: string; source: 'fleet' };

/**
 * The key a card is hidden under while an action on it is pending/settled. It
 * names the card's current state, so a settled key is pruned as soon as the
 * server returns the card in any other state -- e.g. snoozing a live card, or
 * re-snoozing a snoozed one to a new time, brings it back in the Snoozed tab.
 */
export function hideKey(item: AttentionItem): string {
  const guard = item.kind === 'task' ? item.action_refs.block_id || item.action_refs.attempt_no : undefined;
  const version = guard ? `${item.card_id}#${guard}` : item.card_id;
  return item.snoozed ? `${version}#snoozed@${item.snooze_until}` : version;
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

/** The short chip for a task card's attention badge. */
export function isTerminalPromptItem(item: AttentionBlockerItem): boolean {
  return item.details.blocker_kind === 'terminal_prompt';
}

/** "Needs your permission" (provider prompt) / "Waiting for input in the terminal". */
