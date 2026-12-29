package taskv2

import "core:fmt"
import "core:strings"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import jsonx "odin_test:lib/jsonx"

// fold_task is the PURE function from a task's ordered events to its ticket
// view. `tasks.state` is a cached projection of `fold_task(...).state` and is
// property-tested against it; nothing else may compute a state.
//
// Rules (plan §2.2):
//   ready ⇔ published ∧ deps done ∧ blocked_on = null ∧ no work lease ∧ kind = task
//   in_progress ⇔ a live work lease exists
//   attempt_no increments on lease_granted(work) unless the last release was
//   `handoff`; attempts whose previous release was replaced|dep_added|reopen|user_stopped
//   set counts_toward_budget = 0; budget TASK_MAX_ATTEMPTS counts the rest.
//   review_rounds = count of changes_requested; ≥ 3 → backlog · blocked_on human.
//   block / budget exhaustion / no_reviewer_for_role → backlog + blocked_on badge.
//   submit with no reviewer agents ∧ no user approval → done directly.
//   reopen(done|cancelled) → new attempt (counted at the next grant, non-counting).

// Fold_Input carries the facts that live outside the task's own event stream.
Fold_Input :: struct {
	// deps_done: every depends_on task is done|cancelled (computed by the caller
	// from the other tasks' cached states — their own folds).
	deps_done:                  bool,
	kind:                       domain.Task_Kind,
	requires_user_approval:     bool,
	// reviewers_count: the reviewer agents in brief.reviewers (`user` excluded;
	// it is requires_user_approval).
	reviewers_count:            int,
	// max_attempts: brief.budget.max_attempts, 0 → TASK_MAX_ATTEMPTS.
	max_attempts:               int,
}

Last_Release :: enum {
	None,
	Submitted,
	Blocked,
	Handoff,
	Expired,
	Changes_Requested,
	Replaced,
	Dep_Added,
	Reopened,
	User_Stopped,
	// a coordinator's lease expired (it is never stopped and re-pulls);
	// non-counting like User_Stopped (REQ-SOLO-6).
	Released_Noncounting,
}

Task_View :: struct {
	state:              domain.Task_State,
	published:          bool,
	attempt_no:         int,
	counting_attempts:  int,
	review_rounds:      int,
	// Sticky history for submit guidance, even after an answer or reopen.
	had_review_round:   bool,
	had_block:          bool,
	// rework_open: the last review verdict asked for changes and no submission,
	// reopen or cancel has answered it since. Unlike last_release it survives a
	// recovery, an answered block or a handoff in between (N4: work.pending rework).
	rework_open:        bool,
	// blocked_on_json: "" when not blocked; otherwise the waiting_on object
	// (`{"kind": "human", "reason": …, "since": …}`) exactly as recorded.
	blocked_on_json:    string,
	has_work_lease:     bool,
	work_lease_id:      string,
	holder_instance_id: string,
	review_lease_count: int,
	last_release:       Last_Release,
	budget_exhausted:   bool,
	oscillating:        bool,
	in_review:          bool,
	done:               bool,
	cancelled:          bool,
	// held: a coordinator/owner hold (REQ-TV2-5). hold_json is its blocked_on
	// object; while a work or review lease is live it carries checkpoint_requested.
	// recovering: the ticket waits for its coordinator recovery task
	// (recovery.odin); recovery_json is the {kind: recovery} block shown while so.
	recovering:         bool,
	recovery_json:      string,
	held:               bool,
	hold_json:          string,
	// last_event_id is the id of the last event folded (0 for an empty list).
	last_event_id:      i64,
	submission_event_id: i64,
}

// Stage_View (workflow chains): derived over the materialised instances of one
// stage. `complete` = every instance done; `failed` = any instance cancelled or
// blocked on a human after its budget; `outputs` = the `output` facets in
// stage_index order, only when complete. Only the type lands in M0; the
// materialiser (M3b) fills it.
Stage_View :: struct {
	stage_key: string,
	complete:  bool,
	failed:    bool,
	// outputs: verbatim `output` facet bodies in stage_index order.
	outputs:   []string,
}

