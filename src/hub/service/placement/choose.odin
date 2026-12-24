package placement

// choose_bridge (C4 plan rev 3 §3.2, increment 4.1): the bridge for new work when
// nothing names one. Used by POST /agent-instances and POST /task-chains with no
// bridge_id, by task dispatch when resolve_placement finds nothing, and by
// GET /placement/preview. Local first; the remote bridge otherwise.
//
//   situation                                                     choice
//   a local bridge online, eligible and launchable                the best by rank_before
//   else remote record sleeping|starting|connected|draining,
//        launchable by its recorded catalogue, admission ok       the remote bridge
//   remote active but admission says no                           remote_<reason>
//   remote needs_reenroll                                         remote_needs_reenroll
//   no remote record, or disabled, and no local bridge            no_bridge_enable_remote (Enable card)
//   local bridges exist but none can run it, and no remote        no_eligible_bridge
//
// A resolved placement (task pin, fleet row, directory, coordinator) is honoured by
// its callers and never reaches here: a chain tied to an offline local bridge waits
// for it. choose_bridge has no side effects: it never starts a bridge or clears a hold.

import "core:strings"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import project "odin_test:hub/service/project"

REASON_NO_BRIDGE_ENABLE_REMOTE :: "no_bridge_enable_remote"
REASON_NO_ELIGIBLE_BRIDGE :: "no_eligible_bridge"
// The card action that opens Settings at the cloud bridge (C6 owns the page; 4.4
// wires the button).
ACTION_ENABLE_REMOTE_BRIDGE :: "enable_remote_bridge"

Choice :: struct {
	bridge_id:        string, // "" when refused
	remote:           bool,
	remote_state:     string, // the record's state when remote ("sleeping", …)
	// The remote bridge is not live: a launch must start it first (4.2a / 4.2b).
	waits_for_start:  bool,
	provider, provider_profile, model: string,
	// Refusal: a placement reason, a sentence for the user, and the card action
	// ("" or ACTION_ENABLE_REMOTE_BRIDGE).
	reason, message, action: string,
}

choice_ok :: proc(c: Choice) -> bool {return c.bridge_id != ""}

