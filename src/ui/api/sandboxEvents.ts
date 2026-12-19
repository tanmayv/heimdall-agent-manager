// Sandboxed agents (docs/specs/sandboxed-agents.md): audit timeline wire model and
// the "full machine access" / "sandboxed" execution badge. Pure, so testable.

export type SandboxEventKind =
  | 'spawn' | 'ready' | 'stop' | 'checkpoint' | 'egress_allow' | 'egress_deny'
  | 'capability_refused' | 'search' | 'limit_hit' | 'launch_failed' | 'boundary_access';

/** boundary_access rows carry one of these decisions (§5.12). */
export type SandboxEventDecision = '' | 'allow' | 'deny' | 'refused' | 'unavailable' | 'ok' | 'failed' | 'killed' | 'timeout' | 'asked' | 'revoked';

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
  boundary_access: { label: 'Access request', tone: 'neutral' },
};

/** A boundary_access row is labelled by what happened to the request. */
const BOUNDARY_DECISION_LABELS: Record<string, { label: string; tone: 'neutral' | 'success' | 'warning' | 'danger' }> = {
  asked: { label: 'Access requested', tone: 'neutral' },
  allow: { label: 'Access allowed', tone: 'success' },
  deny: { label: 'Access denied', tone: 'warning' },
  timeout: { label: 'Access request timed out', tone: 'warning' },
  revoked: { label: 'Access revoked', tone: 'warning' },
};

export function sandboxEventLabel(kind: string, decision = ''): { label: string; tone: 'neutral' | 'success' | 'warning' | 'danger' } {
  if (kind === 'boundary_access' && BOUNDARY_DECISION_LABELS[decision]) return BOUNDARY_DECISION_LABELS[decision];
  return KIND_LABELS[kind] ?? { label: kind || 'Event', tone: 'neutral' };
}

export type LaunchMode = 'host' | 'sandbox';

/** The hub reports the instance's recorded launch mode; anything else is unknown. */
export function normalizeLaunchMode(raw: unknown): LaunchMode | null {
  return raw === 'host' || raw === 'sandbox' ? raw : null;
}

/**
 * A decrypted detail is the bridge's typed wrapper
 * `{"type":"sandbox_event_detail","kind":<event kind>,"detail":<text>}`. Only
 * that shape, for the same kind as the event row, is shown: a sealed value
 * lifted from another record (or another event) renders nothing.
 */
export function parseSandboxDetail(decrypted: string, kind: string): string | null {
  let parsed: any;
  try { parsed = JSON.parse(decrypted); } catch { return null; }
  if (!parsed || typeof parsed !== 'object' || Array.isArray(parsed)) return null;
  if (parsed.type !== 'sandbox_event_detail' || parsed.kind !== kind) return null;
  return typeof parsed.detail === 'string' && parsed.detail !== '' ? parsed.detail : null;
}

export type ExecutionBadge = { kind: LaunchMode; label: string; tooltip: string };

/**
 * The execution badge for one agent instance, from the mode it was actually
 * launched in (not the chain's setting: a coordinator in a sandbox chain still
 * runs on the host). Host is always badged so "full machine access" is never
 * invisible.
 */
export function executionModeBadge(launchMode: LaunchMode): ExecutionBadge {
  if (launchMode === 'sandbox') {
    return { kind: 'sandbox', label: 'Sandboxed', tooltip: 'This agent runs in a sandbox: no network except allowed hosts, no access to your files outside the task.' };
  }
  return { kind: 'host', label: 'Full machine access', tooltip: 'This agent runs directly on the bridge machine with your user’s access. Set the chain or project to sandbox mode to contain its workers.' };
}
