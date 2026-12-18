// Sandboxed agents (docs/specs/sandboxed-agents.md): audit timeline wire model and
// the "full machine access" / "sandboxed" execution badge. Pure, so testable.

export type SandboxEventKind =
  | 'spawn' | 'ready' | 'stop' | 'checkpoint' | 'egress_allow' | 'egress_deny'
  | 'capability_refused' | 'search' | 'limit_hit' | 'launch_failed';

export type SandboxEvent = {
  id: number;
  bridgeId: string;
  chainId: string;
  projectId: string;
  kind: SandboxEventKind | string;
  decision: string;
  /** vault:v2 sealed (or empty); decrypt at render time with the user's key. */
  detail: string;
  count: number;
  tsMs: number;
};

export function normalizeSandboxEvents(raw: unknown): SandboxEvent[] {
  if (!Array.isArray(raw)) return [];
  return raw.map((e: any) => ({
    id: Number(e?.id) || 0,
    bridgeId: String(e?.bridge_id ?? ''),
    chainId: String(e?.chain_id ?? ''),
    projectId: String(e?.project_id ?? ''),
    kind: String(e?.kind ?? ''),
    decision: String(e?.decision ?? ''),
    // Never surface a plaintext detail that slipped through: only sealed tokens pass.
    detail: typeof e?.detail === 'string' && e.detail.startsWith('vault:v2:') ? e.detail : '',
    count: Math.max(1, Number(e?.count) || 1),
    tsMs: Number(e?.ts_ms) || 0,
  }));
}

const KIND_LABELS: Record<string, { label: string; tone: 'neutral' | 'success' | 'warning' | 'danger' }> = {
  spawn: { label: 'Box started', tone: 'neutral' },
  ready: { label: 'Agent ready', tone: 'success' },
  stop: { label: 'Box stopped', tone: 'neutral' },
  checkpoint: { label: 'Work checkpointed', tone: 'neutral' },
  egress_allow: { label: 'Network allowed', tone: 'neutral' },
  egress_deny: { label: 'Network blocked', tone: 'warning' },
  capability_refused: { label: 'Action refused', tone: 'warning' },
  search: { label: 'Searched project', tone: 'neutral' },
  limit_hit: { label: 'Resource limit hit', tone: 'danger' },
  launch_failed: { label: 'Launch failed', tone: 'danger' },
};

export function sandboxEventLabel(kind: string): { label: string; tone: 'neutral' | 'success' | 'warning' | 'danger' } {
  return KIND_LABELS[kind] ?? { label: kind || 'Event', tone: 'neutral' };
}

export type ExecutionBadge = { kind: 'host' | 'sandbox'; label: string; tooltip: string };

/**
 * The execution badge for a chain: its explicit mode wins, else the project's.
 * Host mode is always badged so "full machine access" is never invisible.
 */
export function executionModeBadge(chainMode: string | undefined, projectMode: string | undefined): ExecutionBadge {
  const resolved = chainMode === 'host' || chainMode === 'sandbox' ? chainMode : projectMode === 'sandbox' ? 'sandbox' : 'host';
  if (resolved === 'sandbox') {
    return { kind: 'sandbox', label: 'Sandboxed', tooltip: 'Agents in this chain run in a sandbox: no network except allowed hosts, no access to your files outside the task.' };
  }
  return { kind: 'host', label: 'Full machine access', tooltip: 'Agents in this chain run directly on the bridge machine with your user’s access. Switch the chain or project to sandbox mode to contain them.' };
}