// choose_bridge picks a bridge for owner's agent. provider/model narrow the choice
// ("" = any). Strings in the result belong to allocator.
choose_bridge :: proc(s: ^Service, owner, agent_id, provider_name, model: string, allocator := context.temp_allocator) -> (Choice, domain.Domain_Error) {
	if s == nil || s.bridges == nil do return {}, domain.domain_error(.Internal_Error, "placement is not configured")
	rules: []Rule
	if provider_name != "" {
		r := make([]Rule, 1, context.temp_allocator)
		r[0] = Rule{position = 0, bridge_id = ANY, provider = provider_name, model = model if model != "" else ANY, tier = .Preferred}
		rules = r
	}
	// 1. Local: online, live, eligible and launchable. Remote bridges never compete here.
	{
		all := candidates(s, Requirements{owner = owner, agent_id = agent_id, local_only = true}, context.temp_allocator)
		defer candidates_destroy(all, context.temp_allocator)
		ordered := match(rules, all, context.temp_allocator)
		defer delete(ordered, context.temp_allocator)
		if len(ordered) > 0 {
			c := ordered[0]
			return Choice{
				bridge_id = strings.clone(c.bridge_id, allocator), provider = strings.clone(c.provider, allocator),
				provider_profile = strings.clone(c.provider_profile, allocator), model = strings.clone(c.model, allocator),
			}, {}
		}
	}
	has_local := false
	{
		bridges, err := iface.bridge_list_by_owner(s.bridges, domain.User_ID(owner))
		defer {for &b in bridges do domain.bridge_destroy(&b); delete(bridges)}
		if err.code != .None do return {}, err
		for b in bridges do if b.kind != "remote" && b.revoked_at == "" && b.status != .Revoked do has_local = true
	}
	// 2. Remote.
	rec: domain.Remote_Bridge
	found := false
	if s.remote_bridges != nil {
		err: domain.Domain_Error
		rec, found, err = iface.remote_bridge_get(s.remote_bridges, domain.User_ID(owner))
		if err.code != .None do return {}, err
	}
	if !found || rec.state == .Disabled || rec.bridge_id == "" && rec.state != .Needs_Reenroll {
		if has_local do return refused(REASON_NO_ELIGIBLE_BRIDGE, "None of your bridges can run this agent right now.", ""), {}
		return refused(REASON_NO_BRIDGE_ENABLE_REMOTE, "No bridge can run this. Enable remote bridge.", ACTION_ENABLE_REMOTE_BRIDGE), {}
	}
	if rec.state == .Needs_Reenroll do return refused(REASON_REMOTE_REENROLL, "Your cloud bridge must be set up again.", ""), {}
	if s.admission != nil {
		if ok, why := s.admission(s.admission_ctx, owner); !ok do return refused(admission_reason(why), admission_sentence(why), ""), {}
	}
	b, bfound, berr := iface.bridge_get_bridge(s.bridges, rec.bridge_id)
	defer domain.bridge_destroy(&b)
	if berr.code != .None do return {}, berr
	// The record names a bridge that is gone, revoked or not yet enrolled: nothing to run on.
	if !bfound || string(b.owner_user_id) != owner || b.revoked_at != "" || b.status == .Revoked || b.enrollment_pending_until != "" || b.plan_disabled_at != "" {
		if has_local do return refused(REASON_NO_ELIGIBLE_BRIDGE, "None of your bridges can run this agent right now.", ""), {}
		return refused(REASON_NO_BRIDGE_ENABLE_REMOTE, "No bridge can run this. Enable remote bridge.", ACTION_ENABLE_REMOTE_BRIDGE), {}
	}
	// Launchable by its recorded catalogue (the image seed before its first connect,
	// the last report after). Liveness and draining are the launch's concern (4.2a).
	if agent_id != "" {
		support, sfound, serr := iface.agent_get_support(s.agents, agent_id, b.bridge_id)
		defer support_destroy(support)
		if serr.code != .None && serr.code != .Not_Found do return {}, serr
		if sfound && !support.enabled do return refused(REASON_NO_ELIGIBLE_BRIDGE, "Your cloud bridge cannot run this agent: it is disabled there.", ""), {}
	}
	catalog, ce := iface.provider_catalog_list(s.providers.repo)
	defer domain.provider_catalog_destroy(catalog)
	if ce.code != .None do return {}, ce
	remote_all := make([dynamic]Candidate, context.temp_allocator)
	append_bridge_candidates(s, b, catalog, &remote_all, context.temp_allocator)
	defer for c in remote_all do candidate_destroy(c, context.temp_allocator)
	ordered := match(rules, remote_all[:], context.temp_allocator)
	defer delete(ordered, context.temp_allocator)
	if len(ordered) == 0 do return refused(REASON_NO_ELIGIBLE_BRIDGE, "Your cloud bridge cannot run this agent: the provider or model is not available there.", ""), {}
	c := ordered[0]
	live := b.status == .Online && project.bridge_is_connected(s.registry, b)
	return Choice{
		bridge_id = strings.clone(b.bridge_id, allocator), remote = true,
		remote_state = domain.remote_bridge_state_string(rec.state),
		waits_for_start = !live || rec.state == .Draining,
		provider = strings.clone(c.provider, allocator), provider_profile = strings.clone(c.provider_profile, allocator),
		model = strings.clone(c.model, allocator),
	}, {}
}

@(private = "file")
refused :: proc(reason, message, action: string) -> Choice {
	return Choice{reason = reason, message = message, action = action}
}

