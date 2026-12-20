// Attention deck v1: the hub's card-backed attention API.
//
//   GET /api/v1/attention/summary?since=   counts only (the always-visible bar)
//   GET /api/v1/attention?since=&kind=     counts + the cards the deck renders
//
// Both carry the 'Attention' tag. The hub's attention_changed WebSocket event
// names the changed cards, and one small read patches every cached list and count
// (attentionChanges.ts); a gap invalidates the tag instead. Nothing polls. The
// deck upserts its counts into the summary cache, so the bar stays current and
// closing the deck needs no fetch. Opening the deck always revalidates.
//
// kind 'agent_blocker' items are LIVE agent blockers (a provider permission
// prompt, or a prompt detected in the agent terminal) that the hub merges in
// from its in-memory map at read time. They are the only permission-approval
// surface: Allow / Deny call POST /agent-instances/{id}/blockers/{id}/resolve.
import { cookieJsonFetch, customQueryError } from '../cookieFetch';
import { heimdallApi } from '../heimdallApi';
import type { QuestionGroup } from '../../components/chat/multiQuestion';
import { recoverCardPlacement } from '../../services/attention/attentionActions';

export type AttentionRange = '6h' | '24h' | '7d' | 'all';
export type AttentionKind = 'message' | 'task' | 'memory' | 'agent_blocker';
export type AttentionWireKind = AttentionKind | 'approval' | 'automation';
export const ATTENTION_RANGES: readonly AttentionRange[] = ['6h', '24h', '7d', 'all'];

/** total = message + task + memory + approval + automation + agent_blocker (the bar pill); snoozed is separate and never in total. */
export type AttentionCounts = { total: number; older: number; message: number; task: number; memory: number; approval?: number; automation?: number; snoozed: number; agent_blocker: number; assigned?: number };

export type AttentionExcerpt = { author_name: string; body: string; at: string };

export type AttentionTaskDetails = {
  priority: string;
  status: string;
  bridge_id: string;
  assignee_name: string;
  excerpt: AttentionExcerpt | null;
  /** Tickets: why the task needs the user. */
  attention?: 'review' | 'blocked' | 'placement';
  targets?: PlacementTarget[];
  /** review | gate | question | agent_not_running | merge_conflict | budget_exhausted | oscillation | recovery_escalated */
  badge?: string;
  state?: string;
  task_kind?: string;
  attempt_no?: number;
  /** Identity of the block a blocked card shows; sent back with Answer. */
  block_id?: string;
  holder_instance_id?: string;
  /** A review card on a held task (task hold): the verdict still counts; the gate resumes on release. */
  held?: boolean;
  hold_reason?: string;
};

/** Observation supplied by the Hub; zero attempts and empty assignments are valid. */
export type PlacementGuard = {
  expected_attempt: number;
  phase: 'work' | 'review';
  agent_id: string;
  fingerprint: string;
  configuration: string;
  expected_assignment: string;
};
export type PlacementFailure = {
  phase: 'work' | 'review'; agent_id: string; bridge_id: string;
  directory_id: string; source: string; reason: string; message: string;
  provider: string; provider_profile: string; model: string;
  fingerprint: string; configuration: string;
};
export type PlacementTarget = {
  failure: PlacementFailure;
  guard: PlacementGuard;
  bridge_action: 'change_bridge' | 'configure_coordinator';
  bridge_action_label: string; bridge_scope_label: string;
  identity_action: 'change_assignee' | 'change_reviewer';
  identity_action_label: string; identity_scope: 'ticket' | 'chain_fleet';
  fleet_configuration: boolean; affected_task_ids: string[];
};
export type PlacementRecoveryInput = PlacementGuard & {
  action: 'change_bridge' | 'change_assignee' | 'change_reviewer';
  scope: 'ticket' | 'chain_fleet';
  bridge_id?: string;
  replacement_agent_id?: string;
};

export type AttentionMessageDetails = {
  excerpt: AttentionExcerpt;
  options: string[];
  other_unread: number;
};

/** A memory proposal. title/description/body may be vault ciphertext. */
export type AttentionMemoryDetails = {
  type: string;
  title: string;
  description: string;
  body: string;
  expires_at: string;
  proposer_name: string;
};

