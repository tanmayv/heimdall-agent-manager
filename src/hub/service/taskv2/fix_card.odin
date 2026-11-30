package taskv2

import "core:fmt"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import jsonx "odin_test:lib/jsonx"

// What a fix card says when the hub, not an agent, raised it: one sentence and
// two or three buttons (attention cards plan A4). Derived from the block when
// the card is read, never stored, so the wording can change freely. An agent's
// own user_ask with options always wins (see fix_card_for).

FIX_OPTION_RETRY  :: "retry"  // answers the block: the hub tries again
FIX_OPTION_START  :: "start"  // the card's agent.start operation
FIX_OPTION_OPEN   :: "open"   // the client opens the ticket
FIX_OPTION_CANCEL :: "cancel" // the client asks, then cancels the ticket

Fix_Card :: struct {
	sentence: string,
	options:  []contracts.User_Ask_Option,
}

// fix_card_for: ok=false when the block is not the hub's (an agent's question).
// Read-only; temp-allocated.
fix_card_for :: proc(svc: ^Service, task: domain.Task) -> (card: Fix_Card, ok: bool) {
	raw := blocked_on_without_hold(task.blocked_on_json)
	if raw == "" do return {}, false
	if is_agent_not_running_block(raw) {
		bridge := jsonx.extract_string(raw, "bridge_id", "", true, context.temp_allocator)
		sentence := "Its agent is not running."
		if recovery_bridge_offline(svc, bridge) {
			sentence = "Its machine is offline."
		} else if reason := jsonx.extract_string(raw, RECOVERY_ESCALATED, "", true, context.temp_allocator); reason != "" {
			sentence = escalation_sentence(reason, "agent_not_running")
		}
		return {sentence, fix_options({FIX_OPTION_START, "Start agent", ""})}, true
	}
	reason := jsonx.extract_string(raw, "reason", "", true, context.temp_allocator)
	if jsonx.extract_string(raw, "kind", "", true, context.temp_allocator) == "human" {
		switch reason {
		case "merge_conflict":
			return {"Its finished branch has a merge conflict that needs you.", fix_options({FIX_OPTION_RETRY, "Let the agent retry", ""})}, true
		case RECOVERY_ESCALATED:
			escalation := jsonx.extract_string(raw, "escalation", "", true, context.temp_allocator)
			cause := jsonx.extract_string(raw, "cause", "", true, context.temp_allocator)
			label := "Accept the change" if escalation == "review_gate_weakened" else "Try again"
			return {escalation_sentence(escalation, cause), fix_options({FIX_OPTION_RETRY, label, ""})}, true
		// Recovery is off (or the ticket is held): an answer cannot grant a
		// spent budget, so no button promises that.
		case "oscillation": return {"It is stuck in review rounds.", nil}, true
		case "budget_exhausted": return {"It is out of attempts.", nil}, true
		}
	}
	// The coordinator asked about a recovery without giving choices.
	if task_is_recovery(task) && task.blocked_on_json != "" {
		return {"The coordinator needs your help to recover a ticket.", fix_options({FIX_OPTION_RETRY, "Let the coordinator decide", ""})}, true
	}
	return {}, false
}

// fix_card_placement: the same for a ticket that cannot be placed. Its answer
// is a configuration change, so there is nothing to retry here.
fix_card_placement :: proc(offline: bool) -> Fix_Card {
	return {"Its machine is offline." if offline else "It cannot start on its machine.", fix_options({})}
}

// fix_option_answer is the answer recorded when the user picks a hub option of
// this block; "" = the option does not answer it.
fix_option_answer :: proc(svc: ^Service, task: domain.Task, option_id: string) -> string {
	if option_id != FIX_OPTION_RETRY do return ""
	card, ok := fix_card_for(svc, task)
	if !ok do return ""
	for option in card.options do if option.id == option_id do return option.label
	return ""
}

// recovery_ask_shape: a coordinator escalates a recovery to the user with one
// sentence and two or three choices. A block without an ask (an older client)
// is still accepted; its card gets the hub's buttons.
@(private = "package")
recovery_ask_shape :: proc(task: domain.Task, waiting, ask_json: string) -> domain.Domain_Error {
	if ask_json == "" || !task_is_recovery(task) do return {}
	switch jsonx.extract_string(waiting, "kind", "", true, context.temp_allocator) {
	case "human", "user":
	case: return {}
	}
	ask, why := contracts.user_ask_parse(ask_json)
	if why == "" && len(ask.gist) == 1 && len(ask.options) >= 2 && len(ask.options) <= 3 do return {}
	return domain.domain_error(.Validation_Failed, "escalate a recovery task with one --gist sentence and two or three --option choices", `{"code":"recovery_ask_shape"}`)
}

@(private = "file")
fix_options :: proc(first: contracts.User_Ask_Option) -> []contracts.User_Ask_Option {
	out := make([dynamic]contracts.User_Ask_Option, 0, 3, context.temp_allocator)
	if first.id != "" do append(&out, first)
	append(&out, contracts.User_Ask_Option{id = FIX_OPTION_OPEN, label = "Open ticket"}, contracts.User_Ask_Option{id = FIX_OPTION_CANCEL, label = "Cancel ticket"})
	return out[:]
}

@(private = "file")
escalation_sentence :: proc(reason, cause: string) -> string {
	what := "it stopped"
	switch cause {
	case "oscillation": what = "it is stuck in review rounds"
	case "budget_exhausted": what = "it is out of attempts"
	case "agent_not_running": what = "its agent is not running"
	case "unplaceable": what = "it cannot be placed on a machine"
	}
	switch reason {
	case "failed_again": return fmt.tprintf("It was recovered once and failed again: %s.", what)
	case "recovery_cancelled": return fmt.tprintf("Its recovery was cancelled while %s.", what)
	case "recovery_stuck": return fmt.tprintf("The coordinator could not finish this recovery: %s.", what)
	case "review_gate_weakened": return "Its recovery changed who must review it."
	case "no_coordinator": return fmt.tprintf("The chain has no coordinator to recover it, and %s.", what)
	case "coordinator_holds_ticket": return fmt.tprintf("The coordinator cannot recover its own ticket: %s.", what)
	case "coordinator_down": return fmt.tprintf("The coordinator is not running, and %s.", what)
	}
	return fmt.tprintf("It could not be recovered: %s.", what)
}
