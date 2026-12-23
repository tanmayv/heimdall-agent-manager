package taskv2

import "core:fmt"
import "core:strings"
import "core:unicode"
import "core:unicode/utf8"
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
FIX_OPTION_ENABLE_REMOTE :: "enable_remote_bridge" // the client opens Settings at the cloud bridge (C4.4 wires it)

Fix_Card :: struct {
	sentence: string,
	error:    string, // why the agent did not start, shown under the sentence; "" = no line
	options:  []contracts.User_Ask_Option,
}

// fix_card_for: ok=false when the block is not the hub's (an agent's question).
// Read-only; temp-allocated.
fix_card_for :: proc(svc: ^Service, task: domain.Task) -> (card: Fix_Card, ok: bool) {
	raw := blocked_on_without_hold(task.blocked_on_json)
	if raw == "" do return {}, false
	if is_agent_not_running_block(raw) {
		bridge := jsonx.extract_string(raw, "bridge_id", "", true, context.temp_allocator)
		sentence, error := "Its agent is not running.", block_launch_error(raw)
		if recovery_bridge_offline(svc, bridge) {
			sentence, error = "Its machine is offline.", ""
		} else if reason := jsonx.extract_string(raw, RECOVERY_ESCALATED, "", true, context.temp_allocator); reason != "" {
			sentence = escalation_sentence(reason, "agent_not_running")
			// This one is about the reviewers, not about the agent's start.
			if reason == "review_gate_weakened" do error = ""
		}
		return {sentence, error, fix_options({FIX_OPTION_START, "Start agent", ""})}, true
	}
	reason := jsonx.extract_string(raw, "reason", "", true, context.temp_allocator)
	if jsonx.extract_string(raw, "kind", "", true, context.temp_allocator) == "human" {
		switch reason {
		case "merge_conflict":
			return {"Its finished branch has a merge conflict that needs you.", "", fix_options({FIX_OPTION_RETRY, "Let the agent retry", ""})}, true
		case RECOVERY_ESCALATED:
			escalation := jsonx.extract_string(raw, "escalation", "", true, context.temp_allocator)
			cause := jsonx.extract_string(raw, "cause", "", true, context.temp_allocator)
			label := "Accept the change" if escalation == "review_gate_weakened" else "Try again"
			return {escalation_sentence(escalation, cause), "", fix_options({FIX_OPTION_RETRY, label, ""})}, true
		// Recovery is off (or the ticket is held): an answer cannot grant a
		// spent budget, so no button promises that.
		case "oscillation": return {"It is stuck in review rounds.", "", nil}, true
		case "budget_exhausted": return {"It is out of attempts.", "", nil}, true
		}
	}
	// The coordinator asked about a recovery without giving choices.
	if task_is_recovery(task) && task.blocked_on_json != "" {
		return {"The coordinator needs your help to recover a ticket.", "", fix_options({FIX_OPTION_RETRY, "Let the coordinator decide", ""})}, true
	}
	return {}, false
}

LAUNCH_ERROR_MAX :: 160 // characters, with the ellipsis

// What a block's reason says when no error was recorded.
NO_LAUNCH_ERROR :: "launch failed before startup confirmation"

// block_launch_error: the error an agent_not_running block carries, without the
// agent, provider, model and bridge its reason names. Blocks written before the
// launch_error field have it only at the end of their reason.
@(private = "file")
block_launch_error :: proc(raw: string) -> string {
	if error, found := jsonx.extract_string_found(raw, "launch_error", true, context.temp_allocator); found do return launch_error_line(error)
	reason := jsonx.extract_string(raw, "reason", "", true, context.temp_allocator)
	for marker in ([]string{" is not running: ", " failed to start: "}) {
		at := strings.index(reason, marker)
		if at < 0 do continue
		error := strings.trim_space(reason[at+len(marker):])
		// The reason may end in the instance's runtime status.
		for status in ([]string{"failed", "stopped", "unreachable", "stopping", "starting", "launching", "running", "unknown"}) {
			suffix := fmt.tprintf("(%s)", status)
			if !strings.has_suffix(error, suffix) do continue
			error = strings.trim_space(error[:len(error)-len(suffix)])
			break
		}
		return "" if error == NO_LAUNCH_ERROR else launch_error_line(reason_error(error))
	}
	return ""
}

