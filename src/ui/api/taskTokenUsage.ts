// Mirrors src/contracts/task_token_usage.odin (task-level token usage,
// REQ-TTU-1). Wire shapes only; the normalizing model is
// components/taskchain/taskTokenUsageModel.ts (REQ-TTU-5).
//
//   GET /api/v1/tasks/{task_id}/token-usage                  -> TaskTokenUsageWire
//   GET /api/v1/task-chains/{id}/token-usage?include=tasks   -> by_task: ChainTaskTokenUsageWire
//
// Work and review are always separate objects; the task total is work + review.
// There is no waiting figure. Usage on no task is the one derived
// "Chain (no task)" figure (no_task), never spread across tasks.

/** Consumption channels; reasoning is a subset of output. */
export interface TaskTokenConsumedWire {
  /** Uncached input. */
  input: number
  cache_read: number
  cache_write: number
  output: number
  reasoning: number
}

/**
 * The chain endpoint's Figures without the per-run members (runs,
 * consumption_runs, legacy_runs, context_tokens, est_tool_tokens,
 * output_tokens), plus cache_share.
 */
export interface TaskTokenFiguresWire {
  /** consumed input + cache_read + cache_write + output, plus legacy context + output (partial). */
  total_tokens: number
  tool_calls: number
  consumed: TaskTokenConsumedWire
  /** Decimal USD with six decimals. */
  cost_usd: number
  cost_source: 'none' | 'estimate' | 'reported' | 'mixed'
  priced_all: boolean
  partial: boolean
  /** cache_read / total_tokens, 0..1. */
  cache_share: number
}

export interface TaskTokenHolderWire {
  agent_instance_id: string
  display_name: string
  figures: TaskTokenFiguresWire
  first_at: string
  last_at: string
  live: boolean
}

/** One reviewer's usage on one attempt (a review round). */
export interface TaskTokenRoundWire {
  attempt_no: number
  figures: TaskTokenFiguresWire
}

/** One reviewing agent over the whole task. */
export interface TaskTokenReviewerWire {
  agent_id: string
  agent_name: string
  figures: TaskTokenFiguresWire
  rounds: TaskTokenRoundWire[]
}

export interface TaskTokenAttemptWorkWire {
  figures: TaskTokenFiguresWire
  holders: TaskTokenHolderWire[]
}

export interface TaskTokenAttemptReviewerWire {
  agent_id: string
  agent_name: string
  figures: TaskTokenFiguresWire
  holders: TaskTokenHolderWire[]
}

export interface TaskTokenAttemptReviewWire {
  figures: TaskTokenFiguresWire
  reviewers: TaskTokenAttemptReviewerWire[]
}

export interface TaskTokenAttemptWire {
  attempt_no: number
  work: TaskTokenAttemptWorkWire
  review: TaskTokenAttemptReviewWire
}

/** data of GET /api/v1/tasks/{task_id}/token-usage. */
export interface TaskTokenUsageWire {
  task_id: string
  chain_id: string
  total: TaskTokenFiguresWire
  work: TaskTokenFiguresWire
  review: TaskTokenFiguresWire
  reviewers: TaskTokenReviewerWire[]
  attempts: TaskTokenAttemptWire[]
}

/** One ticket in a chain's By task view. */
export interface ChainTaskTokenRowWire {
  task_id: string
  title: string
  state: string
  /** Set only when the ticket belongs to another chain than the one that paid for it. */
  task_chain_id?: string
  total: TaskTokenFiguresWire
  work: TaskTokenFiguresWire
  review: TaskTokenFiguresWire
  /** Distinct attempts with usage. */
  attempts: number
}

/** Present only when the By task sum differs from the chain total (total tokens). */
export interface ChainTaskTokenReconciliationWire {
  chain_total: number
  attributed_total: number
  /** Counted per ticket but missing from the chain total after a usage reset. */
  reset_excess: number
  /** A negative Chain (no task) total the guards should prevent (a bug, reported). */
  unexplained: number
}

/** by_task member of the chain token-usage response with ?include=tasks. */
export interface ChainTaskTokenUsageWire {
  tasks: ChainTaskTokenRowWire[]
  work: TaskTokenFiguresWire
  review: TaskTokenFiguresWire
  /** Chain (no task): chain total minus task buckets (plus reset excess). */
  no_task: TaskTokenFiguresWire
  reconciliation?: ChainTaskTokenReconciliationWire
}

/** include= value that adds by_task to the chain token-usage response. */
export const TASK_TOKEN_USAGE_INCLUDE_TASKS = 'tasks'