// fold_task folds `events` (ascending event_id) with `input` into a Task_View.
// It allocates nothing that outlives the call except the returned
// blocked_on_json / ids, which alias the event payload strings.
fold_task :: proc(events: []domain.Task_Event, input: Fold_Input) -> Task_View {
	v := Task_View{state = .Backlog}
	max_attempts := input.max_attempts
	if max_attempts <= 0 do max_attempts = domain.TASK_MAX_ATTEMPTS

	current_attempt_counted := false
	for ev in events {
		v.last_event_id = ev.event_id
		switch ev.kind {
		case EV_MIGRATED:
			v.published = payload_bool(ev.payload_json, "published")
			v.attempt_no = jsonx.extract_int(ev.payload_json, "attempt_no", 0, true)
			v.counting_attempts = v.attempt_no
			current_attempt_counted = v.attempt_no > 0
			state_s := jsonx.extract_string(ev.payload_json, "state", "", true, context.temp_allocator)
			state, _ := domain.task_state_from_string(state_s)
			v.has_work_lease = false
			v.in_review = false
			v.done = false
			v.cancelled = false
			v.blocked_on_json = ""
			v.rework_open = false
			#partial switch state {
			case .In_Progress: v.has_work_lease = true
			case .In_Review: v.in_review = true
			case .Done: v.done = true
			case .Cancelled: v.cancelled = true
			}
			if raw, ok := raw_object_field(ev.payload_json, "blocked_on"); ok && strings.trim_space(raw) != "" {
				v.blocked_on_json = raw
			}
		case EV_PUBLISHED:
			v.published = true
		case EV_LEASE_GRANTED:
			kind := jsonx.extract_string(ev.payload_json, "kind", domain.LEASE_KIND_WORK, true, context.temp_allocator)
			if kind == domain.LEASE_KIND_REVIEW {
				v.review_lease_count += 1
				continue
			}
			// A grant on a terminal task cannot happen through the matcher; if an
			// event stream ever carries one it is audit only — terminal wins.
			if v.done || v.cancelled do continue
			v.has_work_lease = true
			v.in_review = false
			v.submission_event_id = 0
			v.work_lease_id = jsonx.extract_string(ev.payload_json, "lease_id", "", true, context.temp_allocator)
			v.holder_instance_id = jsonx.extract_string(ev.payload_json, "instance_id", "", true, context.temp_allocator)
			if v.last_release != .Handoff {
				v.attempt_no += 1
				current_attempt_counted = attempt_counts(v.last_release)
				if current_attempt_counted do v.counting_attempts += 1
			}
			v.last_release = .None
		case EV_SUBMITTED:
			v.submission_event_id = ev.event_id
			v.has_work_lease = false
			v.last_release = .Submitted
			v.rework_open = false
			is_gate := input.kind == .Gate || payload_bool(ev.payload_json, "gate")
			// Explicit owner submission asks for a review even with no assigned reviewer.
			owner_review := ev.actor_kind == ACTOR_USER && jsonx.extract_string(ev.payload_json, "owner_action", "", true, context.temp_allocator) == "send_for_review"
			if !is_gate && !owner_review && input.reviewers_count == 0 && !input.requires_user_approval {
				v.done = true
				v.in_review = false
			} else {
				v.in_review = true
			}
		case EV_BLOCKED:
			dispatch := payload_bool(ev.payload_json, "dispatch_failed")
			infrastructure := payload_bool(ev.payload_json, "infrastructure")
			continuation := (dispatch && payload_bool(ev.payload_json, "continuation")) || (infrastructure && v.last_release == .Handoff)
			review := jsonx.extract_string(ev.payload_json, "kind", "", true, context.temp_allocator) == domain.LEASE_KIND_REVIEW
			if dispatch && review {
				if v.review_lease_count > 0 do v.review_lease_count -= 1
			} else {
				v.has_work_lease = false
				if dispatch && !payload_bool(ev.payload_json, "continuation") && current_attempt_counted {
					v.counting_attempts -= 1
					current_attempt_counted = false
				}
			}
			v.last_release = .Blocked
			if continuation do v.last_release = .Handoff
			if raw, ok := raw_object_field(ev.payload_json, "waiting_on"); ok {
				v.blocked_on_json = raw
			} else {
				v.blocked_on_json = human_block("blocked", ev.ts_ms)
			}
			// Budget is spent by ATTEMPTS, whatever ended them (review S1): a
			// fifth block parks the task for a human exactly like a fifth expiry.
			if !dispatch && !infrastructure do apply_budget(&v, max_attempts, ev.ts_ms)
		case EV_HANDOFF:
			// A review holder's checkpoint handoff on a held task (REQ-TV2-5)
			// frees only that review lease; the attempt and its reviews stand.
			if jsonx.extract_string(ev.payload_json, "kind", "", true, context.temp_allocator) == domain.LEASE_KIND_REVIEW {
				if v.review_lease_count > 0 do v.review_lease_count -= 1
				continue
			}
			v.has_work_lease = false
			v.last_release = .Handoff
			// An external session's stopped or failed report ends its attempt:
			// the next session's grant opens a new one (its report is kept).
			if payload_bool(ev.payload_json, "ends_attempt") {
				if c, cok := jsonx.extract_bool_literal(ev.payload_json, "counting", true); cok && c {
					v.last_release = .Expired
					apply_budget(&v, max_attempts, ev.ts_ms)
				} else {
					v.last_release = .Released_Noncounting
				}
			}
		case EV_LEASE_EXPIRED:
			kind := jsonx.extract_string(ev.payload_json, "kind", domain.LEASE_KIND_WORK, true, context.temp_allocator)
			if kind == domain.LEASE_KIND_REVIEW {
				if v.review_lease_count > 0 do v.review_lease_count -= 1
				continue
			}
			v.has_work_lease = false
			reason := jsonx.extract_string(ev.payload_json, "reason", "", true, context.temp_allocator)
			switch reason {
			case EXPIRE_REPLACED: v.last_release = .Replaced
			case EXPIRE_DEP_ADDED: v.last_release = .Dep_Added
			case EXPIRE_USER_STOPPED: v.last_release = .User_Stopped
			case:
				// The expiry records whether it counts: a coordinator's lapse
				// (counting:false) is not a failed attempt (REQ-SOLO-6).
				if c, cok := jsonx.extract_bool_literal(ev.payload_json, "counting", true); cok && !c {
					v.last_release = .Released_Noncounting
					continue
				}
				v.last_release = .Expired
				apply_budget(&v, max_attempts, ev.ts_ms)
			}
		case EV_REQUIREMENTS_REWORK:
			if !v.in_review do continue
			v.in_review = false
			v.submission_event_id = 0
			v.last_release = .Replaced // requirement changes do not spend worker failure budget
		case EV_SUBMISSION_WITHDRAWN:
			if !v.in_review || jsonx.extract_int(ev.payload_json, "attempt_no", 0, true) != v.attempt_no do continue
			v.in_review = false
			v.submission_event_id = 0
			v.review_lease_count = 0
			v.last_release = .Replaced // replacement submission gets its own, non-counting attempt
		case EV_CHANGES_REQUESTED:
			// Verdicts only mean something while the task awaits review.
			if !v.in_review do continue
			v.in_review = false
			v.submission_event_id = 0
			if input.kind == .Gate {
				v.cancelled = true
				continue
			}
			v.review_rounds += 1
			v.had_review_round = true
			v.last_release = .Changes_Requested
			v.rework_open = true
			if v.review_rounds >= OSCILLATION_ROUNDS {
				v.oscillating = true
				v.blocked_on_json = human_block("oscillation", ev.ts_ms)
			}
			apply_budget(&v, max_attempts, ev.ts_ms)
		case EV_APPROVED:
			if !v.in_review do continue
			v.in_review = false
			v.done = true
		case EV_CARRIED_FORWARD:
			v.published = true
			v.in_review = false
			v.has_work_lease = false
			v.cancelled = false
			v.done = true
			v.rework_open = false
		case EV_CANCELLED:
			v.cancelled = true
			v.done = false
			v.has_work_lease = false
			v.in_review = false
			v.rework_open = false
		case EV_HELD:
			v.held = true
			reason := jsonx.extract_string(ev.payload_json, "reason", "", true, context.temp_allocator)
			v.hold_json = hold_block(reason, ev.ts_ms, ev.actor_kind, ev.actor_id)
		case EV_HOLD_RELEASED:
			v.held = false
			v.hold_json = ""
		case EV_RECOVERY_OPENED:
			if v.cancelled do continue
			undo_retroactive_done(&v, ev.payload_json)
			v.recovering = true
			v.recovery_json = recovery_block(ev.payload_json, ev.ts_ms)
			v.blocked_on_json = ""
			v.budget_exhausted = false
			v.oscillating = false
			// The attempt lost to the revocation does not count (A4).
			if payload_bool(ev.payload_json, "refund") && current_attempt_counted {
				v.counting_attempts -= 1
				current_attempt_counted = false
			}
		case EV_RECOVERY_RESOLVED:
			if !v.recovering do continue
			clear_recovery(&v)
		case EV_RECOVERY_ESCALATED:
			if v.cancelled do continue
			undo_retroactive_done(&v, ev.payload_json)
			v.recovering = false
			v.recovery_json = ""
			v.blocked_on_json = recovery_escalated_block(v.blocked_on_json, ev.payload_json, ev.ts_ms)
		case EV_REOPENED:
			v.submission_event_id = 0
			v.recovering = false
			v.recovery_json = ""
			v.done = false
			v.cancelled = false
			v.in_review = false
			v.has_work_lease = false
			v.blocked_on_json = ""
			v.budget_exhausted = false
			v.oscillating = false
			v.review_rounds = 0
			v.last_release = .Reopened
			v.rework_open = false
		case EV_MERGE_CONFLICT:
			// The task's branch did not merge into its directory: it is no
			// longer done. The next (non-counting) attempt reconciles the branch
			// and resubmits: at once when the hub gave it to the worker first,
			// else once the user answers.
			if !v.done do continue
			v.done = false
			v.last_release = .Reopened
			v.blocked_on_json = "" if payload_bool(ev.payload_json, "worker_first") else human_block("merge_conflict", ev.ts_ms)
		case EV_ATTENTION_FIX_TAKEN:
			if v.cancelled || v.done do continue
			// A takeover starts fresh, without spending the budget, but must not
			// settle the ticket or touch its reviewer/approval contract.
			v.in_review = false
			v.blocked_on_json = ""
			v.oscillating = false
			v.budget_exhausted = false
			v.last_release = .Replaced
		case EV_ATTENTION_FIX_RESTORED:
			if v.cancelled || v.done do continue
			v.blocked_on_json, _ = raw_object_field(ev.payload_json, "waiting_on")
			// A replacement that switched away left a handoff. The original
			// assignee starts its own attempt, not a continuation of that one.
			if v.last_release == .Handoff do v.last_release = .Replaced
			// A waiting reservation can restore the same review attempt. Once a
			// replacement actually starts, never expose its unsubmitted work to
			// the earlier attempt's review gate.
			prior := jsonx.extract_int(ev.payload_json, "previous_attempt", -1, true)
			v.in_review = prior == v.attempt_no && payload_bool(ev.payload_json, "in_review")
			v.budget_exhausted = payload_bool(ev.payload_json, "budget_exhausted")
			v.oscillating = payload_bool(ev.payload_json, "oscillating")
		case EV_ANSWERED:
			// While recovering only the recovery task (or its cancellation)
			// settles the ticket; an answer never bypasses it.
			if v.recovering do continue
			escalated := is_recovery_escalated_block(v.blocked_on_json)
			clear_answered_block(&v)
			// The user ruled on an escalated ticket: its next attempt may run
			// even when the budget was spent.
			if escalated && !v.in_review && v.last_release != .Handoff do v.last_release = .Replaced
		case:
			// audit-only kinds
		}
		// Some blocks originate in the fold (budget, oscillation, merge)
		// rather than a blocked event. Remember them before an answer clears
		// the badge. A hold alone is not a work block.
		if v.blocked_on_json != "" || (v.recovering && !v.done && !v.cancelled) do v.had_block = true
	}

	// A recovery is an overlay too: the ticket shows only "waiting on recovery",
	// whatever else is recorded meanwhile (another reviewer's runtime failure).
	if v.recovering && !v.done && !v.cancelled do v.blocked_on_json = v.recovery_json

	// A hold is an overlay, applied last so a block answered while held (or a
	// handoff, which clears nothing) leaves the hold standing: the task parks
	// in backlog as blocked_on {kind: hold} instead of being re-dispatched
	// (REQ-TV2-5). Another live block (e.g. a failed reviewer's
	// agent_not_running) stays the primary blocked_on so it remains visible,
	// and the hold rides along as its `hold` member; task_hold_object reads
	// either form, so every hold guard sees the hold whatever else blocks.
	if v.held && !v.done && !v.cancelled {
		hold := v.hold_json
		if v.has_work_lease || v.review_lease_count > 0 do hold = hold_checkpoint_block(v.hold_json)
		if v.blocked_on_json == "" {
			v.blocked_on_json = hold
		} else {
			v.blocked_on_json = with_hold_member(v.blocked_on_json, hold)
		}
	}
	v.state = derive_state(v, input)
	return v
}

