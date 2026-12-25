// What the connector consent page offers: the requested capabilities grouped
// into areas with one level each. This only picks scopes; selectedMcpScopes
// still checks the result against the request before it is signed.
import { MCP_BASE_SCOPE, MCP_CAPABILITIES } from './mcpCapabilities.ts';

export type McpAccessLevel = 'off' | 'read' | 'write';
/** What a selection starts from; `custom` uses the per-area levels. */
export type McpAccessPreset = 'read' | 'write' | 'custom';

export interface McpArea {
  id: string;
  label: string;
  /** Said only where Write reaches further than editing the area. */
  hint?: string;
  read: readonly string[];
  write: readonly string[];
}

export const MCP_AREAS: readonly McpArea[] = [
  { id: 'tasks', label: 'Tasks', hint: 'Write can send work to your machines', read: ['mcp:tasks:read'], write: ['mcp:tasks:write'] },
  { id: 'issues', label: 'Issues', read: ['mcp:issues:read'], write: ['mcp:issues:write'] },
  { id: 'projects', label: 'Projects', read: ['mcp:projects:read'], write: ['mcp:projects:write'] },
  { id: 'artifacts', label: 'Artifacts', read: ['mcp:artifacts:read'], write: ['mcp:artifacts:write'] },
  { id: 'chats', label: 'Chats', hint: 'Write messages coordinators as you', read: ['mcp:messages:read'], write: ['mcp:chains:message'] },
  { id: 'knowledge', label: 'Knowledge topics', read: ['mcp:topics:read', 'mcp:topics:open'], write: ['mcp:topics:write'] },
  { id: 'memories', label: 'Memories', read: ['mcp:memories:read'], write: ['mcp:memories:write'] },
  { id: 'skills', label: 'Skills', read: ['mcp:skills:read'], write: ['mcp:skills:write'] },
  { id: 'agents', label: 'Agents', read: ['mcp:agents:read'], write: ['mcp:agents:write'] },
  { id: 'sessions', label: 'Sessions and machines', hint: 'Write starts and stops agents', read: ['mcp:instances:read'], write: ['mcp:instances:control'] },
  { id: 'apps', label: 'Apps and scripts', hint: 'Write can run them', read: ['mcp:apps:read'], write: ['mcp:apps:write'] },
];
/** Working as an external agent has no read half, so it is its own checkbox. */
export const MCP_CLAIMS_SCOPE = 'mcp:claims';

export interface McpOfferedArea extends McpArea { levels: McpAccessLevel[] }
export interface McpOffer {
  areas: McpOfferedArea[];
  claims: boolean;
  canRead: boolean;
  canWrite: boolean;
  /** The connector asked for every capability, so "everything" is true. */
  complete: boolean;
}

/** Only what the connector requested: an area or level it did not ask for is not offered. */
export function mcpConsentOffer(requested: string): McpOffer {
  const asked = new Set(requested.split(' '));
  const areas = MCP_AREAS.map((area) => ({ ...area, read: area.read.filter((s) => asked.has(s)), write: area.write.filter((s) => asked.has(s)) }))
    .filter((area) => area.read.length + area.write.length > 0)
    .map((area) => ({ ...area, levels: ['off', ...(area.read.length ? ['read'] : []), ...(area.write.length ? ['write'] : [])] as McpAccessLevel[] }));
  const claims = asked.has(MCP_CLAIMS_SCOPE);
  return {
    areas, claims,
    canRead: areas.some((area) => area.read.length > 0),
    canWrite: claims || areas.some((area) => area.write.length > 0),
    complete: asked.has(MCP_BASE_SCOPE) && MCP_CAPABILITIES.every(([scope]) => asked.has(scope)),
  };
}

export type McpAreaLevels = Record<string, McpAccessLevel>;

/** Every area at `level`, or at the nearest lower level the request offers. */
export function mcpLevelsAt(offer: McpOffer, level: McpAccessLevel): McpAreaLevels {
  return Object.fromEntries(offer.areas.map((area) => {
    if (level === 'off') return [area.id, 'off'];
    if (level === 'write' && area.write.length) return [area.id, 'write'];
    return [area.id, area.read.length ? 'read' : 'off'];
  }));
}

/** The level whose "Everything" button matches these levels, if one does. */
export function mcpCommonLevel(offer: McpOffer, levels: McpAreaLevels): McpAccessLevel | null {
  return (['off', 'read', 'write'] as const).find((level) => {
    const at = mcpLevelsAt(offer, level);
    return offer.areas.every((area) => (levels[area.id] ?? 'off') === at[area.id]);
  }) ?? null;
}

/** Scopes to pass to selectedMcpScopes. Write includes the area's read scopes. */
export function mcpAccessScopes(offer: McpOffer, preset: McpAccessPreset, levels: McpAreaLevels, claims: boolean): string[] {
  const effective = preset === 'custom' ? levels : mcpLevelsAt(offer, preset);
  const scopes = offer.areas.flatMap((area) => {
    const level = effective[area.id] ?? 'off';
    return level === 'off' ? [] : level === 'read' ? [...area.read] : [...area.read, ...area.write];
  });
  if (offer.claims && (preset === 'write' || (preset === 'custom' && claims))) scopes.push(MCP_CLAIMS_SCOPE);
  return scopes;
}

/** The app's name, taken only from the callback host the code is sent to: the client's own claims are not verified. */
export function mcpClientName(redirect: string): { name: string; host: string } {
  let host = '';
  try { host = new URL(redirect).host; } catch { /* Shown as an unnamed app. */ }
  const known: Record<string, string> = { 'claude.ai': 'Claude', 'claude.com': 'Claude', 'chatgpt.com': 'ChatGPT' };
  return { name: (Object.hasOwn(known, host) && known[host]) || host || 'this app', host: host || 'This app' };
}
