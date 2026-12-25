// The monthly hour limit and the usage alert (C5.3; plan
// docs/plans/c5-idle-limits-increments.md §3.4, §3.6).
//
//   admission       refuses limit_reached while the month's usage is at or over
//                   monthly_hour_limit (derived live, like plan_required: a raise or a
//                   new month admits again with nothing stored to clear)
//   limits_all      the reaper sweep, per owner: clears a limit hold the month no
//                   longer justifies (month rollover, or a raise), drains a running
//                   bridge at the limit when limit_drains is set, and raises the
//                   alert once per month
//   settings_put    a raise: clears the limit hold, re-arms the alert and re-runs
//                   placement (settings.odin)
//
// Running work and the limit: the plan's drain at the limit relies on C3.6's
// drain-time WIP push as the checkpoint. Until C3.6 is merged, Service.limit_drains is
// false and the limit refuses NEW work only: running work keeps going until its idle
// stop. With limit_drains set, a connected bridge at the limit is drained with the
// limit hold (drain(.Limit_Reached)) and a sleeping one with a running container is
// stopped by the monitor (its held sleeping case).
package remote_bridge

import "core:fmt"
import domain "odin_test:hub/domain"
import platform "odin_test:hub/platform"
import iface "odin_test:hub/repository/iface"

// Usage_Alert_Hook raises the owner's usage alert (one attention card): usage crossed
// alert_percent of monthly_hour_limit in month. Called once per owner per month (and
// again after a raise re-arms it), after alerted_month is stored.
Usage_Alert_Hook :: proc(ctx: rawptr, owner: domain.User_ID, month: string, percent, limit_hours: int)

with_usage_alert :: proc(svc: ^Service, hook: Usage_Alert_Hook, ctx: rawptr) {
	svc.usage_alert = hook
	svc.usage_alert_ctx = ctx
}

// Limit_State is the owner's month against their limit.
Limit_State :: struct {
	month:    string,
	seconds:  i64,
	settings: domain.Remote_Bridge_Settings,
	reached:  bool, // seconds >= monthly_hour_limit hours
	percent:  int,  // floor(seconds * 100 / limit)
}

limit_state :: proc(svc: ^Service, owner: domain.User_ID) -> (Limit_State, domain.Domain_Error) {
	month, ok := current_month(svc)
	if !ok do return {}, domain.domain_error(.Internal_Error, "the clock has no time")
	s, serr := settings_get(svc, owner)
	if serr.code != .None do return {}, serr
	secs, uerr := usage_seconds(svc, owner, month)
	if uerr.code != .None do return {}, uerr
	out := Limit_State{month = month, seconds = secs, settings = s}
	limit := i64(s.monthly_hour_limit) * 3600
	if limit > 0 {
		out.reached = secs >= limit
		out.percent = int(secs * 100 / limit)
	}
	return out, {}
}

// limit_admission: ADMISSION_LIMIT_REACHED while the month's usage is at the limit,
// else ''. A failed read fails closed with its error.
limit_admission :: proc(svc: ^Service, owner: domain.User_ID) -> (string, domain.Domain_Error) {
	if svc.repo == nil do return "", {} // no store wired (unit fixtures)
	st, err := limit_state(svc, owner)
	if err.code != .None do return "", err
	return ADMISSION_LIMIT_REACHED if st.reached else "", {}
}

// limits_all runs the limit and alert rules for every owner with a cloud bridge
// record (reaper, every full sweep, after idle_all). Returns the bridges drained.
limits_all :: proc(svc: ^Service, worker: ^Worker_Client) -> (int, domain.Domain_Error) {
	if svc == nil || svc.repo == nil do return 0, {}
	rows, err := iface.remote_bridge_list_in_states(svc.repo, []domain.Remote_Bridge_State{.Starting, .Connected, .Draining, .Sleeping, .Needs_Reenroll, .Disabled})
	if err.code != .None do return 0, err
	drained := 0
	for rec in rows {
		st, serr := limit_state(svc, rec.owner_user_id)
		if serr.code != .None {
			fmt.eprintfln("hub: remote bridge limit check for %s failed: %s", string(rec.owner_user_id), serr.message)
			continue
		}
		// A limit hold the month no longer justifies: the first sweep of a new month,
		// or a raise whose clear did not run. Cleared before any drain below.
		if rec.hold_reason == HOLD_IDS[.Limit] && !st.reached {
			if _, cerr := hold_clear_real(svc, rec.owner_user_id, .Limit); cerr.code != .None {
				fmt.eprintfln("hub: remote bridge limit hold of %s not cleared: %s", string(rec.owner_user_id), cerr.message)
			}
		}
		if st.reached && svc.limit_drains && rec.hold_reason == "" && is_active(rec.state) {
			if r, derr := drain(svc, rec.owner_user_id, worker, .Limit_Reached); derr.code == .None && r == .Drained do drained += 1
		}
		limit_alert(svc, rec.owner_user_id, st)
	}
	return drained, {}
}

// limit_alert raises the month's usage alert once: alerted_month moves to the month
// by compare-and-set, and only the sweep that moved it calls the hook. With no hook
// wired (the attention card lands in C6.5) nothing is stored, so the month's one
// alert is not spent before anyone can be told.
limit_alert :: proc(svc: ^Service, owner: domain.User_ID, st: Limit_State) {
	if svc.usage_alert == nil do return
	if st.settings.alert_percent <= 0 || st.percent < st.settings.alert_percent do return
	if st.settings.alerted_month == st.month do return
	moved, err := iface.remote_bridge_set_alerted(svc.repo, owner, st.month, st.settings.alerted_month, platform.clock_now(svc.clock))
	if err.code != .None {
		fmt.eprintfln("hub: remote bridge usage alert for %s not stored: %s", string(owner), err.message)
		return
	}
	if moved do svc.usage_alert(svc.usage_alert_ctx, owner, st.month, st.percent, st.settings.monthly_hour_limit)
}

// limit_rearm clears the stored alert month so the next sweep alerts again if usage
// is still over alert_percent under the new limit (a raise).
limit_rearm :: proc(svc: ^Service, owner: domain.User_ID, alerted_month: string) -> domain.Domain_Error {
	if alerted_month == "" do return {}
	_, err := iface.remote_bridge_set_alerted(svc.repo, owner, "", alerted_month, platform.clock_now(svc.clock))
	return err
}