// undo_retroactive_done: the hub never records a recovery on a finished ticket,
// so one that folds to done here got there because its reviewers were removed
// afterwards (a submission with no reviewers is done). A recovery is not a way
// round the review: the recorded phase stands.
@(private = "file")
undo_retroactive_done :: proc(v: ^Task_View, payload: string) {
	if !v.done do return
	v.done = false
	v.in_review = payload_bool(payload, "in_review")
}

// clear_answered_block: an answered block resets the badges; a block that was
// not a mere runtime failure also starts the review rounds over.
@(private = "file")
clear_answered_block :: proc(v: ^Task_View) {
	infrastructure := is_agent_not_running_block(v.blocked_on_json)
	v.blocked_on_json = ""
	v.budget_exhausted = false
	v.oscillating = false
	if !infrastructure do v.review_rounds = 0
}

// clear_recovery is the answered reset for a finished recovery. Work continues
// as a fresh non-counting attempt; a ticket in review keeps its submission, its
// posted reviews and its rounds.
@(private = "file")
clear_recovery :: proc(v: ^Task_View) {
	rounds := v.review_rounds
	clear_answered_block(v)
	v.recovering = false
	v.recovery_json = ""
	if v.in_review {
		v.review_rounds = rounds
		return
	}
	v.last_release = .Replaced
}