/** Who/what a memory applies to, by name (names may be ciphertext). [] = all. */
export type AttentionScope = { legacy: boolean; projects: string[]; templates: string[]; agents?: string[] };

/** A live agent blocker (never stored). input is the capped tool input object. */
export type AttentionBlockerDetails = {
  blocker_kind: 'permission' | 'terminal_prompt' | 'startup' | 'boundary_access';
  tool_name: string;
  summary: string;
  input: Record<string, unknown>;
  agent_id: string;
  agent_instance_id: string;
  created_at: string;
  expires_at: string;
};

export type AttentionTaskRefs = {
  chain_id: string; task_id: string; attempt_no?: number; block_id?: string; recovery_path?: string;
  conversation_id?: string; message_id?: string; agent_instance_id?: string;
};
/** chain_id is '' for an instance outside any chain. */
export type AttentionBlockerRefs = { agent_instance_id: string; chain_id: string; blocker_id: string };
export type AttentionMemoryRefs = { memory_id: string; agent_instance_id: string; chain_id: string };
export type AttentionMessageRefs = { conversation_id: string; agent_instance_id: string; message_id: string };

export type AttentionPlanRef = { label: string; task_id: string; attempt_no: number; kind: 'plan' };
export type AttentionOption = { id: string; label: string; hint?: string };
export type AttentionLink = { label: string; ref: string };

/** Assign is recommendation-only, except a Fix card takes over the ticket. */
export type AttentionAssignInput = {
  request_id: string;
  agent_id: string;
  chain_id?: string;
  new_instance?: { bridge_id: string; provider?: string; model?: string; provider_profile?: string };
};

export type AttentionAssignment = {
  request_id: string;
  status: 'assigned' | 'returned' | 'taken_back' | 'stopped' | 'cancelled';
  agent_name: string;
  work_task_id: string;
  /** May be a sealed handoff summary. Use the existing vault display handling. */
  recommendation?: string;
  recommended_option_id?: string;
};

/** Where a card sorts: urgency rank, sort time, card id. */
export type AttentionOrder = [rank: number, at: string, cardId: string];

type AttentionItemBase = {
  /** Light items: urgency rank and sort time. */
  order?: [rank: number, at: string];
  assignment?: AttentionAssignment;
  type?: 'approve' | 'answer' | 'allow' | 'fix';
  headline?: string;
  sealed_title?: string;
  gist?: string[];
  options?: AttentionOption[];
  /** The option the asking agent, or the agent the card was assigned to, recommends. */
  recommended?: string;
  /** The options are the hub's fix buttons (retry, start, open, cancel), not an agent's answers. */
  hub_options?: boolean;
  /** Why the agent of a fix card did not start: one line of plain text. */
  launch_error?: string;
  links?: AttentionLink[];
  shots?: string[];
  /** The ask has a Markdown body, read on its own for the shown card (getAttentionBody). */
  has_body?: boolean;
  /** What the card asks now: a new attempt or block changes it. */
  request_key?: string;
  plan_refs?: AttentionPlanRef[];
  plan_count?: number;
  plan_stale?: boolean;
  tool_input_preview?: string;
  tool_input_preview_incomplete?: boolean;
  /** Light view of a boundary_access blocker: what the sandbox asks to reach (target is vault text). */
  boundary?: { resource: string; target_sealed: string };
  link_task_chains?: Record<string, string>;
  memory_group?: string;
  card_id: string;
  provider: string;
  reason: string;
  urgency: 'error' | 'warn' | 'info';
  status: string;
  /** In the Snoozed tab: its snooze is still running (snooze_until '' = until woken). */
  snoozed: boolean;
  snooze_until: string;
  attention_since: string;
  /** May be vault ciphertext; render through the vault helpers. */
  title: string;
  rationale: string;
  primary_op: string | null;
  /** Existing chat-group payload. Human text is vault-sealed. */
  question_group?: QuestionGroup;
  /** Original metadata indexes and labels, with the same vault rules as chat. */
  question_options?: { id: string; label: string }[];
  operations: Array<{ op: string; label?: string }>;
  context: { chain_id?: string; chain_title: string; agent_name: string; project_name: string; scope?: AttentionScope };
};

