// The kill switch (C5.4; plan docs/plans/c5-idle-limits-increments.md §3.7). User
// decision: BOTH an operator-wide switch and a per-account pause, with the same
// mechanics.
//
//   operator-wide   `ham-hub remote-bridges pause|resume` on the hub host writes the
//                   hub_remote_bridge_switch row (migration remote_bridge_009); there is
//                   no HTTP route. HEIMDALL_REMOTE_BRIDGES_PAUSED=1 forces paused. The
//                   running hub records that it is forced (env_forced, written by its
//                   sweep), so the CLI, another process, refuses resume either way.
//   per account     `ham-hub remote-bridges pause|resume --owner <user_id>`: a
//                   remote_bridge_paused_owners row, whatever the owner's record state
//                   (or none yet: an account can be paused ahead of its Enable). It is
//                   NOT the record's hold column, so it never overwrites the owner's
//                   own Stop (user_stop) or the limit hold, and resume never lifts them.
//
// While paused (either kind, for the accounts it covers):
//   admission       refuses 'paused': every start path and C6's Enable
//   monitor         drains every connected bridge (later hellos included) and stops a
//                   sleeping record's running container (stop_unconnected); paused
//                   records with a container are read at the prompt pace (10 s)
//
// Failed reads: admission fails closed (a refused start is retried later). The sweep
// never stops work on a failed read: it keeps the last switch value it read (the env
// force until the first read), and treats no account as paused for that sweep.
//
// A CLI write moves the switch row's version (the per-account pause too), so the
// running hub notices it at its next sweep and re-runs placement (on_changed).
package remote_bridge

import "core:fmt"
import domain "odin_test:hub/domain"
import platform "odin_test:hub/platform"
import iface "odin_test:hub/repository/iface"

ENV_FORCE_MESSAGE :: "HEIMDALL_REMOTE_BRIDGES_PAUSED is set for the hub: cloud bridges stay paused until it is removed and the hub restarted"

// with_env_paused applies HEIMDALL_REMOTE_BRIDGES_PAUSED (read once at startup).
with_env_paused :: proc(svc: ^Service, paused: bool) {
	svc.env_paused = paused
	svc.switch_last_paused = paused
}

// hub_paused answers whether the operator-wide switch is on (the env force or the
// row). A failed read answers paused with the error: admission fails closed.
hub_paused :: proc(svc: ^Service) -> (bool, domain.Domain_Error) {
	if svc == nil do return false, {}
	if svc.env_paused do return true, {}
	if svc.repo == nil do return false, {} // no store wired (unit fixtures)
	sw, err := iface.remote_bridge_switch_get(svc.repo)
	if err.code != .None do return true, err
	return sw.paused, {}
}

// account_paused answers whether the owner's account is paused (a failed read
// answers paused with the error).
account_paused :: proc(svc: ^Service, owner: domain.User_ID) -> (bool, domain.Domain_Error) {
	if svc == nil || svc.repo == nil do return false, {}
	paused, err := iface.remote_bridge_owner_paused(svc.repo, owner)
	if err.code != .None do return true, err
	return paused, {}
}

// pause_admission: ADMISSION_PAUSED while the hub or the owner's account is paused.
pause_admission :: proc(svc: ^Service, owner: domain.User_ID) -> (string, domain.Domain_Error) {
	hub, herr := hub_paused(svc)
	if herr.code != .None do return "", herr
	if hub do return ADMISSION_PAUSED, {}
	acct, aerr := account_paused(svc, owner)
	if aerr.code != .None do return "", aerr
	return ADMISSION_PAUSED if acct else "", {}
}

// set_hub_paused is the CLI's operator-wide pause or resume. Resume is refused while
// the env force is set, in this process or as recorded by the running hub.
set_hub_paused :: proc(svc: ^Service, paused: bool, actor: string) -> domain.Domain_Error {
	if !paused {
		if svc.env_paused do return domain.domain_error(.Conflict, ENV_FORCE_MESSAGE)
		sw, err := iface.remote_bridge_switch_get(svc.repo)
		if err.code != .None do return err
		if sw.env_forced do return domain.domain_error(.Conflict, ENV_FORCE_MESSAGE)
	}
	if err := iface.remote_bridge_switch_set(svc.repo, paused, actor, platform.clock_now(svc.clock)); err.code != .None do return err
	if !paused && svc.on_changed != nil do svc.on_changed(svc.on_changed_ctx)
	return {}
}

