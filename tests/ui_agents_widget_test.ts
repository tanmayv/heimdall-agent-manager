import test from 'node:test';
import assert from 'node:assert/strict';
import { agentContext, agentTile, agentTiles, agentsSummary, needsYou } from '../src/ui/components/home/agentsWidgetModel.ts';
import { AGENT_SPRITES, providerAvatar, spriteCells } from '../src/ui/components/agents/pixelAvatars.ts';

const NOW = Date.parse('2026-12-06T12:00:00Z');
const instance = (id: string, extra: any = {}) => ({
  agent_instance_id: id, agent_id: 'agt_' + id, display_name: id, provider: 'claude', model: 'opus',
  runtime_status: 'running', activity_status: 'idle', bridge_id: 'brg_a', started_at: '2026-12-06T11:42:00Z', ...extra,
});

test('only running agents show: the ones that need you first, then working, then idle', () => {
  const rows = [
    instance('idle'),
    instance('stopped', { runtime_status: 'stopped' }),
    instance('busy', { activity_status: 'working' }),
    instance('asks', { current_task_id: 'task_1' }),
  ];
  const tiles = agentTiles(rows, [{ task_id: 'task_1' }], NOW);
  assert.deepEqual(tiles.map((tile) => [tile.id, tile.state]), [['asks', 'needs'], ['busy', 'working'], ['idle', 'idle']]);
  assert.equal(agentsSummary(tiles), '1 needs you · 1 working');
  assert.deepEqual(agentTiles(rows, [], NOW, 'brg_b'), []);
});

test('a card needs an agent when it names the agent or its current ticket', () => {
  assert.equal(needsYou(instance('a'), [{ agent_instance_id: 'a' }]), true);
  assert.equal(needsYou(instance('a', { current_task_id: 't' }), [{ task_id: 't' }]), true);
  assert.equal(needsYou(instance('a'), [{ agent_instance_id: 'b', task_id: '' }]), false);
  assert.equal(needsYou(instance('a'), [{ task_id: '' }]), false, 'no ticket never matches an empty ref');
});

test('context comes from the token usage snapshot, toned by the bridge thresholds', () => {
  const usage = (extra: any) => instance('a', { token_usage: { tool_calls: 12, est_tokens_total: 0, compactions: 2, updated_at_ms: 1, ...extra } });
  assert.deepEqual(agentContext(usage({ context_tokens: 124_000, context_window: 200_000, warn_pct: 60, rollover_pct: 80 })),
    { pct: 62, tokens: '124K / 200K', tone: 'accent', isEstimate: false });
  assert.equal(agentContext(usage({ context_tokens: 170_000, context_window: 200_000, warn_pct: 60, rollover_pct: 80 })).tone, 'danger');
  assert.equal(agentContext(usage({ context_tokens: 10_000, context_window: 200_000 })).tone, 'info');
  assert.deepEqual(agentContext(usage({ usage_supported: false })), { pct: null, tokens: 'Context not reported', tone: 'info', isEstimate: false });
  assert.equal(agentContext(instance('a')).pct, null, 'no snapshot');
  const tile = agentTile(usage({ context_tokens: 1, context_window: 100, output_tokens_total: 4_500_000 }), [], NOW);
  assert.equal(tile.outputTokens, '4.5M');
  assert.equal(tile.toolCalls, '12');
  assert.equal(tile.compactions, '2');
  assert.equal(tile.uptime, 'up 18m');
});

test('each provider has its own critter; profiles share it; unknown providers get a neutral one', () => {
  const providers = ['claude', 'codex', 'antigravity', 'pi', 'copilot', 'grok', 'kiro', 'opencode'];
  assert.equal(new Set(providers.map((p) => providerAvatar(p).sprite)).size, providers.length, 'one critter each');
  assert.equal(providerAvatar('Claude').body, providerAvatar('claude').body);
  assert.equal(providerAvatar('claude-secondary').sprite, providerAvatar('claude').sprite);
  assert.equal(providerAvatar('something-new').sprite, 'slime');
  for (const rows of Object.values(AGENT_SPRITES)) assert.ok(rows.length === 12 && rows.every((row) => row.length === 12), '12x12');
  assert.ok(spriteCells('critter', providerAvatar('claude')).some((cell) => cell.eye), 'eyes blink');
});
