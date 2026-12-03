package actions

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:strings"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import platform "odin_test:hub/platform"

// Automation delivery alerts (F3, REQ-ALERT-1..3).
//
// A failed automation delivery used to be recorded only in the run history, so
// a stuck target failed silently every tick. This file raises ONE attention
// card per (automation, target) failure episode in the owner's 'Needs you'
// deck, and resolves it when a later run for that target is delivered.
//
// Episode state is the card itself (deterministic id, no extra table):
//   no card / resolved card  -> a failure starts a new episode (card pending)
//   pending, snoozed, or user-handled (accepted / rejected / discarded)
//                            -> the episode is still open: no new alert
//   delivered run            -> episode over (card resolved), so the next
//                               failure alerts again
//
// Entry points (all write inside the caller's unit of work and announce the
// deck change only after it commits):
//   raise_delivery_alert(r, uow, Delivery_Alert{...})   any failure source
//   end_delivery_alert(r, uow, owner, action_id)          a run succeeded
//   alert_instance_stuck(r, uow, owner, instance_id, reason)
//       an external 'wake stuck' report for an agent instance (bridge F4):
//       raises the alert for every enabled automation of the owner whose
//       target resolves to that instance.

DELIVERY_ALERT_CARD_PREFIX :: "crd_automation_"
// Run failure reasons that start (or continue) an alert episode.
DELIVERY_ALERT_REASON_START_FAILED :: "start_failed"
DELIVERY_ALERT_REASON_NO_ANSWER :: "no_answer"
// Reason used by alert_instance_stuck callers that have no better one.
DELIVERY_ALERT_REASON_WAKE_STUCK :: "wake_stuck"

Delivery_Alert :: struct {
	owner:              string,
	action_id:          domain.Action_ID,
	// The instance the failed delivery was routed to ('' when unknown); it is
	// what the card's Start agent action starts.
	target_instance_id: string,
	reason:             string,
}

delivery_alert_reason_alerts :: proc(reason: string) -> bool {
	return reason == DELIVERY_ALERT_REASON_START_FAILED || reason == DELIVERY_ALERT_REASON_NO_ANSWER || reason == DELIVERY_ALERT_REASON_WAKE_STUCK
}

// One card per (automation, target). The target is the automation's configured
// target (instance, bot or agent), so a fresh-per-run instance or a bot whose
// instance changed still ends the same episode on success.
delivery_alert_card_id :: proc(action: domain.Action) -> domain.Card_ID {
	target := string(action.target_instance_id)
	switch action.target_kind {
	case domain.ACTION_TARGET_BOT: target = fmt.tprintf("bot_%s", action.target_bot_id if action.target_bot_id != "" else "default")
	case domain.ACTION_TARGET_AGENT: target = string(action.target_agent_id)
	}
	return domain.Card_ID(fmt.tprintf("%s%s_%s", DELIVERY_ALERT_CARD_PREFIX, action.id, target))
}

delivery_alert_reason_text :: proc(reason: string) -> string {
	switch reason {
	case DELIVERY_ALERT_REASON_START_FAILED: return "The target agent could not be started"
	case DELIVERY_ALERT_REASON_NO_ANSWER: return "The target agent did not pick up the prompt"
	case DELIVERY_ALERT_REASON_WAKE_STUCK: return "The bridge could not wake the target agent"
	}
	return fmt.tprintf("Delivery failed (%s)", reason)
}

@(private = "file")
Alert_Changed_Effect :: struct {
	hook:    Attention_Changed_Hook,
	owner:   string,
	card_id: string,
	request_id: string,
}

@(private = "file")
alert_changed_discard :: proc(ctx: rawptr) {
	e := (^Alert_Changed_Effect)(ctx)
	heap := runtime.default_allocator()
	delete(e.owner, heap)
	delete(e.card_id, heap)
	delete(e.request_id, heap)
	free(e, heap)
}

