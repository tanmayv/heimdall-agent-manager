// EMB-5 (REQ-EMB-6/7): the per-bridge "Semantic search" switch on
// Settings → Bridges → <bridge>. Pure helpers so the wording and the On/Off
// payloads are tested without a DOM. The bridge reply shape is
// contracts.Bridge_Embedding_Result (GET/PUT /bridges/{id}/fleet/embedding).

export type EmbeddingSelection = { tier: string; model: string; idle_only: boolean };
export type EmbeddingModel = { id: string; tier: string; dims: number; bytes: number };
export type SemanticState = 'off' | 'downloading' | 'waiting' | 'building' | 'ready' | 'unsupported' | 'error';
export type SemanticTone = 'neutral' | 'info' | 'success' | 'warning' | 'danger';

export interface EmbeddingReply {
  config: EmbeddingSelection;
  /** Legacy word: disabled | locked | unsupported | pending | busy | ready | unavailable. */
  status: string;
  models: EmbeddingModel[];
  /** EMB-4 fields; absent on bridges older than EMB-4. */
  state?: string;
  last_error?: string;
  download_bytes?: number;
  download_total?: number;
  vectors_built?: number;
  vectors_total?: number;
  worker?: string;
  worker_version?: string;
}

/** The tier the On switch selects (REQ-EMB-6). */
export const SEMANTIC_ON_TIER = 'small';

export function parseEmbeddingReply(reply: unknown): EmbeddingReply {
  const data = ((reply as { data?: unknown })?.data ?? reply) as EmbeddingReply | undefined;
  if (!data?.config || typeof data.config.tier !== 'string' || !Array.isArray(data.models)) {
    throw new Error('Bridge did not report its semantic search setting');
  }
  return data;
}

export function semanticEnabled(config: EmbeddingSelection | undefined): boolean {
  return !!config && config.tier !== '' && config.tier !== 'none';
}

const STATES: SemanticState[] = ['off', 'downloading', 'waiting', 'building', 'ready', 'unsupported', 'error'];

/** EMB-4 state, or the closest state for a bridge that only sends the legacy word. */
export function semanticState(reply: EmbeddingReply): SemanticState {
  if (STATES.includes(reply.state as SemanticState)) return reply.state as SemanticState;
  if (!semanticEnabled(reply.config)) return 'off';
  switch (reply.status) {
    case 'ready': return 'ready';
    case 'unsupported': return 'unsupported';
    case 'unavailable': return 'error';
    default: return 'building';
  }
}

const MB = 1_000_000;
const count = (n: number) => Math.max(0, Math.round(n)).toLocaleString('en-US');
/** Whole megabytes, as the brief writes them: 24,808,576 bytes is "25 MB". */
export function formatMegabytes(bytes: number): string {
  return `${count(Math.round(Math.max(0, bytes) / MB))} MB`;
}

export interface SemanticStatus {
  state: SemanticState;
  tone: SemanticTone;
  /** The status in words; never only a colour. */
  text: string;
  /** 0–100 when there is measurable progress. */
  progress?: number;
}

/** Status in words from the EMB-4 fields (REQ-EMB-6). */
export function semanticStatus(reply: EmbeddingReply): SemanticStatus {
  const state = semanticState(reply);
  const pct = (done = 0, total = 0) => total > 0 ? Math.min(100, Math.max(0, Math.round((done / total) * 100))) : undefined;
  switch (state) {
    case 'off':
      return { state, tone: 'neutral', text: 'Off. Search uses keywords only.' };
    case 'downloading': {
      const total = reply.download_total || 0;
      const bytes = reply.download_bytes || 0;
      return { state, tone: 'info', text: total > 0 ? `Downloading model ${formatMegabytes(bytes)} / ${formatMegabytes(total)}` : 'Downloading model',
        progress: pct(bytes, total) };
    }
    case 'waiting': {
      // Idle-only holds the vector pass while agents run (the download never waits).
      const total = reply.vectors_total || 0;
      const built = reply.vectors_built || 0;
      const counts = total > 0 ? ` ${count(built)} / ${count(total)} vectors built.` : '';
      return { state, tone: 'info', text: `Waiting for agents to finish.${counts} Vectors build when no agent is running, or after 24 hours.`,
        progress: pct(built, total) };
    }
    case 'building': {
      const total = reply.vectors_total || 0;
      const built = reply.vectors_built || 0;
      const base = total > 0 ? `Building vectors ${count(built)} / ${count(total)}` : 'Building vectors';
      return { state, tone: 'info', text: reply.status === 'locked' ? `${base}. Waiting for the vault to unlock.` : base, progress: pct(built, total) };
    }
    case 'ready':
      return { state, tone: 'success', text: 'Ready. Search ranks results by meaning and keywords.' };
    case 'unsupported':
      return { state, tone: 'warning', text: reply.last_error || 'Not available on this bridge. Search uses keywords only.' };
    case 'error':
      return { state, tone: 'danger', text: reply.last_error || 'Semantic search failed. Search uses keywords only.' };
  }
}