// hold_block is the blocked_on object of a held task. Temp-allocated.
@(private = "file")
hold_block :: proc(reason: string, since_ms: i64, by_kind, by_id: string) -> string {
	p := json_begin()
	json_str(&p, "kind", "hold")
	json_str(&p, "reason", reason)
	json_int(&p, "since_ms", since_ms)
	// Who held it (user | agent | hub, and the user or instance id) so the
	// task views can say who to ask about a release.
	json_str(&p, "by", by_kind)
	json_str(&p, "by_id", by_id)
	return json_end(&p)
}

// hold_checkpoint_block marks a hold set on a leased task: the holder is asked
// to checkpoint (lease handoff); the lease is never revoked.
@(private = "file")
hold_checkpoint_block :: proc(hold_json: string) -> string {
	body := strings.trim_space(hold_json)
	return fmt.tprintf(`%s,"checkpoint_requested":true}}`, body[:len(body)-1])
}

// with_hold_member appends the hold object to another block as its last
// member, `hold`. Temp-allocated.
@(private = "file")
with_hold_member :: proc(block_json, hold_json: string) -> string {
	body := strings.trim_space(block_json)
	return fmt.tprintf(`%s,"hold":%s}`, body[:len(body)-1], hold_json)
}

// task_is_held: the task carries a hold, either as its primary blocked_on
// (kind == "hold") or nested under another block's `hold` member.
task_is_held :: proc(task: domain.Task) -> bool {
	_, held := task_hold_object(task.blocked_on_json)
	return held
}