@(private = "file")
alert_changed_run :: proc(ctx: rawptr) {
	e := (^Alert_Changed_Effect)(ctx)
	defer alert_changed_discard(ctx)
	if e.request_id != "" && e.hook.arrived != nil {
		e.hook.arrived(e.hook.ctx, e.owner, domain.CARD_KIND_AUTOMATION, e.card_id, {kind = "other", request_id = e.request_id})
	} else if e.hook.changed != nil {
		e.hook.changed(e.hook.ctx, e.owner, domain.CARD_KIND_AUTOMATION, e.card_id)
	}
}

// Announces a deck change after the outer transaction commits; a rollback
// discards it so the client never refetches for a card that was not written.
@(private = "file")
alert_changed :: proc(r: ^Router, uow: ^iface.Unit_Of_Work, owner: string, card_id: domain.Card_ID, request_id := "") {
	if r.attention_changed.changed == nil && r.attention_changed.arrived == nil do return
	heap := runtime.default_allocator()
	e := new(Alert_Changed_Effect, heap)
	e^ = {hook = r.attention_changed, owner = strings.clone(owner, heap), card_id = strings.clone(string(card_id), heap), request_id = strings.clone(request_id, heap)}
	if iface.unit_of_work_after_commit(uow, {ctx = e, run = alert_changed_run, discard = alert_changed_discard}) do return
	alert_changed_run(e)
}

@(private = "file")
alert_instance :: proc(uow: ^iface.Unit_Of_Work, owner, instance_id: string) -> (name: string, startable: bool) {
	if instance_id == "" do return "", false
	inst, found, err := iface.agent_get_instance(&uow.repos.agents, instance_id)
	if !found || err.code != .None || string(inst.owner_user_id) != owner do return instance_id, false
	name = inst.display_name if inst.display_name != "" else instance_id
	// Start agent never replaces a running process: offered only while the
	// target is stopped, and re-checked when the user accepts.
	return name, domain.agent_instance_runtime_stopped(inst.runtime_status)
}

@(private = "file")
build_delivery_alert_card :: proc(uow: ^iface.Unit_Of_Work, action: domain.Action, alert: Delivery_Alert, now: string) -> domain.Card {
	target_name, startable := alert_instance(uow, alert.owner, alert.target_instance_id)
	target_label := target_name
	if target_label == "" {
		switch action.target_kind {
		case domain.ACTION_TARGET_BOT: target_label = "the bot"
		case domain.ACTION_TARGET_AGENT: target_label = string(action.target_agent_id)
		case: target_label = string(action.target_instance_id)
		}
	}
	name := action.name if action.name != "" else string(action.id)
	reason_text := delivery_alert_reason_text(alert.reason)

	details, _ := json.marshal(struct {
		attention, action_id, action_name, target_kind, target_instance_id, target_name, reason, reason_text, since: string,
	}{"automation_delivery", string(action.id), name, action.target_kind, alert.target_instance_id, target_label, alert.reason, reason_text, now}, allocator = context.temp_allocator)
	refs, _ := json.marshal(struct {action_id, agent_instance_id: string}{string(action.id), alert.target_instance_id}, allocator = context.temp_allocator)
	ops := "[]"
	if startable {
		Start_Args :: struct {instance_id: string}
		Start_Op :: struct {op, label: string, args: Start_Args}
		bytes, _ := json.marshal([]Start_Op{{"agent.start", "Start agent", {alert.target_instance_id}}}, allocator = context.temp_allocator)
		ops = string(bytes)
	}
	return domain.Card{
		owner_user_id = domain.User_ID(alert.owner),
		title = fmt.tprintf("Automation \"%s\" failed for %s", name, target_label),
		rationale = reason_text,
		scope = domain.CARD_SCOPE_AGENT,
		provider = domain.CARD_PROVIDER_AUTOMATION_DELIVERY,
		kind = domain.CARD_KIND_AUTOMATION,
		confidence = 1,
		source_refs_json = "[]",
		operations_json = ops,
		guard_json = "{}",
		details_json = string(details),
		action_refs_json = string(refs),
		// One marker per episode: compare-and-set never races a newer episode.
		source_marker = fmt.tprintf("episode:%s", now),
		attention_since = now,
	}
}

