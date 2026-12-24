// The kill switch (C5.4; plan docs/plans/c5-idle-limits-increments.md §3.7). User
// decision: BOTH an operator-wide switch and a per-account pause.
//
//   operator-wide   `ham-hub remote-bridges pause|resume` on the hub host writes the
//                   hub_remote_bridge_switch row (migration remote_bridge_009); there is
//                   no HTTP route. HEIMDALL_REMOTE_BRIDGES_PAUSED=1 forces paused, and
//                   resume is refused while it is set. No per-owner hold is stored, so
//                   resume needs nothing per owner.
//   per account     `ham-hub remote-bridges pause|resume --owner <user_id>`: the
//                   owner's paused hold, set through drain(.Paused) (the same
//                   mechanics as C5.2's holds) and cleared by resume_owner.
//
// While paused (either kind):
//   admission       refuses 'paused' for every start path and C6's Enable
//   monitor         drains every connected bridge (later hellos included: a paused
//                   starting or connected record is read at the prompt pace) and
//                   stops a sleeping record's running container (stop_unconnected)
//
// The hub reads the row every monitor sweep. A CLI write moves the row's version, so
// the running hub (a different process from the CLI) notices it and re-runs placement
// (on_changed): resume re-runs placement.
package remote_bridge

import "core:fmt"
import domain "odin_test:hub/domain"
import platform "odin_test:hub/platform"
import iface "odin_test:hub/repository/iface"

// with_env_paused applies HEIMDALL_REMOTE_BRIDGES_PAUSED (read once at startup).
with_env_paused :: proc(svc: ^Service, paused: bool) {
	svc.env_paused = paused
}

// hub_paused answers whether the operator-wide switch is on (the env force or the
// row). A failed read answers paused with the error: callers fail closed.
hub_paused :: proc(svc: ^Service) -> (bool, domain.Domain_Error) {
	if svc == nil do return false, {}
	if svc.env_paused do return true, {}
	if svc.repo == nil do return false, {} // no store wired (unit fixtures)
	sw, err := iface.remote_bridge_switch_get(svc.repo)
	if err.code != .None do return true, err
	return sw.paused, {}
}

// set_hub_paused is the CLI's operator-wide pause or resume. Resume is refused while
// the env force is set.
set_hub_paused :: proc(svc: ^Service, paused: bool, actor: string) -> domain.Domain_Error {
	if !paused && svc.env_paused {
		return domain.domain_error(.Conflict, "HEIMDALL_REMOTE_BRIDGES_PAUSED is set: cloud bridges stay paused until it is removed")
	}
	if err := iface.remote_bridge_switch_set(svc.repo, paused, actor, platform.clock_now(svc.clock)); err.code != .None do return err
	if !paused && svc.on_changed != nil do svc.on_changed(svc.on_changed_ctx)
	return {}
}

// pause_owner is the per-account pause: the owner's paused hold, then a drain of a
// connected bridge (drain(.Paused); a sleeping one's running container is stopped by
// the monitor). The switch version moves so a running hub notices the CLI's change.
pause_owner :: proc(svc: ^Service, owner: domain.User_ID, worker: ^Worker_Client, actor: string) -> (Drain_Result, domain.Domain_Error) {
	if _, found, err := iface.remote_bridge_get(svc.repo, owner); err.code != .None || !found {
		if err.code != .None do return .Nothing, err
		return .Nothing, domain.domain_error(.Not_Found, "the owner has no cloud bridge")
	}
	r, err := drain(svc, owner, worker, .Paused, .System, actor)
	if err.code != .None do return r, err
	_ = iface.remote_bridge_switch_bump(svc.repo, actor, platform.clock_now(svc.clock))
	return r, {}
}

// resume_owner clears the owner's paused hold (re-running placement) and moves the
// switch version. Answer: whether a paused hold was cleared.
resume_owner :: proc(svc: ^Service, owner: domain.User_ID, actor: string) -> (bool, domain.Domain_Error) {
	cleared, err := hold_clear_real(svc, owner, .Paused)
	if err.code != .None do return false, err
	if cleared do _ = iface.remote_bridge_switch_bump(svc.repo, actor, platform.clock_now(svc.clock))
	return cleared, {}
}

// pause_sweep reads the switch once per monitor sweep: whether the hub is paused, and
// a re-run of placement when the row's version moved while the hub was running (a CLI
// resume, per account or operator-wide). A failed read fails closed (paused).
pause_sweep :: proc(svc: ^Service) -> bool {
	if svc.repo == nil do return svc.env_paused
	sw, err := iface.remote_bridge_switch_get(svc.repo)
	if err.code != .None {
		fmt.eprintfln("hub: remote bridge kill switch not read: %s; treated as paused", err.message)
		return true
	}
	seen := svc.switch_seen_version
	svc.switch_seen_version = sw.version
	if seen != 0 && sw.version != seen && svc.on_changed != nil do svc.on_changed(svc.on_changed_ctx)
	return sw.paused || svc.env_paused
}