// Pause_Owner_Result is what pause_owner did.
Pause_Owner_Result :: struct {
	newly_paused: bool,         // false: the account was already paused
	drained:      Drain_Result, // a connected bridge was drained (else Nothing)
}

// pause_owner is the per-account pause: the account's pause row (any record state, or
// none yet), then a drain of a connected bridge. A sleeping bridge's running container
// is stopped by the monitor. The switch version moves so a running hub notices.
pause_owner :: proc(svc: ^Service, owner: domain.User_ID, worker: ^Worker_Client, actor: string) -> (Pause_Owner_Result, domain.Domain_Error) {
	if owner == "" do return {}, domain.domain_error(.Validation_Failed, "owner is required")
	now := platform.clock_now(svc.clock)
	newly, err := iface.remote_bridge_owner_pause_set(svc.repo, owner, actor, now)
	if err.code != .None do return {}, err
	out := Pause_Owner_Result{newly_paused = newly}
	_ = iface.remote_bridge_switch_bump(svc.repo, actor, now)
	rec, found, gerr := iface.remote_bridge_get(svc.repo, owner)
	if gerr.code != .None do return out, gerr
	if found && rec.state == .Connected {
		r, derr := drain(svc, owner, worker, .Account_Paused, .System, actor)
		out.drained = r
		if derr.code != .None do return out, derr
	}
	return out, {}
}

// resume_owner lifts the account's pause (re-running placement) and moves the switch
// version. The record's own hold, if any, is untouched. Answer: whether it was paused.
resume_owner :: proc(svc: ^Service, owner: domain.User_ID, actor: string) -> (bool, domain.Domain_Error) {
	if owner == "" do return false, domain.domain_error(.Validation_Failed, "owner is required")
	cleared, err := iface.remote_bridge_owner_pause_clear(svc.repo, owner)
	if err.code != .None || !cleared do return cleared, err
	_ = iface.remote_bridge_switch_bump(svc.repo, actor, platform.clock_now(svc.clock))
	if svc.on_changed != nil do svc.on_changed(svc.on_changed_ctx)
	return true, {}
}

// Pause_View is one monitor sweep's view of the kill switch.
Pause_View :: struct {
	hub:      bool,
	accounts: map[domain.User_ID]bool, // temp allocator; nil when none or unread
}

pause_view_covers :: proc(v: Pause_View, owner: domain.User_ID) -> (paused: bool, reason_hub: bool) {
	if v.hub do return true, true
	return v.accounts[owner], false
}

// pause_sweep reads the switch once per monitor sweep. It records the env force for
// the CLI, re-runs placement when the row's version moved since the last sweep (a CLI
// change), and never stops work on a failed read (see the header).
pause_sweep :: proc(svc: ^Service) -> Pause_View {
	if svc.repo == nil do return {hub = svc.env_paused}
	view: Pause_View
	sw, err := iface.remote_bridge_switch_get(svc.repo)
	if err.code != .None {
		fmt.eprintfln("hub: remote bridge kill switch not read: %s; keeping the last value read", err.message)
		view.hub = svc.switch_last_paused || svc.env_paused
	} else {
		if sw.env_forced != svc.env_paused {
			if ferr := iface.remote_bridge_switch_set_forced(svc.repo, svc.env_paused); ferr.code != .None {
				fmt.eprintfln("hub: remote bridge kill switch force not recorded: %s", ferr.message)
			}
		}
		seen := svc.switch_seen_version
		svc.switch_seen_version = sw.version
		if seen != 0 && sw.version != seen && svc.on_changed != nil do svc.on_changed(svc.on_changed_ctx)
		svc.switch_last_paused = sw.paused
		view.hub = sw.paused || svc.env_paused
	}
	owners, oerr := iface.remote_bridge_paused_owners(svc.repo)
	if oerr.code != .None {
		fmt.eprintfln("hub: paused accounts not read: %s; none treated as paused this sweep", oerr.message)
		return view
	}
	if len(owners) > 0 {
		view.accounts = make(map[domain.User_ID]bool, len(owners), context.temp_allocator)
		for o in owners do view.accounts[o] = true
	}
	return view
}