// raise_delivery_alert starts an alert episode for (automation, target) unless
// one is already open. raised reports whether a card was created or reopened.
// The automation must belong to alert.owner; anything else is a no-op.
raise_delivery_alert :: proc(r: ^Router, uow: ^iface.Unit_Of_Work, alert: Delivery_Alert) -> (raised: bool, err: domain.Domain_Error) {
	context.allocator = context.temp_allocator
	if alert.owner == "" || alert.action_id == "" do return false, {}
	repo := &uow.repos.actions
	action, found, get_err := repo.get(repo.ctx, alert.action_id)
	if get_err.code != .None && get_err.code != .Not_Found do return false, get_err
	if !found || string(action.owner_user_id) != alert.owner do return false, {}
	id := delivery_alert_card_id(action)
	now := platform.clock_now(r.clock)
	existing, exists, card_err := iface.card_get(&uow.repos.cards, id)
	if card_err.code != .None && card_err.code != .Not_Found do return false, card_err
	if exists && string(existing.owner_user_id) != alert.owner do return false, domain.domain_error(.Forbidden, "automation alert belongs to another owner")
	// An open episode (live or handled by the user) never alerts twice.
	if exists && existing.status != domain.CARD_STATUS_RESOLVED do return false, {}
	card := build_delivery_alert_card(uow, action, alert, now)
	card.card_id = id
	card.status = domain.CARD_STATUS_PENDING
	card.updated_at = now
	if !exists {
		card.created_at = now
		inserted, ins_err := iface.attention_card_insert_if_absent(&uow.repos.attention, card)
		if ins_err.code != .None do return false, ins_err
		if !inserted do return false, {} // a concurrent writer opened the episode
	} else {
		card.created_at = existing.created_at
		card.project_id = existing.project_id
		changed, cas_err := iface.attention_card_compare_and_set(&uow.repos.attention, card, existing.status, existing.source_marker)
		if cas_err.code != .None do return false, cas_err
		if !changed do return false, {} // a concurrent writer moved it first
	}
	alert_changed(r, uow, alert.owner, id, card.source_marker)
	return true, {}
}

// end_delivery_alert closes the (automation, target) episode after a delivered
// run: a live or user-handled card becomes resolved, so the next failure alerts
// again. ended reports whether a card changed.
end_delivery_alert :: proc(r: ^Router, uow: ^iface.Unit_Of_Work, owner: string, action_id: domain.Action_ID) -> (ended: bool, err: domain.Domain_Error) {
	context.allocator = context.temp_allocator
	repo := &uow.repos.actions
	action, found, get_err := repo.get(repo.ctx, action_id)
	if get_err.code != .None && get_err.code != .Not_Found do return false, get_err
	if !found || string(action.owner_user_id) != owner do return false, {}
	id := delivery_alert_card_id(action)
	existing, exists, card_err := iface.card_get(&uow.repos.cards, id)
	if card_err.code != .None && card_err.code != .Not_Found do return false, card_err
	if !exists || string(existing.owner_user_id) != owner || existing.status == domain.CARD_STATUS_RESOLVED do return false, {}
	next := existing
	next.status = domain.CARD_STATUS_RESOLVED
	next.snooze_until = ""
	next.updated_at = platform.clock_now(r.clock)
	changed, cas_err := iface.attention_card_compare_and_set(&uow.repos.attention, next, existing.status, existing.source_marker)
	if cas_err.code != .None do return false, cas_err
	if changed do alert_changed(r, uow, owner, id)
	return changed, {}
}