// task_hold_object returns the hold object of a blocked_on: blocked_on itself
// when its kind is hold, else its nested `hold` member (see fold_task).
task_hold_object :: proc(blocked_on_json: string) -> (string, bool) {
	if strings.trim_space(blocked_on_json) == "" do return "", false
	if jsonx.extract_string(blocked_on_json, "kind", "", true, context.temp_allocator) == "hold" do return blocked_on_json, true
	return raw_object_field(blocked_on_json, "hold")
}

// blocked_on_without_hold drops the nested `hold` member that fold_task
// appends to another block, so a hold or release does not read as a change
// of that block (no duplicate attention, stale agent-failure cards stay valid).
// A primary hold is returned unchanged. Temp-allocated.
blocked_on_without_hold :: proc(blocked_on_json: string) -> string {
	hold, ok := raw_object_field(blocked_on_json, "hold")
	if !ok do return blocked_on_json
	body := strings.trim_space(blocked_on_json)
	suffix := fmt.tprintf(`,"hold":%s}`, hold)
	if !strings.has_suffix(body, suffix) do return blocked_on_json
	return fmt.tprintf("%s}", body[:len(body)-len(suffix)])
}

// OSCILLATION_ROUNDS: changes_requested count at which the task stops bouncing
// between author and reviewer and waits for a human.
OSCILLATION_ROUNDS :: contracts.Task_Oscillation_Rounds