// Admission refusals as placement reasons (shared rules §3; the admission reasons are
// remote_bridge.ADMISSION_*). Constants: no allocation.
REASON_REMOTE_LIMIT_REACHED :: "remote_limit_reached"
REASON_REMOTE_PAUSED :: "remote_paused"
REASON_REMOTE_USER_STOP :: "remote_user_stop"
REASON_REMOTE_PLAN_REQUIRED :: "remote_plan_required"
REASON_REMOTE_ADMISSION_REFUSED :: "remote_admission_refused"

admission_reason :: proc(why: string) -> string {
	switch why {
	case "limit_reached": return REASON_REMOTE_LIMIT_REACHED
	case "paused":        return REASON_REMOTE_PAUSED
	case "user_stop":     return REASON_REMOTE_USER_STOP
	case "plan_required": return REASON_REMOTE_PLAN_REQUIRED
	}
	return REASON_REMOTE_ADMISSION_REFUSED
}

// admission_refusal is the refused Choice for an admission reason (start_begin's
// synchronous refusal and the pending-start cards use the same sentence).
admission_refusal :: proc(why: string) -> Choice {
	return refused(admission_reason(why), admission_sentence(why), "")
}

// Pending starts (C4.2a, plan rev 3 §3.3): the reasons a start on a remote bridge is
// refused or its pending start is cleared, and the card actions they carry.
REASON_REMOTE_NOT_CONFIGURED :: "remote_not_configured"
REASON_REMOTE_START_FAILED :: "remote_start_failed"
REASON_REMOTE_CATALOGUE_MISSING :: "remote_catalogue_missing"
REASON_REMOTE_CATALOGUE_MISMATCH :: "remote_catalogue_mismatch"
REASON_REMOTE_LAUNCH_FAILED :: "remote_launch_failed"
// Retry: POST /api/v1/remote-bridge/retry-start (4.2b wires the route and the button).
ACTION_RETRY_REMOTE_START :: "retry_remote_start"
// Start again: the normal instance start route.
ACTION_START_INSTANCE :: "start_instance"

// remote_status_refusal is the refused Choice for a remote start answer that is not a
// wait. kind names the remote_bridge.Start_Status_Kind ("off", "reenroll",
// "not_configured", "start_failed"); this package does not import remote_bridge.
remote_status_refusal :: proc(kind: string) -> Choice {
	switch kind {
	case "off":            return refused(REASON_REMOTE_DISABLED, "Your cloud bridge is turned off. Enable remote bridge.", ACTION_ENABLE_REMOTE_BRIDGE)
	case "reenroll":       return refused(REASON_REMOTE_REENROLL, "Your cloud bridge must be set up again.", "")
	case "not_configured": return refused(REASON_REMOTE_NOT_CONFIGURED, "Cloud bridges are not available on this hub.", "")
	}
	return refused(REASON_REMOTE_START_FAILED, "Your cloud bridge could not start.", ACTION_RETRY_REMOTE_START)
}

@(private = "file")
admission_sentence :: proc(why: string) -> string {
	switch why {
	case "limit_reached": return "Your cloud bridge has reached its usage limit."
	case "paused":        return "Cloud bridges are paused on this hub."
	case "user_stop":     return "You stopped your cloud bridge. Launching from here will start it."
	case "plan_required": return "The cloud bridge is part of the Hobbyist plan. Upgrade to use it."
	}
	return "Your cloud bridge cannot take new work right now."
}

// choice_error is the HTTP refusal for a refused choice: Conflict with
// {"code": reason, "action": action}.
choice_error :: proc(c: Choice) -> domain.Domain_Error {
	e := domain.domain_error(.Conflict, c.message)
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, `{"code":"`); strings.write_string(&b, c.reason); strings.write_string(&b, `"`)
	if c.action != "" {strings.write_string(&b, `,"action":"`); strings.write_string(&b, c.action); strings.write_string(&b, `"`)}
	strings.write_string(&b, "}")
	e.details_json = strings.to_string(b)
	e.cause = c.reason
	return e
}