// alert_instance_stuck is the entry point for an external report that an
// agent instance cannot be woken (bridge 'wake stuck', F4). It raises the
// episode alert for each enabled automation of owner that targets the
// instance: directly, through the owner's bot, or as the agent target's
// reused instance. Returns how many alerts were newly raised.
alert_instance_stuck :: proc(r: ^Router, uow: ^iface.Unit_Of_Work, owner, instance_id: string, reason := DELIVERY_ALERT_REASON_WAKE_STUCK) -> (raised: int, err: domain.Domain_Error) {
	context.allocator = context.temp_allocator
	if owner == "" || instance_id == "" do return 0, {}
	repo := &uow.repos.actions
	actions, list_err := repo.list(repo.ctx, domain.User_ID(owner))
	if list_err.code != .None do return 0, list_err
	for action in actions {
		if !action.enabled do continue
		targets := false
		switch action.target_kind {
		case domain.ACTION_TARGET_INSTANCE: targets = string(action.target_instance_id) == instance_id
		case domain.ACTION_TARGET_AGENT: targets = string(action.last_spawned_instance_id) == instance_id
		case domain.ACTION_TARGET_BOT:
			bot, bot_err := owned_bot(&uow.repos.bots, owner, action.target_bot_id)
			targets = bot_err.code == .None && bot.agent_instance_id == instance_id
		}
		if !targets do continue
		ok, e := raise_delivery_alert(r, uow, {owner = owner, action_id = action.id, target_instance_id = instance_id, reason = reason})
		if e.code != .None do return raised, e
		if ok do raised += 1
	}
	return raised, {}
}

// report_bridge_wake_stuck implements the Hub's Wake_Stuck_Port (F4,
// REQ-WAKE-4) for a Bridge's agent_wake_stuck report. Only the Bridge that hosts
// the instance may report it: an unknown instance or one hosted elsewhere is
// ignored. The alert goes to the instance owner's automations through
// alert_instance_stuck, which keeps one alert per episode. ctx is the ^Router.
report_bridge_wake_stuck :: proc(ctx: rawptr, bridge_id, instance_id: string) -> (raised: int, err: domain.Domain_Error) {
	context.allocator = context.temp_allocator
	r := (^Router)(ctx)
	if r == nil || r.factory == nil || bridge_id == "" || instance_id == "" do return 0, {}
	uow, opened, begin_err := iface.unit_of_work_begin(r.factory)
	if !opened do return 0, begin_err
	inst, found, get_err := iface.agent_get_instance(&uow.repos.agents, instance_id)
	if get_err.code != .None && get_err.code != .Not_Found {
		iface.unit_of_work_rollback(&uow)
		return 0, get_err
	}
	if !found || inst.bridge_id != bridge_id {
		iface.unit_of_work_rollback(&uow)
		return 0, {}
	}
	raised, err = alert_instance_stuck(r, &uow, string(inst.owner_user_id), instance_id)
	if err.code != .None {
		iface.unit_of_work_rollback(&uow)
		return 0, err
	}
	committed, commit_err := iface.unit_of_work_commit(&uow)
	if !committed do return 0, commit_err
	return raised, {}
}

// delivery_alert_on_final applies one finished delivery to the alert episodes
// of its member runs' automations (each automation once).
delivery_alert_on_final :: proc(r: ^Router, uow: ^iface.Unit_Of_Work, members: []domain.Action_Run, state, reason: string) -> domain.Domain_Error {
	context.allocator = context.temp_allocator
	delivered := state == domain.ACTION_RUN_DELIVERED
	if !delivered && !delivery_alert_reason_alerts(reason) do return {}
	seen := make(map[domain.Action_ID]bool)
	for run in members {
		if seen[run.action_id] do continue
		seen[run.action_id] = true
		owner := string(run.owner_user_id)
		if delivered {
			if _, err := end_delivery_alert(r, uow, owner, run.action_id); err.code != .None do return err
		} else {
			if _, err := raise_delivery_alert(r, uow, {owner = owner, action_id = run.action_id, target_instance_id = run.target_instance_id, reason = reason}); err.code != .None do return err
		}
	}
	return {}
}
