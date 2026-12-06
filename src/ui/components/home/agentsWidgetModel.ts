/**
 * The Home Agents widget's rules: which running agents show, what state each is
 * in, its avatar and its context reading. Pure (tests/ui_agents_widget_test.ts).
 *
 * Data: GET /agent-instances?runtime_status=running (the instance JSON carries the
 * provider, model, bridge, activity, current task and token usage) and the What
 * needs you cards (light), matched by agent_instance_id or by the agent's ticket.
 */
import { contextTone, formatTokens, normalizeTokenUsage } from '../extension/tokenUsageModel';
import { formatUptime, providerDisplayName } from '../agentSettings/RuntimeSection';

export const AGENTS_PAGE_SIZE = 16;

export type AgentTileState = 'working' | 'needs' | 'idle';

/** One original pixel critter per provider (X body, O eye), 10x8. */
export const AGENT_SPRITES = {
  blob: ['..XXXXXX..', '.XXXXXXXX.', 'XXOXXXXOXX', 'XXXXXXXXXX', 'XXXXXXXXXX', '.XXXXXXXX.', '.X.X..X.X.', '..........'],
  bot: ['....X.....', '...XXX....', '.XXXXXXXX.', '.XOXXXXOX.', '.XXXXXXXX.', '.XXXXXXXX.', '.XX.XX.XX.', '..X....X..'],
  jelly: ['..XXXXXX..', '.XXXXXXXX.', 'XXOXXXXOXX', 'XXXXXXXXXX', 'X.X.XX.X.X', 'X.X.X..X.X', '..X....X..', '..........'],
  ghost: ['..XXXXXX..', '.XXXXXXXX.', '.XOXXXXOX.', '.XXXXXXXX.', '.XXXXXXXX.', '.XXXXXXXX.', '.XX.XX.XX.', '.X..X..X..'],
  owl: ['.X......X.', '.XXXXXXXX.', 'XXOXXXXOXX', 'XXXXXXXXXX', 'XXXXXXXXXX', '.XXXXXXXX.', '..XX..XX..', '..........'],
  frog: ['.XX....XX.', 'XOX....XOX', 'XXXXXXXXXX', 'XXXXXXXXXX', '.XXXXXXXX.', '.XXXXXXXX.', 'X.X....X.X', '..........'],
  cat: ['.X......X.', '.XX....XX.', '.XXXXXXXX.', '.XOXXXXOX.', '.XXXXXXXX.', '..XXXXXX..', '..X.XX.X..', '..........'],
  slime: ['..........', '...XXXX...', '..XXXXXX..', '.XXOXXOXX.', '.XXXXXXXX.', 'XXXXXXXXXX', 'XXXXXXXXXX', '..........'],
} as const;
export type AgentSprite = keyof typeof AGENT_SPRITES;

/** Avatar per provider: a creature and its colour. Unknown providers get the slime in grey. */
const PROVIDER_AVATARS: Record<string, { sprite: AgentSprite; color: string }> = {
  claude: { sprite: 'blob', color: '#e8875d' },
  codex: { sprite: 'bot', color: '#5cc9b5' },
  antigravity: { sprite: 'jelly', color: '#6aa7ff' },
  gemini: { sprite: 'jelly', color: '#6aa7ff' },
  kiro: { sprite: 'ghost', color: '#a990ff' },
  pi: { sprite: 'owl', color: '#c7c7cc' },
  opencode: { sprite: 'frog', color: '#7fd27a' },
  copilot: { sprite: 'cat', color: '#e6a7d8' },
};

export function providerAvatar(provider: string): { sprite: AgentSprite; color: string } {
  return PROVIDER_AVATARS[String(provider || '').toLowerCase()] || { sprite: 'slime', color: '#a3a3a9' };
}

export function spritePixels(sprite: AgentSprite, ch: 'X' | 'O'): { x: number; y: number }[] {
  const out: { x: number; y: number }[] = [];
  AGENT_SPRITES[sprite].forEach((row, y) => row.split('').forEach((c, x) => { if (c === ch) out.push({ x, y }); }));
  return out;
}

export interface AttentionRef {
  agent_instance_id?: string;
  task_id?: string;
}

export interface AgentContext {
  /** Whole percent of the window, or null when not reported. */
  pct: number | null;
  /** "124K / 200K", "~40K / 1M", or why there is no figure. */
  tokens: string;
  tone: 'info' | 'accent' | 'danger';
  isEstimate: boolean;
}

