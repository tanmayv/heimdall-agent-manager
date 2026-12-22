// Ticket wire types (M2). Mirrors Simple_Task_Wire / Task_Detail_Wire in
// src/hub/transport/http/taskchain_handlers.odin. Legacy fields (status, votes,
// allowed_transitions, …) stay optional so the M4 board rework can drop them
// without a flag day. `brief` and `blocked_on` are stored verbatim by the hub —
// keep them loose on purpose.

export type TaskState = 'draft' | 'ready' | 'in_progress' | 'in_review' | 'blocked' | 'done' | 'cancelled' | string;

export interface TaskBriefBudgetWire {
  max_attempts?: number;
  hard_deadline?: string;
}

export interface TaskBriefWire {
  goal?: string;
  acceptance?: string[];
  inputs?: unknown[];
  /** Reviewer agent ids of this task, optionally the literal 'user' (REQ-SCHED-4). */
  reviewers?: string[];
  /** Required agent id that works the task (REQ-SCHED-3). */
  assignee?: string;
  /** Optional per-reviewer notes: reviewer agent id -> what to check. */
  review_focus?: Record<string, string>;
  budget?: TaskBriefBudgetWire;
  output?: Record<string, unknown>;
  [extra: string]: unknown;
}

export interface TaskBlockedOnWire {
  kind?: string;
  ref?: string;
  reason?: string;
  [extra: string]: unknown;
}

export interface TaskLeaseWire {
  /** Missing only on legacy records; current Hub sends the durable claim phase. */
  phase?: "active" | "waiting";
  lease_id: string;
  kind: string;
  holder_instance_id: string;
  attempt_no: number;
  bridge_id: string;
  granted_at: string;
  confirmed_at: string;
  expires_at: string;
  hard_deadline_at: string;
  delivery: string;
}

/** One reviewer's verdict on the task's current attempt. */
export interface TaskReviewWire {
  /** Agent id of an agent/coordinator reviewer, or 'user' for you. */
  reviewer: string;
  reviewer_kind: string;
  reviewer_instance_id: string;
  verdict: 'approve' | 'request_changes' | string;
  created_at: string;
}

export interface TaskWire {

  requirements?: {
    revision: number;
    submitted_revision: number;
    submitted_head: string;
    checkpoint_required: boolean;
    acknowledgements: Array<{ lease_id: string; holder_instance_id: string; revision: number; pending: boolean }>;
    history: string;
    history_truncated: boolean;
  };
  /** Where a done task's worktree branch is (Tickets F5). */
  merge?: { state: 'none' | 'pending' | 'merged' | 'conflict' | 'failed'; detail?: string; head?: string };
  task_id: string;
  chain_id: string;
  title: string;
  description?: string;
  publish_state: string;
  state: TaskState;
  kind: string;
  priority: string;
  attempt_no: number;
  /**
   * Review binding of the in-review attempt on `?view=summary` rows, which omit
   * `requirements`: the requirements revision and VCS head it was submitted
   * with. Absent on other states, and absent `submitted_head` means no head.
   */
  submitted_revision?: number;
  submitted_head?: string;
  bridge_id: string;
  brief: TaskBriefWire | null;
  blocked_on: TaskBlockedOnWire | null;
  requires_user_approval: boolean;
  /** Lean projection used to classify the user review gate without review rows. */
  user_approved?: boolean;
  ready_since: string;
  workflow_run_id?: string;
  workflow_execution_no?: number;
  stage_key?: string;
  stage_index?: number;
  blocked?: boolean;
  unblocks_dependents?: boolean;
  depends_on?: string[];
  comment_summary?: {
    count: number;
    last_comment_at: string;
    last_comment_author_agent_instance_id: string;
    last_comment_preview: string;
  };
  leases?: TaskLeaseWire[];
  reviews?: TaskReviewWire[];
  created_at?: string;
  updated_at?: string;
  started_at?: string;
  completed_at?: string;
  // ---- legacy (pre-v2) fields, optional until M4 removes their readers ----
  status?: string;
  assignee_ref?: any;
  reviewer_refs?: any[];
  votes?: any[];
  participants?: any[];
  allowed_transitions?: string[];
  allowed_actions?: string[];
  next_states?: string[];
  not_actionable_reason?: string;
  acceptance_criteria?: string;
  [extra: string]: unknown;
}

// 422 `brief_incomplete` details from POST …/publish (task or chain).
export interface BriefIncompleteDetails {
  code: 'brief_incomplete';
  tasks: Array<{ task_id: string; missing: string[] }>;
}


// GET /task-chains/{id}/tasks?view=summary. Current claims only, not leases or
// review history. The opened task loads those independently.
export interface TaskListSummaryWire extends Pick<TaskWire,
  'task_id' | 'chain_id' | 'title' | 'state' | 'priority' | 'publish_state' | 'kind' | 'depends_on' |
  'blocked' | 'unblocks_dependents' | 'requires_user_approval' | 'user_approved' | 'attempt_no' | 'submitted_revision' | 'submitted_head' |
  'workflow_run_id' | 'workflow_execution_no' | 'stage_key' | 'stage_index' | 'bridge_id' | 'ready_since' | 'created_at' | 'updated_at' | 'completed_at' | 'blocked_on'> {
  assignee: string;
  reviewers: string[];
  worker: TaskClaimSummaryWire | null;
  review_claims: TaskClaimSummaryWire[];
  comment_count: number;
  max_attempts: number;
}
type TaskClaimSummaryWire = Pick<TaskLeaseWire, 'holder_instance_id' | 'bridge_id' | 'phase' | 'kind' | 'granted_at' | 'confirmed_at'>;
