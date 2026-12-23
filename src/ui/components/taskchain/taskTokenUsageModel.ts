// Task-level token usage (REQ-TTU-5). Pure logic, no React and no fetch
// (tests: taskTokenUsageModel.test.ts beside this file).
//
// Normalizes the two reads whose wire shapes are mirrored in
// api/taskTokenUsage.ts (src/contracts/task_token_usage.odin):
//   GET /api/v1/tasks/{task_id}/token-usage                -> TaskTokenUsage
//   GET /api/v1/task-chains/{id}/token-usage?include=tasks -> by_task: ChainTaskTokenUsage
//
// Rules the views rely on (plan v4, user decisions):
//   - work and review are always separate figures; the task total is work + review;
//   - there is no waiting figure (waiting-time tokens are in work/review);
//   - usage on no task is the one derived Chain (no task) figure, never spread;
//   - a task from before per-task tracking has no rows and reads as zero
//     (hasData false), with no "before tracking" row;
//   - no_task keeps its sign: a negative value is a hub bug the reader reports
//     (reconciliation.unexplained), so it is shown, not clamped.
import { normalizeCostSource, type CostSource } from '../extension/tokenUsageModel';
import type { ChainTaskTokenUsageWire, TaskTokenUsageWire } from '../../api/taskTokenUsage';

export interface TaskTokenConsumed {
  /** Uncached input. */
  input: number;
  cacheRead: number;
  cacheWrite: number;
  output: number;
  /** Subset of output. */
  reasoning: number;
}

export interface TaskTokenFigures {
  totalTokens: number;
  toolCalls: number;
  consumed: TaskTokenConsumed;
  /** USD; null when no cost is known (cost_source none). */
  costUsd: number | null;
  costSource: CostSource;
  /** false = some tokens had no price, so costUsd is a lower bound. */
  pricedAll: boolean;
  /** Some usage is a legacy context + output figure (no consumption). */
  partial: boolean;
  /** cache_read / total_tokens, 0..1. */
  cacheShare: number;
}

export interface TaskTokenHolder {
  instanceId: string;
  /** Display name, falling back to the instance id. */
  name: string;
  figures: TaskTokenFigures;
  firstAt: string;
  lastAt: string;
  live: boolean;
}

export interface TaskTokenRound {
  attemptNo: number;
  figures: TaskTokenFigures;
}

/** One reviewing agent over the whole task, with its rounds (attempts). */
export interface TaskTokenReviewer {
  agentId: string;
  /** Display name, falling back to the agent id. */
  name: string;
  figures: TaskTokenFigures;
  rounds: TaskTokenRound[];
}

export interface TaskTokenAttemptReviewer {
  agentId: string;
  name: string;
  figures: TaskTokenFigures;
  holders: TaskTokenHolder[];
}

export interface TaskTokenAttempt {
  attemptNo: number;
  /** work + review of this attempt. */
  total: TaskTokenFigures;
  work: { figures: TaskTokenFigures; holders: TaskTokenHolder[] };
  review: { figures: TaskTokenFigures; reviewers: TaskTokenAttemptReviewer[] };
}

export interface TaskTokenUsage {
  taskId: string;
  chainId: string;
  /** Any usage recorded for this task (false for a pre-upgrade or unstarted task). */
  hasData: boolean;
  total: TaskTokenFigures;
  work: TaskTokenFigures;
  review: TaskTokenFigures;
  reviewers: TaskTokenReviewer[];
  /** Ascending attempt_no. */
  attempts: TaskTokenAttempt[];
}

export interface ChainTaskTokenRow {
  taskId: string;
  title: string;
  state: string;
  /** Set only for a ticket of another chain than the one that paid for it. */
  taskChainId: string;
  total: TaskTokenFigures;
  work: TaskTokenFigures;
  review: TaskTokenFigures;
  attempts: number;
}

export interface ChainTaskTokenReconciliation {
  chainTotal: number;
  attributedTotal: number;
  /** Counted per ticket but missing from the chain total after a usage reset. */
  resetExcess: number;
  /** A negative Chain (no task) the guards should prevent: a bug, reported. */
  unexplained: number;
}

