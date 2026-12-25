import { unknownReviewerLabel, type TaskNames } from './taskNames';
import { blockReasonText } from './taskV2Types';

/**
 * One timeline line per task event, in plain words with names instead of ids
 * (plan REQ-UI-4). The kinds and lease-expiry reasons mirror
 * src/hub/service/taskv2/events.odin; a table-driven test parses that file so a
 * new kind without a sentence fails.
 */
export interface TaskEventWire {
  event_id?: number;
  kind?: string;
  actor_kind?: string;
  actor_id?: string;
  ts_ms?: number;
  payload?: any;
  /** 'sandbox' when a sandboxed agent wrote the event (hub-stamped); '' otherwise. */
  origin?: string;
}

export interface DescribedEvent {
  text: string;
  /**
   * Set on a submission recorded before verification commands were removed
   * (D2): shown collapsed as a read-only "Legacy verification record".
   */
  legacyVerify?: { auto: boolean; skipReason: string };
  /** false when the kind is unknown and the text is a humanised kind name. */
  known: boolean;
}

/** Why a lease ended (`lease_expired.payload.reason`, EXPIRE_* in events.odin). */
export const EXPIRE_REASON_TEXT: Record<string, string> = {
  ttl: 'the lease timed out',
  hard_cap: 'it hit the hard time limit',
  idle: 'the agent went idle',
  instance_lost: 'the agent stopped unexpectedly',
  grant_unconfirmed: 'the agent never confirmed the assignment',
  replaced: 'its placement changed, so it is restarting',
  dep_added: 'a new dependency was added',
  chain_closed: 'the chain was closed',
  cancelled: 'the ticket was cancelled',
  changes_requested: 'changes were requested',
  hub_restart_no_lease: 'Ninjy restarted',
  user_stopped: 'a person stopped the agent',
};

/** What stopped the holder, when the hub recorded more than the reason. */
const STOP_CAUSE_TEXT: Record<string, string> = {
  connection_revoked: 'its MCP connection was removed',
  external_takeover: 'an external agent took the ticket over',
};

function stopReasonText(p: any): string {
  const cause = STOP_CAUSE_TEXT[s(p?.cause)] || STOP_CAUSE_TEXT[s(p?.administrative_reason)];
  if (cause) return cause;
  return EXPIRE_REASON_TEXT[s(p?.reason)] || (s(p?.reason) ? s(p.reason).replace(/_/g, ' ') : '');
}

function s(v: unknown): string {
  return typeof v === 'string' ? v.trim() : '';
}

function humanizeKind(kind: string): string {
  const words = s(kind).replace(/_/g, ' ');
  return words ? words.charAt(0).toUpperCase() + words.slice(1) : 'Event';
}

function attempt(p: any): string {
  const n = Number(p?.attempt_no || 0);
  return n > 0 ? ` (attempt ${n})` : '';
}

/**
 * Who a reviewer/participant id refers to (`agt_`, `inst_` or `user`), through
 * the single resolver names.participant() (REQ-TV2-6). An id nothing names is
 * "Unknown reviewer (<id>)", never "An agent".
 */
export function whoById(id: string, names: TaskNames): string {
  const v = s(id);
  if (!v) return 'Someone';
  if (v.toLowerCase() === 'user') return 'You';
  return names.participant(v) || unknownReviewerLabel(v);
}

/**
 * The reviewer a review_posted / changes_requested payload names, durable id
 * first: `reviewer_agent_id`, then `reviewer` (an agent id, `user`, or an
 * instance id on legacy rows), then `reviewer_instance_id`.
 */
export function reviewerIdFromPayload(p: any): string {
  return s(p?.reviewer_agent_id) || s(p?.reviewer) || s(p?.reviewer_instance_id);
}

/**
 * Beside a comment written over MCP. While its author holds the task
 * (work.start) the comment carries the external agent's own name; otherwise it
 * was written with the user's identity, which must not read as the user typing.
 */
export function outsideAuthorNote(hasAgent: boolean): string {
  return hasAgent ? '(external agent)' : '(written by an external agent)';
}

function actorName(ev: TaskEventWire, names: TaskNames): string {
  switch (s(ev.actor_kind)) {
    case 'user':
      return 'You';
    case 'agent':
      return names.instance(s(ev.actor_id)) || 'An agent';
    case 'coordinator':
      return names.instance(s(ev.actor_id)) || 'The coordinator';
    case 'bridge':
      return names.bridge(s(ev.actor_id));
    default:
      return 'Ninjy';
  }
}

function holderName(p: any, names: TaskNames): string {
  const inst = s(p?.instance_id);
  const viaInstance = inst ? names.instance(inst) : null;
  if (viaInstance) return viaInstance;
  if (s(p?.agent_id)) return names.agent(s(p.agent_id));
  return 'an agent';
}