export type AttentionTaskItem = AttentionItemBase & { kind: 'task'; details: AttentionTaskDetails; action_refs: AttentionTaskRefs };
export type AttentionMessageItem = AttentionItemBase & { kind: 'message'; details: AttentionMessageDetails; action_refs: AttentionMessageRefs };
export type AttentionMemoryItem = AttentionItemBase & { kind: 'memory'; details: AttentionMemoryDetails; action_refs: AttentionMemoryRefs };
export type AttentionBlockerItem = AttentionItemBase & { kind: 'agent_blocker'; details: AttentionBlockerDetails; action_refs: AttentionBlockerRefs };
export type AttentionApprovalItem = AttentionItemBase & {
  kind: 'approval';
  operation_labels?: string[];
  details: Record<string, unknown>;
  action_refs: { chain_id?: string; task_id?: string; agent_instance_id?: string };
};
/** An automation whose deliveries to its target keep failing (start_failed, no_answer or wake_stuck). */
export type AttentionAutomationDetails = {
  attention: 'automation_delivery';
  action_id: string;
  action_name: string;
  target_kind: string;
  target_instance_id: string;
  target_name: string;
  /** start_failed | no_answer | wake_stuck */
  reason: string;
  reason_text: string;
  since: string;
};
/**
 * One card per automation and target while its deliveries keep failing. Its
 * agent.start operation (offered only while the target is stopped) starts the
 * target; a later delivered run resolves it. agent_instance_id is '' when the
 * failed delivery never reached an instance.
 */
export type AttentionAutomationItem = AttentionItemBase & {
  kind: 'automation';
  details: Partial<AttentionAutomationDetails>;
  action_refs: { action_id: string; agent_instance_id: string };
};
type LegacyAttentionItem = AttentionTaskItem | AttentionMessageItem | AttentionMemoryItem | AttentionBlockerItem;
export type AttentionItem = LegacyAttentionItem | AttentionApprovalItem | AttentionAutomationItem;
export type AttentionWireItem = AttentionItem;

/** epoch and version: the announced change this is at least as new as (absent from an older hub). */
export type AttentionSummary = { since: AttentionRange; counts: AttentionCounts; epoch?: string; version?: number };
export type AttentionResult = AttentionSummary & {
  items: AttentionItem[];
  nextCursor: string;
  restartRequired: boolean;
  /** With nextCursor: where the loaded pages end. */
  after?: AttentionOrder;
  /** Hub revision the loaded pages were patched to; sent with the next cursor. */
  revision?: number;
  /** When the counts were read. */
  readAt: number;
};
export type AttentionPageArgs = {
  since: AttentionRange;
  kind?: AttentionWireKind | 'snoozed' | 'assigned';
  view?: 'light';
  chainId?: string;
  instanceId?: string;
  cursor?: string;
  revision?: number;
};

export const EMPTY_ATTENTION_COUNTS: AttentionCounts = { total: 0, older: 0, message: 0, task: 0, memory: 0, snoozed: 0, agent_blocker: 0 };
const EMPTY_COUNTS = EMPTY_ATTENTION_COUNTS;

export function normalizeAttentionCounts(raw: any): AttentionCounts {
  const n = (v: any) => (typeof v === 'number' && Number.isFinite(v) && v > 0 ? Math.floor(v) : 0);
  if (!raw || typeof raw !== 'object') return { ...EMPTY_COUNTS };
  return { total: n(raw.total), older: n(raw.older), message: n(raw.message), task: n(raw.task), memory: n(raw.memory), ...(raw.approval === undefined ? {} : { approval: n(raw.approval) }), ...(raw.automation === undefined ? {} : { automation: n(raw.automation) }), snoozed: n(raw.snoozed), agent_blocker: n(raw.agent_blocker), ...(raw.assigned === undefined ? {} : { assigned: n(raw.assigned) }) };
}