export interface ChainTaskTokenUsage {
  /** Total descending, then task id (stable for equal totals). */
  tasks: ChainTaskTokenRow[];
  /** All tickets: the work and review sums. */
  work: TaskTokenFigures;
  review: TaskTokenFigures;
  /** work + review of all tickets. */
  allTasks: TaskTokenFigures;
  /** Chain (no task). */
  noTask: TaskTokenFigures;
  reconciliation: ChainTaskTokenReconciliation | null;
}

export const ZERO_TASK_TOKEN_FIGURES: TaskTokenFigures = Object.freeze({
  totalTokens: 0,
  toolCalls: 0,
  consumed: Object.freeze({ input: 0, cacheRead: 0, cacheWrite: 0, output: 0, reasoning: 0 }) as TaskTokenConsumed,
  costUsd: null,
  costSource: 'none',
  pricedAll: true,
  partial: false,
  cacheShare: 0,
}) as TaskTokenFigures;

function isObject(raw: unknown): raw is Record<string, any> {
  return !!raw && typeof raw === 'object' && !Array.isArray(raw);
}

/** A whole count >= 0 (anything else is 0). */
function count(value: unknown): number {
  return typeof value === 'number' && Number.isFinite(value) && value >= 0 ? Math.floor(value) : 0;
}

/** A whole number that keeps its sign (no_task, reconciliation). */
function signedCount(value: unknown): number {
  return typeof value === 'number' && Number.isFinite(value) ? Math.trunc(value) : 0;
}

function text(value: unknown): string {
  return typeof value === 'string' ? value.trim() : '';
}

function list(value: unknown): unknown[] {
  return Array.isArray(value) ? value : [];
}

/** Unwraps a {data} envelope (cookieJsonFetch already does; tests and raw callers may not). */
function body(raw: unknown, key: string): Record<string, any> | null {
  if (isObject(raw) && isObject(raw.data) && !(key in raw)) return raw.data;
  return isObject(raw) ? raw : null;
}

/**
 * Normalizes one Figures object. signed keeps negative totals (Chain (no task)
 * only); otherwise negatives read as 0 like the chain model.
 */
export function normalizeTaskTokenFigures(raw: unknown, { signed = false }: { signed?: boolean } = {}): TaskTokenFigures {
  if (!isObject(raw)) return { ...ZERO_TASK_TOKEN_FIGURES, consumed: { ...ZERO_TASK_TOKEN_FIGURES.consumed } };
  const n = signed ? signedCount : count;
  const c = isObject(raw.consumed) ? raw.consumed : {};
  const output = n(c.output);
  const consumed: TaskTokenConsumed = {
    input: n(c.input),
    cacheRead: n(c.cache_read),
    cacheWrite: n(c.cache_write),
    output,
    // Reasoning is a subset of output.
    reasoning: signed ? n(c.reasoning) : Math.min(n(c.reasoning), output),
  };
  const costSource = normalizeCostSource(raw.cost_source);
  const cost = typeof raw.cost_usd === 'number' && Number.isFinite(raw.cost_usd) && (signed || raw.cost_usd >= 0) ? raw.cost_usd : null;
  const share = typeof raw.cache_share === 'number' && Number.isFinite(raw.cache_share) ? Math.min(Math.max(raw.cache_share, 0), 1) : 0;
  return {
    totalTokens: n(raw.total_tokens),
    toolCalls: n(raw.tool_calls),
    consumed,
    costUsd: costSource === 'none' ? null : cost,
    costSource,
    pricedAll: typeof raw.priced_all === 'boolean' ? raw.priced_all : true,
    partial: raw.partial === true,
    cacheShare: share,
  };
}

function combineCostSource(a: CostSource, b: CostSource): CostSource {
  if (a === 'none') return b;
  if (b === 'none' || a === b) return a;
  return 'mixed';
}

/**
 * a + b. Used only where the hub sends the parts but not the sum (an attempt's
 * total, All tickets); the cache share is recomputed from the summed channels.
 */