export function describeTaskEvent(ev: TaskEventWire, names: TaskNames): DescribedEvent {
  const p = ev?.payload && typeof ev.payload === 'object' ? ev.payload : {};
  const who = actorName(ev, names);
  const kind = s(ev?.kind);
  const known = (text: string): DescribedEvent => ({ text, known: true });

  switch (kind) {
    case 'durable_claim_conversion_pending':
      return known('Legacy ownership is awaiting restoration');
    case 'durable_claim_conversion_checked':
      return known(p.repair_required ? 'Legacy ownership needs coordinator repair' : 'Legacy ownership restored');
    case 'migrated':
      return known(`Carried over from the previous task system${s(p.state) ? ` as ${s(p.state).replace(/_/g, ' ')}` : ''}`);
    case 'created':
      return known(`${who} created the task`);
    case 'published':
      return known(`${who} published the task`);
    case 'updated': {
      const fields = Array.isArray(p.fields) ? p.fields.map((f: unknown) => s(f).replace(/_/g, ' ')).filter(Boolean) : [];
      return known(fields.length ? `${who} updated ${fields.join(', ')}` : `${who} updated the task`);
    }
    case 'dep_added':
      return known(`Now waits for "${names.task(s(p.depends_on))}"`);
    case 'dep_removed':
      return known(`No longer waits for "${names.task(s(p.depends_on))}"`);
    case 'lease_granted': {
      const holder = holderName(p, names);
      const where = s(p.bridge_id) ? ` on ${names.bridge(s(p.bridge_id))}` : '';
      if (s(p.kind) === 'review') {
        return known(`${holder} started reviewing${where}${attempt(p)}`);
      }
      return known(`Assigned to ${holder}${where}${attempt(p)}`);
    }
    case 'lease_confirmed':
      return known(`${who} picked up the assignment`);
    case 'lease_resent':
      return known('Assignment sent to the agent again');
    case 'lease_extended':
      return known(`Lease extended${s(p.reason) ? ` (${s(p.reason).replace(/_/g, ' ')})` : ''}`);
    case 'attempt_started':
      return known(`Attempt ${Number(p.attempt_no || 1)} started`);
    case 'heartbeat':
      return known(s(p.note) ? `${who}: ${s(p.note)}` : `${who} is still working`);
    case 'submitted':
      if (p.owner_action === 'send_for_review') return known(`${who} sent the ticket for review on behalf of the worker${attempt(p)}`);
      // An agent Ninjy did not launch closed its own record (MCP work.finish).
      if (p.reported_by === 'external_agent') return known(`${who} reported the work done from outside Ninjy; Ninjy did not check it${attempt(p)}`);
      if (p.gate) return known(`Gate is waiting for a decision${attempt(p)}`);
      // Legacy rows may carry auto / skip_verify_reason (D2): history only.
      if (p.auto || s(p.skip_verify_reason)) {
        const text = p.auto ? `The work was submitted for review${attempt(p)}` : `${who} submitted the work for review${attempt(p)}`;
        return {
          ...known(text),
          legacyVerify: { auto: Boolean(p.auto), skipReason: s(p.skip_verify_reason) },
        };
      }
      return known(`${who} submitted the work for review${attempt(p)}`);
    case 'submission_withdrawn':
      return known(`${who} withdrew the submission${attempt(p)}${s(p.reason) ? `: ${s(p.reason)}` : ''}`);
    case 'blocked': {
      const w = p.waiting_on || {};
      const on = s(w.kind) === 'human' ? 'you' : s(w.kind) ? s(w.kind).replace(/_/g, ' ') : 'input';
      return known(`Blocked, waiting on ${on}${s(w.reason) ? `: ${s(w.reason)}` : ''}`);
    }
    case 'blocked_realert':
      return known('Still blocked and waiting on you');
    case 'answered':
      // The hub answers a block on another task once that task is done (C3-2).
      if (p.auto) return known(`Unblocked automatically: ${s(p.note) || 'the ticket it waited on is done'}`);
      return known(`${who} answered the blocker`);
    case 'handoff':
      return known(`${who} handed the work off${attempt(p)}`);
    case 'claim_released':
      return known(`${who} released waiting ownership${stopReasonText(p) ? `: ${stopReasonText(p)}` : ''}${attempt(p)}`);
    case 'lease_expired': {
      const reason = stopReasonText(p) || 'it expired';
      const what = s(p.kind) === 'review' ? 'Review' : 'Work';
      return known(`${what} stopped because ${reason}${attempt(p)}`);
    }
    case 'review_posted': {
      const reviewer = whoById(reviewerIdFromPayload(p), names);
      const verdict = s(p.verdict) === 'approve' || s(p.verdict) === 'approved' ? 'approved' : 'requested changes';
      return known(`${reviewer} ${verdict}`);
    }
    case 'changes_requested':
      return known(`${whoById(reviewerIdFromPayload(p), names)} requested changes${attempt(p)}`);
    case 'user_review_requested':
      return known(`Waiting for your approval${attempt(p)}`);
    case 'approved':
      if (p.owner_action === 'complete') return known(`${who} completed the ticket by overriding the review gate${attempt(p)}`);
      return known(`Approved${attempt(p)}`);
    case 'owner_git_action': {
      const action = s(p.action) === 'merge' ? 'merge with parent' : s(p.action);
      return known(`${who} requested ${action}${s(p.branch) ? ` for ${s(p.branch)}` : ''}${s(p.target) ? ` into ${s(p.target)}` : ''}`);
    }
    case 'cancelled':
      return known(`${who} cancelled the task${s(p.reason) ? `: ${s(p.reason)}` : ''}`);
    case 'reopened':
      return known(`${who} reopened the task`);
    case 'comment':
      return known(`${who} commented`);
    case 'ready_unclaimed':
      return known('Ready, but no worker has picked it up yet');
    case 'review_stalled':
      return known('Review is waiting for an eligible reviewer');
    case 'lease_stall_nudged':
      return known('The holder went quiet; nudged once to report progress');
    case 'lease_stalled':
      return known('Still quiet after the nudge; the coordinator was told (the task stays held)');
    case 'hold_stale':
      return known('Still held; the coordinator was reminded to release it');
    case 'dependency_stalled':
      return known(`A prerequisite could not finish merging${s(p.detail) ? `: ${s(p.detail)}` : ''}`);
    case 'summary_overflow':
      return known('More dead ends than the chain summary can show; every one stays in its task handoff');
    case 'started_workflow':
      return known('Started a workflow run');
    case 'orphaned_work':
      return known('Work from a plan item that no longer exists was set aside');
    case 'carried_forward':
      return known('Carried forward from the previous run, already done');
    case 'merged':
      return known(`Merged into the directory${s(p.mode) ? ` (${s(p.mode).replace(/-/g, ' ')})` : ''}`);
    case 'merge_conflict':
      return known(`The branch did not merge${s(p.files) ? `: conflicts in ${s(p.files)}` : ''}; ${p.worker_first === true ? 'sent back to its worker' : 'waiting on you'}`);
    case 'recovery_restarted':
      return known('The hub restarted an agent that had stopped');
    case 'recovery_opened':
      return known('The ticket stopped; the coordinator was asked to recover it');
    case 'recovery_resolved':
      return known('Recovered; the ticket continues');
    case 'recovery_escalated':
      return known(`${blockReasonText({ reason: 'recovery_escalated', escalation: p.reason })} Waiting on you`);
    case 'held':
      return known(`${who} paused dispatch${s(p.reason) ? `: ${s(p.reason)}` : ''}`);
    case 'hold_released':
      return known(`${who} released the task hold`);
    case 'merge_failed':
      return known(`The merge did not run${s(p.detail) ? `: ${s(p.detail)}` : ''}; it is retried when the bridge reconnects`);
    case 'merge_snapshot':
      return known('Recorded the Git directory state for this attempt');
    case 'gate_feedback':
      return known(`The plan was rejected at the gate${s(p.summary) ? `: ${s(p.summary)}` : ''}; planning again`);
    default:
      return { text: humanizeKind(kind), known: false };
  }
}