/** Only fields of the bridge row this module reads. */
export interface SemanticBridgeFacts { machine_os?: string; os?: string; target?: string }

/**
 * REQ-EMB-7: platforms without a worker. Known from the bridge row, so the
 * switch is disabled with the reason even while semantic search is off (the
 * bridge only reports `unsupported` for a configured tier).
 */
export function semanticPlatformUnsupported(bridge: SemanticBridgeFacts): string {
  const text = `${bridge.machine_os || bridge.os || ''} ${bridge.target || ''}`.toLowerCase();
  if (/termux|android/.test(text)) return 'Semantic search is not available on Termux or Android bridges. Search uses keywords only.';
  if (/windows|win32|mingw|msys/.test(text)) return 'Semantic search is not available on Windows bridges yet. Search uses keywords only.';
  return '';
}

/**
 * Idle-only suggestion by host type: a personal computer (macOS, or the
 * desktop app's own bridge) builds vectors only when idle so it never competes
 * with the person using it; other hosts (Linux servers) build right away.
 */
export function suggestedIdleOnly(bridge: SemanticBridgeFacts, thisMachine: boolean): boolean {
  if (thisMachine) return true;
  return /darwin|mac/.test(`${bridge.machine_os || bridge.os || ''} ${bridge.target || ''}`.toLowerCase());
}

/** PUT body for the switch (REQ-EMB-6: On is the small tier). */
export function semanticSwitchBody(on: boolean, idleOnly: boolean): EmbeddingSelection {
  return on ? { tier: SEMANTIC_ON_TIER, model: '', idle_only: idleOnly } : { tier: 'none', model: '', idle_only: idleOnly };
}

/** The model the current setting uses, for Details. */
export function selectedModel(reply: EmbeddingReply): EmbeddingModel | undefined {
  if (!semanticEnabled(reply.config)) return undefined;
  return reply.models.find((m) => m.id === reply.config.model) || reply.models.find((m) => m.tier === reply.config.tier);
}

/** Keep polling while the bridge is still working toward Ready. */
export function semanticStillWorking(state: SemanticState): boolean {
  return state === 'downloading' || state === 'waiting' || state === 'building';
}

/** One thing the bridge needs before semantic search can run. */
export interface SemanticRequirement {
  id: 'online' | 'platform' | 'worker' | 'vault' | 'download';
  /** true: in place; false: the user must act; undefined: not known yet (shown as information). */
  met?: boolean;
  text: string;
}

/**
 * What turning semantic search on needs, in words the user can act on. Facts
 * the page cannot know until the switch is on (the worker, the vault) stay
 * informational until the bridge reports them.
 */
export function semanticRequirements({ online, platformReason, reply }: {
  online: boolean; platformReason: string; reply?: EmbeddingReply;
}): SemanticRequirement[] {
  const on = semanticEnabled(reply?.config);
  const state = reply ? semanticState(reply) : undefined;
  const small = reply?.models.find((m) => m.tier === SEMANTIC_ON_TIER);
  const workerMissing = on && state === 'unsupported' && !platformReason;
  return [
    online
      ? { id: 'online', met: true, text: 'This bridge is connected.' }
      : { id: 'online', met: false, text: 'Connect this bridge: start ham-bridge on its machine.' },
    platformReason
      ? { id: 'platform', met: false, text: 'Needs a Linux or macOS bridge. Windows, Termux and Android bridges are not supported yet.' }
      : { id: 'platform', met: true, text: 'Runs on Linux and macOS bridges.' },
    workerMissing
      ? { id: 'worker', met: false, text: 'Update this bridge. Its release must include the ham-embedding worker next to ham-bridge.' }
      : { id: 'worker', met: on && !!reply?.worker ? true : undefined, text: 'Uses the ham-embedding worker that ships with ham-bridge.' },
    reply?.status === 'locked'
      ? { id: 'vault', met: false, text: 'Unlock this bridge\'s vault. Vectors are stored encrypted and wait until it is unlocked.' }
      : { id: 'vault', met: on && state === 'ready' ? true : undefined, text: 'Needs this bridge\'s vault unlocked, because vectors are stored encrypted.' },
    // Building or Ready means the weights passed their pin; an error may be a bad download.
    { id: 'download', met: on && (state === 'building' || state === 'ready') && (reply?.download_bytes ?? 0) > 0 && reply?.download_bytes === reply?.download_total ? true : undefined,
      text: `Downloads ${small ? `the ${small.id} model (${formatMegabytes(small.bytes)})` : 'a small model'} once, the first time you turn it on.` },
  ];
}