// apply_budget parks the task for a human once `max_attempts` counting
// attempts have been spent, whatever ended the last one (expiry, block,
// changes_requested). The next grant would be attempt max+1; grant_in_uow
// refuses it independently (belt and braces).
@(private = "file")
apply_budget :: proc(v: ^Task_View, max_attempts: int, ts_ms: i64) {
	if v.counting_attempts >= max_attempts && !v.done && !v.cancelled && !v.budget_exhausted {
		v.budget_exhausted = true
		v.blocked_on_json = human_block("budget_exhausted", ts_ms)
	}
}

// budget_allows_grant: whether one more WORK grant is within the budget. A
// grant after a non-counting release (replaced/dep_added/reopened) or a handoff
// continuation never consumes budget.
budget_allows_grant :: proc(v: Task_View, max_attempts_in: int) -> bool {
	max_attempts := max_attempts_in
	if max_attempts <= 0 do max_attempts = domain.TASK_MAX_ATTEMPTS
	if v.last_release == .Handoff || !attempt_counts(v.last_release) do return true
	return v.counting_attempts < max_attempts
}

// human_block builds the blocked_on badge the fold itself raises (budget,
// oscillation). `since_ms` is the event timestamp so the 24 h re-alert can key
// off it exactly like an agent-written `blocked.waiting_on.since_ms`.
// Temp-allocated: callers persist it through save_task (review S9).
@(private = "file")
human_block :: proc(reason: string, since_ms: i64) -> string {
	// NB: Odin's fmt treats `{`/`}` as argument syntax, hence `{{`/`}}`.
	return fmt.tprintf(`{{"kind":"human","reason":"%s","since_ms":%d}}`, reason, since_ms)
}

@(private = "file")
attempt_counts :: proc(prev: Last_Release) -> bool {
	#partial switch prev {
	case .Replaced, .Dep_Added, .Reopened, .User_Stopped, .Released_Noncounting: return false
	}
	return true
}