export interface AgentTile {
  id: string;
  name: string;
  agentId: string;
  provider: string;
  providerLabel: string;
  model: string;
  bridgeId: string;
  folder: string;
  projectId: string;
  conversationId: string;
  state: AgentTileState;
  stateLabel: string;
  uptime: string;
  taskId: string;
  taskRole: string;
  context: AgentContext;
  outputTokens: string;
  toolCalls: string;
  compactions: string;
  sprite: AgentSprite;
  color: string;
}

const WORKING = new Set(['active', 'busy', 'working']);
export const STATE_LABELS: Record<AgentTileState, string> = { working: 'working', needs: 'needs you', idle: 'idle' };

export function agentContext(instance: any): AgentContext {
  const usage = normalizeTokenUsage(instance?.token_usage);
  if (!usage) return { pct: null, tokens: 'Context not reported', tone: 'info', isEstimate: false };
  if (usage.contextPct === null) {
    return {
      pct: null,
      tokens: usage.usageSupported === false ? 'Context not reported' : 'Waiting for a reading',
      tone: 'info',
      isEstimate: false,
    };
  }
  const pct = Math.max(0, Math.min(100, usage.contextPct));
  const tone = contextTone(pct, usage.warnPct, usage.rolloverPct);
  const used = `${usage.isEstimate ? '~' : ''}${formatTokens(usage.effectiveContextTokens ?? 0)}`;
  return {
    pct,
    tokens: usage.contextWindow ? `${used} / ${formatTokens(usage.contextWindow)}` : used,
    tone: tone === 'danger' ? 'danger' : tone === 'warning' ? 'accent' : 'info',
    isEstimate: usage.isEstimate,
  };
}

/** A card needs the agent's user: it names the agent, or it is the agent's current ticket. */
export function needsYou(instance: any, refs: readonly AttentionRef[]): boolean {
  const id = String(instance?.agent_instance_id || '');
  const task = String(instance?.current_task_id || '');
  return refs.some((ref) => (id && ref.agent_instance_id === id) || (task && ref.task_id === task));
}

export function isRunning(instance: any): boolean {
  return String(instance?.runtime_status || '').toLowerCase() === 'running';
}

export function agentTile(instance: any, refs: readonly AttentionRef[], now: number): AgentTile {
  const usage = normalizeTokenUsage(instance?.token_usage);
  const activity = String(instance?.activity_status || '').toLowerCase();
  const state: AgentTileState = needsYou(instance, refs) ? 'needs' : WORKING.has(activity) ? 'working' : 'idle';
  const provider = String(instance?.provider || '');
  const avatar = providerAvatar(provider);
  const uptime = formatUptime(String(instance?.started_at || ''), now);
  return {
    id: String(instance?.agent_instance_id || ''),
    name: String(instance?.display_name || '').trim() || 'Agent',
    agentId: String(instance?.agent_id || ''),
    provider,
    providerLabel: providerDisplayName(provider),
    model: String(instance?.model || ''),
    bridgeId: String(instance?.bridge_id || ''),
    folder: String(instance?.project_path || ''),
    projectId: String(instance?.project_id || ''),
    conversationId: String(instance?.conversation_id || ''),
    state,
    stateLabel: STATE_LABELS[state],
    uptime: uptime ? `up ${uptime}` : '',
    taskId: String(instance?.current_task_id || ''),
    taskRole: String(instance?.current_task_role || ''),
    context: agentContext(instance),
    outputTokens: usage?.outputTokensTotal != null ? formatTokens(usage.outputTokensTotal) : '—',
    toolCalls: usage ? String(usage.toolCalls) : '—',
    compactions: usage ? String(usage.compactions) : '—',
    sprite: avatar.sprite,
    color: avatar.color,
  };
}

const STATE_ORDER: Record<AgentTileState, number> = { needs: 0, working: 1, idle: 2 };

/** Running agents only, the ones that need you first, then working, then idle; oldest first within each. */
export function agentTiles(instances: readonly any[], refs: readonly AttentionRef[], now: number, bridgeId = ''): AgentTile[] {
  return instances
    .filter((instance) => isRunning(instance) && (!bridgeId || String(instance?.bridge_id || '') === bridgeId))
    .map((instance) => agentTile(instance, refs, now))
    .filter((tile) => tile.id)
    .sort((a, b) => STATE_ORDER[a.state] - STATE_ORDER[b.state]);
}

export function agentsSummary(tiles: readonly AgentTile[]): string {
  if (!tiles.length) return '';
  const needs = tiles.filter((tile) => tile.state === 'needs').length;
  const working = tiles.filter((tile) => tile.state === 'working').length;
  const parts = [needs ? `${needs} need${needs === 1 ? 's' : ''} you` : '', `${working} working`];
  return parts.filter(Boolean).join(' · ');
}