export function addTaskTokenFigures(a: TaskTokenFigures, b: TaskTokenFigures): TaskTokenFigures {
  const totalTokens = a.totalTokens + b.totalTokens;
  const cacheRead = a.consumed.cacheRead + b.consumed.cacheRead;
  const costSource = combineCostSource(a.costSource, b.costSource);
  return {
    totalTokens,
    toolCalls: a.toolCalls + b.toolCalls,
    consumed: {
      input: a.consumed.input + b.consumed.input,
      cacheRead,
      cacheWrite: a.consumed.cacheWrite + b.consumed.cacheWrite,
      output: a.consumed.output + b.consumed.output,
      reasoning: a.consumed.reasoning + b.consumed.reasoning,
    },
    costUsd: costSource === 'none' ? null : (a.costUsd ?? 0) + (b.costUsd ?? 0),
    costSource,
    pricedAll: a.pricedAll && b.pricedAll,
    partial: a.partial || b.partial,
    cacheShare: totalTokens > 0 ? Math.min(Math.max(cacheRead / totalTokens, 0), 1) : 0,
  };
}

function normalizeHolder(raw: unknown): TaskTokenHolder | null {
  if (!isObject(raw)) return null;
  const instanceId = text(raw.agent_instance_id);
  if (!instanceId) return null;
  return {
    instanceId,
    name: text(raw.display_name) || instanceId,
    figures: normalizeTaskTokenFigures(raw.figures),
    firstAt: text(raw.first_at),
    lastAt: text(raw.last_at),
    live: raw.live === true,
  };
}

function holders(raw: unknown): TaskTokenHolder[] {
  return list(raw).map(normalizeHolder).filter((h): h is TaskTokenHolder => h !== null);
}

function attemptNo(raw: unknown): number | null {
  const n = typeof raw === 'number' && Number.isFinite(raw) ? Math.floor(raw) : NaN;
  return n >= 1 ? n : null;
}

function normalizeReviewer(raw: unknown): TaskTokenReviewer | null {
  if (!isObject(raw)) return null;
  const agentId = text(raw.agent_id);
  if (!agentId) return null;
  const rounds = list(raw.rounds)
    .map((r): TaskTokenRound | null => {
      if (!isObject(r)) return null;
      const no = attemptNo(r.attempt_no);
      return no === null ? null : { attemptNo: no, figures: normalizeTaskTokenFigures(r.figures) };
    })
    .filter((r): r is TaskTokenRound => r !== null)
    .sort((a, b) => a.attemptNo - b.attemptNo);
  return { agentId, name: text(raw.agent_name) || agentId, figures: normalizeTaskTokenFigures(raw.figures), rounds };
}

function normalizeAttemptReviewer(raw: unknown): TaskTokenAttemptReviewer | null {
  if (!isObject(raw)) return null;
  const agentId = text(raw.agent_id);
  if (!agentId) return null;
  return { agentId, name: text(raw.agent_name) || agentId, figures: normalizeTaskTokenFigures(raw.figures), holders: holders(raw.holders) };
}

function normalizeAttempt(raw: unknown): TaskTokenAttempt | null {
  if (!isObject(raw)) return null;
  const no = attemptNo(raw.attempt_no);
  if (no === null) return null;
  const w = isObject(raw.work) ? raw.work : {};
  const r = isObject(raw.review) ? raw.review : {};
  const work = { figures: normalizeTaskTokenFigures(w.figures), holders: holders(w.holders) };
  const review = {
    figures: normalizeTaskTokenFigures(r.figures),
    reviewers: list(r.reviewers).map(normalizeAttemptReviewer).filter((x): x is TaskTokenAttemptReviewer => x !== null),
  };
  return { attemptNo: no, total: addTaskTokenFigures(work.figures, review.figures), work, review };
}

/**
 * Normalizes GET /tasks/{id}/token-usage (or its {data} envelope). Returns null
 * only when the payload is unusable; a task with no rows is a zero usage with
 * hasData false (pre-upgrade tasks show 0).
 */
export function normalizeTaskTokenUsage(raw: unknown): TaskTokenUsage | null {
  const b = body(raw, 'task_id') as Partial<TaskTokenUsageWire> | null;
  if (!b) return null;
  const taskId = text(b.task_id);
  if (!taskId) return null;
  const work = normalizeTaskTokenFigures(b.work);
  const review = normalizeTaskTokenFigures(b.review);
  // The hub sends the total; an older/partial payload without it derives work + review.
  const total = isObject(b.total) ? normalizeTaskTokenFigures(b.total) : addTaskTokenFigures(work, review);
  const attempts = list(b.attempts)
    .map(normalizeAttempt)
    .filter((a): a is TaskTokenAttempt => a !== null)
    .sort((a, c) => a.attemptNo - c.attemptNo);
  return {
    taskId,
    chainId: text(b.chain_id),
    hasData: total.totalTokens > 0 || total.toolCalls > 0 || attempts.length > 0,
    total,
    work,
    review,
    reviewers: list(b.reviewers).map(normalizeReviewer).filter((x): x is TaskTokenReviewer => x !== null),
    attempts,
  };
}