// reason_error drops the instance a reason of an older block starts with (see
// Launch_Failure); "" when it says nothing more than that instance's status.
@(private = "file")
reason_error :: proc(text: string) -> string {
	LEAD :: "instance inst_"
	if !strings.has_prefix(text, LEAD) do return text
	space := strings.index_byte(text[len(LEAD):], ' ')
	if space < 0 do return text
	rest := text[len(LEAD)+space+1:]
	if rest == "was stopped by the user" do return "stopped by the user"
	if strings.has_prefix(rest, "has no launchable runtime:") do return strings.trim_space(rest[len("has no launchable runtime:"):])
	if strings.has_prefix(rest, "is pinned to ") {
		BRIDGE :: "), which is no longer available on bridge "
		at := strings.index(rest, BRIDGE)
		if at < 0 do return text
		rest = rest[at+len(BRIDGE):]
		colon := strings.index(rest, ":")
		if colon < 0 do return text
		return strings.trim_space(strings.trim_suffix(rest[colon+1:], "; reconfigure the instance or run Fleet Apply"))
	}
	if rest != "is" && !strings.has_prefix(rest, "is ") do return text
	rest = strings.trim_space(rest[len("is"):])
	// One word of status, then the error when there is one.
	end := 0
	for end < len(rest) && (rest[end] >= 'a' && rest[end] <= 'z' || rest[end] == '_') do end += 1
	if end == len(rest) do return ""
	if rest[end] != ':' do return text
	return strings.trim_space(rest[end+1:])
}

// launch_error_line makes an error one line of plain text: no invalid UTF-8, no
// control, format or terminal color characters, at most LAUNCH_ERROR_MAX runes.
launch_error_line :: proc(text: string) -> string {
	runes := make([dynamic]rune, 0, LAUNCH_ERROR_MAX + 1, context.temp_allocator)
	space := false
	for i := 0; i < len(text) && len(runes) <= LAUNCH_ERROR_MAX; {
		// A terminal sequence (ESC [ ... final byte) goes as a whole.
		if text[i] == 0x1b && i + 1 < len(text) && text[i+1] == '[' {
			i += 2
			for i < len(text) && text[i] >= 0x20 && text[i] < 0x40 do i += 1
			if i < len(text) && text[i] >= 0x40 && text[i] < 0x7f do i += 1
			continue
		}
		r, size := utf8.decode_rune_in_string(text[i:])
		i += size
		if r == utf8.RUNE_ERROR && size <= 1 do continue
		if unicode.is_space(r) || r == 0x2028 || r == 0x2029 {
			space = len(runes) > 0
			continue
		}
		// C0 and C1 controls, zero-width and direction marks, byte order mark.
		if r < 0x20 || r >= 0x7f && r < 0xa0 || r >= 0x200b && r <= 0x200f || r >= 0x202a && r <= 0x202e || r >= 0x2060 && r <= 0x206f || r == 0xfeff do continue
		if space do append(&runes, ' ')
		space = false
		append(&runes, r)
	}
	if len(runes) > LAUNCH_ERROR_MAX {
		resize(&runes, LAUNCH_ERROR_MAX - 1)
		append(&runes, '…')
	}
	return utf8.runes_to_string(runes[:], context.temp_allocator)
}

// fix_card_placement: the same for a ticket that cannot be placed. Its answer
// is a configuration change, so there is nothing to retry here.
fix_card_placement :: proc(offline: bool) -> Fix_Card {
	return {"Its machine is offline." if offline else "It cannot start on its machine.", "", fix_options({})}
}

// fix_card_placement_for: the card sentence for these failures. A remote bridge that
// must be set up again or is turned off says so (C1.4; the wording of its action is
// C6's); otherwise the offline / cannot-start sentence.
fix_card_placement_for :: proc(svc: ^Service, failures: []Placement_Failure) -> Fix_Card {
	for f in failures {
		if f.reason == REASON_REMOTE_REENROLL do return {"Its cloud bridge must be set up again.", "", fix_options({})}
		if f.reason == REASON_REMOTE_DISABLED do return {"Its cloud bridge is turned off.", "", fix_options({})}
		if f.reason == REASON_NO_BRIDGE_ENABLE_REMOTE do return {"No bridge can run this.", "", fix_options({id = FIX_OPTION_ENABLE_REMOTE, label = "Enable remote bridge"})}
		if f.reason == REASON_REMOTE_LIMIT_REACHED do return {"Its cloud bridge has reached its usage limit.", "", fix_options({})}
		if f.reason == REASON_REMOTE_PAUSED do return {"Cloud bridges are paused on this hub.", "", fix_options({})}
		if f.reason == REASON_REMOTE_USER_STOP do return {"You stopped its cloud bridge.", "", fix_options({})}
		if f.reason == REASON_REMOTE_PLAN_REQUIRED do return {"Its cloud bridge is part of the Hobbyist plan. Upgrade in Settings › Account to use it.", "", fix_options({})}
	}
	return fix_card_placement(placement_offline(svc, failures))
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
	// Sandboxed agents (recovery_sandbox.odin).
	case "sandbox_launch_refused": return "Its sandbox launch was refused (credential, policy or mounts on the bridge); retrying will not help until that is fixed."
	case "sandbox_repeated_oom": return "Its sandbox was killed for using too much memory twice in 30 minutes."
	case "sandbox_restarts_spent": return "Its sandboxed agent kept stopping: 3 automatic restarts in 30 minutes did not help."
	}
	return fmt.tprintf("It could not be recovered: %s.", what)
}