/** Legacy callers omit action cards and automation alerts until they render the shared card component. */
export function normalizeAttentionItems(raw: any, includeApprovals: true): AttentionWireItem[];
export function normalizeAttentionItems(raw: any, includeApprovals?: false): LegacyAttentionItem[];
export function normalizeAttentionItems(raw: any, includeApprovals = false): AttentionWireItem[] {
  if (!Array.isArray(raw)) return [];
  return raw
    .filter((item: any) =>
      item && typeof item.card_id === 'string' && (item.kind === 'task' || item.kind === 'message' || item.kind === 'memory' || (includeApprovals && (item.kind === 'approval' || item.kind === 'automation')) || item.kind === 'agent_blocker') &&
      item.action_refs && typeof item.action_refs === 'object')
    .map((item: any) => ({ ...item, context: item.context ?? {}, details: item.details ?? {}, operations: item.operations ?? [], snoozed: item.snoozed === true, snooze_until: typeof item.snooze_until === 'string' ? item.snooze_until : '' }));
}

function attentionQuery(path: string, { since, kind, view, chainId, instanceId, cursor, revision }: AttentionPageArgs) {
  const params = new URLSearchParams({ since });
  if (kind) params.set('kind', kind);
  if (view) params.set('view', view);
  if (chainId) params.set('chain_id', chainId);
  if (instanceId) params.set('agent_instance_id', instanceId);
  if (cursor) params.set('cursor', cursor);
  if (cursor && revision) params.set('revision', String(revision));
  return cookieJsonFetch(`${path}?${params.toString()}`);
}

// The newest change the hub announced. A read that started before the event may
// answer with older state after it, and must not replace what the event already
// patched in: it is read again. A read that a burst keeps overtaking is bounded,
// and followed by a full refetch (refetchIfBehind).
const READ_ATTEMPTS = 4;
const REFETCH_DELAY_MS = 300;
let announced: { epoch: string; version: number } | null = null;

export function announceAttentionVersion(epoch: string, version: number): void {
  if (announced?.epoch !== epoch || announced.version < version) announced = { epoch, version };
}

export function forgetAttentionVersion(): void {
  announced = null;
}

function isBehind(data: AttentionSummary): boolean {
  return Boolean(announced && data.epoch === announced.epoch && data.version !== undefined && data.version < announced.version);
}

async function readCurrent<T extends AttentionSummary>(read: () => Promise<T>): Promise<{ data: T; meta: { behind: boolean } }> {
  let data = await read();
  for (let tries = 1; tries < READ_ATTEMPTS && isBehind(data); tries += 1) data = await read();
  return { data, meta: { behind: isBehind(data) } };
}

async function refetchIfBehind(dispatch: any, queryFulfilled: Promise<{ meta: unknown }>): Promise<void> {
  try {
    const { meta } = await queryFulfilled;
    if ((meta as { behind?: boolean } | undefined)?.behind) setTimeout(() => dispatch(heimdallApi.util.invalidateTags([{ type: 'Attention', id: 'ALL' }])), REFETCH_DELAY_MS);
  } catch { /* the query reports its own error */ }
}

function readVersion(data: any): Pick<AttentionSummary, 'epoch' | 'version'> {
  return typeof data?.epoch === 'string' && Number.isSafeInteger(data.version) ? { epoch: data.epoch, version: data.version } : {};
}

async function readAttentionPage(args: AttentionPageArgs): Promise<AttentionResult> {
  const data = await attentionQuery('/attention', args);
  const nextCursor = typeof data?.next_cursor === 'string' ? data.next_cursor : '';
  const last = Array.isArray(data?.items) ? data.items.at(-1) : undefined;
  return {
    since: args.since,
    counts: normalizeAttentionCounts(data?.counts),
    ...readVersion(data),
    items: args.view === 'light' ? normalizeAttentionItems(data?.items, true) : normalizeAttentionItems(data?.items),
    nextCursor,
    ...(nextCursor && Array.isArray(last?.order) ? { after: [last.order[0], last.order[1], last.card_id] as AttentionOrder } : {}),
    restartRequired: data?.restart_required === true,
    readAt: Date.now(),
  };
}

/** Placement observations stay off the light list and are loaded only on a ticket. */
async function readTicketPlacement(chainId: string, taskId: string): Promise<AttentionTaskItem | null> {
  if (!chainId || !taskId) return null;
  for (let attempt = 0; attempt < 2; ++attempt) {
    let cursor = '';
    const visited = new Set<string>();
    do {
      const page = await readAttentionPage({ since: 'all', kind: 'task', chainId, cursor });
      if (page.restartRequired) break;
      const item = page.items.find((row): row is AttentionTaskItem =>
        row.kind === 'task' && row.action_refs.task_id === taskId && row.details.attention === 'placement');
      if (item) return item;
      cursor = page.nextCursor;
      if (!cursor) return null;
      if (visited.has(cursor)) throw new Error('Placement page did not advance');
      visited.add(cursor);
    } while (cursor);
  }
  throw new Error('Placement changed while loading');
}