/**
 * The note a reviewer (or the user) wrote with a review, shown under its
 * activity row. Only review_posted carries it; changes_requested is the gate's
 * echo and has none.
 */
export function reviewEventNote(ev: TaskEventWire): string {
  if (ev?.kind !== 'review_posted') return '';
  const p = ev.payload && typeof ev.payload === 'object' ? ev.payload : {};
  return s(p.summary).trim();
}

/**
 * The findings posted with a review, as text, shown under its activity row
 * (also when the review has no note). Each is a string or an object with a
 * message, text, title or detail; anything else is left out.
 */
export function reviewEventFindings(ev: TaskEventWire): string[] {
  if (ev?.kind !== 'review_posted') return [];
  const p = ev.payload && typeof ev.payload === 'object' ? ev.payload : {};
  const list = Array.isArray(p.findings) ? p.findings : [];
  const out: string[] = [];
  for (const f of list.slice(0, 20)) {
    if (typeof f === 'string') { if (f.trim()) out.push(f.trim()); continue; }
    if (!f || typeof f !== 'object') continue;
    const text = s(f.message) || s(f.text) || s(f.title) || s(f.detail) || s(f.summary);
    if (!text) continue;
    const where = s(f.path) ? `${s(f.path)}${f.line ? `:${Number(f.line)}` : ''}: ` : '';
    out.push(`${where}${text}`);
  }
  return out;
}

export interface PostedReview {
  reviewer: string;
  verdict: string;
  findings: unknown;
  summary: string;
}

/**
 * Review findings for one attempt, newest last. The hub keeps them only in
 * `review_posted` event payloads (verbs_m2.odin); there is no `findings` facet, so
 * this is the one place the UI can read them without a request of its own.
 */
export function reviewsPostedForAttempt(events: TaskEventWire[], attemptNo: number): PostedReview[] {
  const out: PostedReview[] = [];
  for (const ev of events) {
    if (ev?.kind !== 'review_posted') continue;
    const p = ev.payload && typeof ev.payload === 'object' ? ev.payload : {};
    if (Number(p.attempt_no || 0) !== attemptNo) continue;
    const findings = p.findings;
    const summary = s(p.summary);
    const empty = findings == null || (Array.isArray(findings) && findings.length === 0);
    if (empty && !summary) continue;
    out.push({ reviewer: reviewerIdFromPayload(p), verdict: s(p.verdict), findings: empty ? null : findings, summary });
  }
  return out;
}