@(private = "file")
derive_state :: proc(v: Task_View, input: Fold_Input) -> domain.Task_State {
	if v.cancelled do return .Cancelled
	if v.done do return .Done
	if v.has_work_lease do return .In_Progress
	if v.recovering || is_agent_not_running_block(v.blocked_on_json) || is_recovery_escalated_block(v.blocked_on_json) do return .Backlog
	if v.in_review do return .In_Review
	if v.published && input.deps_done && v.blocked_on_json == "" && input.kind == .Task do return .Ready
	return .Backlog
}

// payload_bool accepts JSON true/false and 0/1 (the migration writes integers).
@(private = "package")
payload_bool :: proc(payload, key: string) -> bool {
	if b, ok := jsonx.extract_bool_literal(payload, key, true); ok do return b
	if n, ok := jsonx.extract_int_found(payload, key, true); ok do return n != 0
	return false
}

// ---- brief helpers (the fold input comes from the task row + brief) ----------

// fold_input_for_task derives the per-task fold inputs from the row and brief;
// deps_done is supplied by the caller (it depends on other tasks).
fold_input_for_task :: proc(task: domain.Task, deps_done: bool) -> Fold_Input {
	return Fold_Input{
		deps_done = deps_done,
		kind = task.kind,
		requires_user_approval = task_requires_user(task),
		// A pre-SCHED-0b brief still listing review_roles (not yet mapped by the
		// one-shot boot migration) counts them, so a refold never completes a
		// task that is waiting for role reviews.
		reviewers_count = len(brief_reviewer_agents(task.brief_json, context.temp_allocator)) + len(jsonx.extract_string_array(task.brief_json, "review_roles", true, context.temp_allocator)),
		max_attempts = brief_max_attempts(task.brief_json),
	}
}

brief_assignee :: proc(brief_json: string) -> string {
	return strings.trim_space(jsonx.extract_string(brief_json, "assignee", "", true, context.temp_allocator))
}

brief_max_attempts :: proc(brief_json: string) -> int {
	if raw, ok := jsonx.extract_raw_object(brief_json, "budget", true, context.temp_allocator); ok {
		if n, nok := jsonx.extract_int_found(raw, "max_attempts", true); nok && n > 0 do return n
	}
	return domain.TASK_MAX_ATTEMPTS
}

// brief_budget_seconds reads brief.budget.<key> (seconds), falling back to def.
brief_budget_seconds :: proc(brief_json, key: string, def: int) -> int {
	if raw, ok := jsonx.extract_raw_object(brief_json, "budget", true, context.temp_allocator); ok {
		if n, nok := jsonx.extract_int_found(raw, key, true); nok && n > 0 do return n
	}
	return def
}

// deps_done_for computes the fold's deps_done input for `task_id` from the
// chain's dependency edges and the other tasks' cached states.
deps_done_for :: proc(task_id: domain.Task_ID, tasks: []domain.Task, deps: []domain.Task_Dependency) -> bool {
	for d in deps {
		if d.task_id != task_id do continue
		found := false
		for t in tasks {
			if t.task_id != d.depends_on_task_id do continue
			found = true
			if !domain.task_state_unblocks_dependents(t.state) do return false
			break
		}
		if !found do return false
	}
	return true
}

// apply_view_to_task writes the projection fields of `view` onto a task row
// copy (state, attempt_no, blocked_on_json, ready_since/started_at/
// completed_at bookkeeping). `now` is the clock reading of the mutating verb.
apply_view_to_task :: proc(task: domain.Task, view: Task_View, now: string) -> domain.Task {
	out := task
	prev := task.state
	out.state = view.state
	out.attempt_no = view.attempt_no
	out.blocked_on_json = view.blocked_on_json
	if view.state == .Ready {
		if prev != .Ready || out.ready_since == "" do out.ready_since = now
	} else {
		out.ready_since = ""
	}
	if view.state == .In_Progress && out.started_at == "" do out.started_at = now
	if domain.task_state_is_terminal(view.state) {
		if out.completed_at == "" do out.completed_at = now
	} else {
		out.completed_at = ""
	}
	out.updated_at = now
	return out
}