export const attentionApi = heimdallApi.injectEndpoints({
  endpoints: (build) => ({
    recoverPlacement: build.mutation<any, { cardId: string; chainId: string; taskId: string; input: PlacementRecoveryInput }>({
      queryFn: async ({ cardId, input }) => {
        try { return { data: await recoverCardPlacement(cardId, input) }; }
        catch (error) { return { error: customQueryError(error) as any }; }
      },
      // Conflicts also reconcile the source card. Never optimistically hide a
      // task: its independent review/question/Start cards must survive.
      invalidatesTags: (_result, _error, { chainId, taskId }) => [
        { type: 'Attention' as const, id: 'ALL' },
        { type: 'Task' as const, id: taskId },
        { type: 'TaskChainFleets' as const, id: chainId },
        { type: 'ChainTasks' as const, id: chainId },
        { type: 'Chain' as const, id: chainId },
      ],
    }),
    getAttentionSummary: build.query<AttentionSummary, { since: AttentionRange }>({
      queryFn: async ({ since }) => {
        try {
          return await readCurrent(async () => {
            const data = await attentionQuery('/attention/summary', { since });
            return { since: (data?.since || since) as AttentionRange, counts: normalizeAttentionCounts(data?.counts), ...readVersion(data) };
          });
        } catch (error) {
          return { error: customQueryError(error) as any };
        }
      },
      providesTags: [{ type: 'Attention' as const, id: 'ALL' }],
      onQueryStarted: (_args, { dispatch, queryFulfilled }) => refetchIfBehind(dispatch, queryFulfilled),
      // Paused while the deck is open (the deck's counts are upserted here
      // instead), so the cached value must outlive that pause.
      keepUnusedDataFor: 3600,
    }),
    getAttention: build.query<AttentionResult, AttentionPageArgs>({
      queryFn: async (args) => {
        try { return args.cursor ? { data: await readAttentionPage(args) } : await readCurrent(() => readAttentionPage(args)); }
        catch (error) { return { error: customQueryError(error) as any }; }
      },
      onQueryStarted: (_args, { dispatch, queryFulfilled }) => refetchIfBehind(dispatch, queryFulfilled),
      // Full-detail lists are refetched, not patched, when their kind changes.
      providesTags: (_result, _error, { view, kind }) => [
        { type: 'Attention' as const, id: 'ALL' },
        ...(view === 'light' ? [] : [{ type: 'Attention' as const, id: `DETAIL:${kind ?? 'any'}` }]),
      ],
    }),
    /** The Markdown body of one card's ask. Fixed for its request, so nothing invalidates it; a newer request has its own key. */
    getAttentionBody: build.query<string, { cardId: string; requestKey: string }>({
      queryFn: async ({ cardId, requestKey }) => {
        try {
          const data = await cookieJsonFetch(`/attention/${encodeURIComponent(cardId)}/body?${new URLSearchParams({ request_key: requestKey })}`);
          return { data: data?.request_key === requestKey && typeof data.body === 'string' ? data.body : '' };
        } catch (error) {
          return { error: customQueryError(error) as any };
        }
      },
    }),
    getTicketPlacement: build.query<AttentionTaskItem | null, { chainId: string; taskId: string }>({
      queryFn: async ({ chainId, taskId }) => {
        try { return { data: await readTicketPlacement(chainId, taskId) }; }
        catch (error) { return { error: customQueryError(error) as any }; }
      },
      providesTags: (_result, _error, { taskId }) => [{ type: 'Task', id: taskId }, { type: 'Attention', id: 'ALL' }, { type: 'Attention', id: 'DETAIL:task' }],
    }),
  }),
});

export const { useGetAttentionSummaryQuery, useGetAttentionQuery, useGetAttentionBodyQuery, useGetTicketPlacementQuery, useRecoverPlacementMutation } = attentionApi;