function normalizeRow(raw: unknown): ChainTaskTokenRow | null {
  if (!isObject(raw)) return null;
  const taskId = text(raw.task_id);
  if (!taskId) return null;
  const work = normalizeTaskTokenFigures(raw.work);
  const review = normalizeTaskTokenFigures(raw.review);
  return {
    taskId,
    title: text(raw.title),
    state: text(raw.state),
    taskChainId: text(raw.task_chain_id),
    total: isObject(raw.total) ? normalizeTaskTokenFigures(raw.total) : addTaskTokenFigures(work, review),
    work,
    review,
    attempts: count(raw.attempts),
  };
}

function normalizeReconciliation(raw: unknown): ChainTaskTokenReconciliation | null {
  if (!isObject(raw)) return null;
  return {
    chainTotal: signedCount(raw.chain_total),
    attributedTotal: signedCount(raw.attributed_total),
    resetExcess: signedCount(raw.reset_excess),
    unexplained: signedCount(raw.unexplained),
  };
}

/**
 * Normalizes the by_task member. Accepts the member itself, the whole chain
 * token-usage payload (reads its by_task) or its {data} envelope. Returns null
 * when there is no by_task (a hub without REQ-TTU-3, or a read without
 * ?include=tasks): the caller shows the By agent view only.
 */
export function normalizeChainTaskTokenUsage(raw: unknown): ChainTaskTokenUsage | null {
  const outer = body(raw, 'by_task');
  if (!outer) return null;
  const b = (isObject(outer.by_task) ? outer.by_task : ('tasks' in outer || 'no_task' in outer ? outer : null)) as Partial<ChainTaskTokenUsageWire> | null;
  if (!b) return null;
  const tasks = list(b.tasks)
    .map(normalizeRow)
    .filter((r): r is ChainTaskTokenRow => r !== null)
    .sort((a, c) => c.total.totalTokens - a.total.totalTokens || a.taskId.localeCompare(c.taskId));
  const work = normalizeTaskTokenFigures(b.work);
  const review = normalizeTaskTokenFigures(b.review);
  return {
    tasks,
    work,
    review,
    allTasks: addTaskTokenFigures(work, review),
    noTask: normalizeTaskTokenFigures(b.no_task, { signed: true }),
    reconciliation: normalizeReconciliation(b.reconciliation),
  };
}

/**
 * Index of a chain's By task rows by task id, for joining onto the ticket board
 * (one ?include=tasks fetch per chain; plan section 7). A ticket with no row
 * reads as zero via taskTokenRowFor.
 */
export function indexChainTaskTokenRows(usage: ChainTaskTokenUsage | null): Map<string, ChainTaskTokenRow> {
  const out = new Map<string, ChainTaskTokenRow>();
  for (const row of usage?.tasks || []) out.set(row.taskId, row);
  return out;
}

/** The task's By task row, or a zero row when it has no recorded usage. */
export function taskTokenRowFor(index: Map<string, ChainTaskTokenRow>, taskId: string): ChainTaskTokenRow {
  return index.get(taskId) || {
    taskId,
    title: '',
    state: '',
    taskChainId: '',
    total: { ...ZERO_TASK_TOKEN_FIGURES, consumed: { ...ZERO_TASK_TOKEN_FIGURES.consumed } },
    work: { ...ZERO_TASK_TOKEN_FIGURES, consumed: { ...ZERO_TASK_TOKEN_FIGURES.consumed } },
    review: { ...ZERO_TASK_TOKEN_FIGURES, consumed: { ...ZERO_TASK_TOKEN_FIGURES.consumed } },
    attempts: 0,
  };
}

/** Work's share of a work + review split, as a whole % (0 when both are 0). */
export function workShare(work: TaskTokenFigures, review: TaskTokenFigures): number {
  const sum = work.totalTokens + review.totalTokens;
  return sum > 0 ? Math.round((work.totalTokens * 100) / sum) : 0;
}
