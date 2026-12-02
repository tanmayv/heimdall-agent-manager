package apps

import "core:fmt"
import "core:strings"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import platform "odin_test:hub/platform"
import shells "odin_test:hub/service/shell_session"

App_Delete_Item :: struct {
	id, env_id, bridge_id, name: string,
	removed: bool `json:"removed,omitempty"`,
}

App_Delete_Preview :: struct {
	app_id, slug: string,
	references: []iface.App_Delete_Reference,
	grants, volumes: []App_Delete_Item,
}

App_Delete_Order :: struct {
	id, sealed: string,
}

App_Delete_Input :: struct {
	confirm: string,
	references: []iface.App_Delete_Reference,
	grants, volumes: []App_Delete_Order,
}

app_delete_locked :: proc() -> domain.Domain_Error {
	return refuse("app_delete_pending", "the app is being deleted")
}

preview_delete :: proc(svc: ^Service, auth: contracts.Auth_Context, ref: string) -> (plan: App_Delete_Preview, err: domain.Domain_Error) {
	context.allocator = context.temp_allocator
	s: Scope
	s, err = app_scope(svc, auth, .Delete, ref)
	if err.code != .None do return
	defer scope_close(&s)
	plan.app_id, plan.slug = string(s.app.app_id), s.app.slug
	plan.references, err = s.repo.delete_references(s.repo.ctx, s.owner, s.app.app_id)
	if err.code != .None do return
	envs, env_err := s.repo.env_list(s.repo.ctx, s.owner, s.app.app_id)
	if env_err.code != .None do return {}, env_err
	grants, volumes := make([dynamic]App_Delete_Item), make([dynamic]App_Delete_Item)
	for env in envs {
		flags, flag_err := s.repo.grant_list(s.repo.ctx, s.owner, env.env_id)
		if flag_err.code != .None do return {}, flag_err
		for flag in flags {
			bridge, env_id := string(flag.bridge_id), string(env.env_id)
			append(&grants, App_Delete_Item{fmt.tprintf("%s/%s", env_id, bridge), env_id, bridge, "", false})
		}
		rows, vol_err := s.repo.volume_list(s.repo.ctx, s.owner, env.env_id)
		if vol_err.code != .None do return {}, vol_err
		for v in rows do if v.state != .Deleted {
			append(&volumes, App_Delete_Item{string(v.volume_id), string(env.env_id), string(v.bridge_id), v.name, false})
		}
	}
	// Do not look up bridge enrollment inside the apps unit of work.
	app := s.app
	scope_close(&s)
	groups := [2][]App_Delete_Item{grants[:], volumes[:]}
	for items in groups {
		for &item in items {
			item.removed, err = delete_bridge_removed(svc, delete_target(app, item))
			if err.code != .None do return
		}
	}
	plan.grants, plan.volumes = grants[:], volumes[:]
	return
}

@(private)
delete_references_match :: proc(expected, current: []iface.App_Delete_Reference) -> bool {
	if len(expected) != len(current) do return false
	for row, i in current do if row != expected[i] do return false
	return true
}

@(private)
sealed_for_delete :: proc(orders: []App_Delete_Order, id: string) -> string {
	for order in orders do if order.id == id do return order.sealed
	return ""
}

// delete_app records a durable stop/freeze before contacting machines. Successful removals
// are checkpointed after each bridge response. A failed call leaves the app available to
// inspect and retry, without admitting new work or granting a bridge again.
delete_app :: proc(svc: ^Service, auth: contracts.Auth_Context, ref: string, input: App_Delete_Input) -> domain.Domain_Error {
	context.allocator = context.temp_allocator
	mutation := owner_mutation_lock(svc, auth.user_id)
	defer owner_mutation_unlock(svc, mutation)
	s, err := app_scope(svc, auth, .Delete, ref)
	if err.code != .None do return err
	defer scope_close(&s)
	app, owner, actor := s.app, s.owner, s.actor
	if input.confirm != app.slug {
		return {code = .Validation_Failed, cause = "confirm_required", message = "type the app's slug to delete it"}
	}
	refs, ref_err := s.repo.delete_references(s.repo.ctx, owner, app.app_id)
	if ref_err.code != .None do return ref_err
	if !delete_references_match(input.references, refs) {
		return refuse("app_delete_references_changed", "review the apps and environments that reuse this app's secrets, then retry")
	}

	now := platform.clock_now(svc.clock)
	envs, env_err := s.repo.env_list(s.repo.ctx, owner, app.app_id)
	if env_err.code != .None do return env_err
	runs, run_err := s.repo.delete_runs(s.repo.ctx, owner, app.app_id)
	if run_err.code != .None do return run_err
	for env in envs {
		if err = s.repo.env_set_desired(s.repo.ctx, owner, env.env_id, .Stopped, actor, now); err.code != .None do return err
	}
	app.state, app.deleting, app.updated_at = .Archived, true, now
	if err = s.repo.update(s.repo.ctx, app); err.code != .None do return err

	open := make([dynamic]string)
	for run in runs {
		if !domain.app_run_is_open(run) do continue
		if err = s.repo.run_request_stop(s.repo.ctx, owner, run.run_id, actor); err.code != .None do return err
		append(&open, fmt.tprintf("%s (%s%s%s)", run.run_id, run.bridge_id, ": " if run.reason != "" else "", run.reason))
	}
	if len(open) == 0 {
		for env in envs {
			links, link_err := s.repo.link_list(s.repo.ctx, owner, env.env_id)
			if link_err.code != .None do return link_err
			for link in links {
				if _, err = link_end(&s, link.link_id, now); err.code != .None do return err
			}
			bindings, bind_err := s.repo.binding_list(s.repo.ctx, owner, env.env_id)
			if bind_err.code != .None do return bind_err
			for binding in bindings {
				if err = s.repo.binding_remove(s.repo.ctx, owner, env.env_id, binding.role); err.code != .None do return err
			}
		}
	}
	if err = scope_commit(svc, &s); err.code != .None do return err
	if len(open) > 0 {
		for run in runs do if domain.app_run_is_open(run) do nudge(svc, run.run_id)
		return refuse("app_delete_pending", fmt.tprintf("Waiting for these runs to stop. Retry deletion once they stop: %s", strings.join(open[:], ", ", context.temp_allocator)))
	}

	plan, plan_err := preview_delete(svc, auth, ref)
	if plan_err.code != .None do return plan_err
	failed := make([dynamic]string)
	for item in plan.grants {
		target := delete_target(app, item)
		err = {}
		if !item.removed {
			sealed := sealed_for_delete(input.grants, item.id)
			if len(sealed) > SEALED_GRANT_MAX_BYTES || !strings.has_prefix(sealed, "vault:") {
				append(&failed, fmt.tprintf("grant %s: no sealed order for the machine", item.id))
				continue
			}
			err = svc.machine.grant(svc.machine.ctx, target, APP_GRANT_OP_REMOVE, sealed)
		}
		if err.code == .None || delete_bridge_is_missing(err) do err = checkpoint_delete(svc, target, "")
		if err.code != .None do append(&failed, fmt.tprintf("grant %s: %s", item.id, error_reason(err)))
	}
	if len(failed) > 0 do return refuse("app_delete_pending", fmt.tprintf("Grants still to remove. Retry deletion: %s", strings.join(failed[:], ", ", context.temp_allocator)))
	for item in plan.volumes {
		target := delete_target(app, item)
		target.volume_name = item.name
		err = {}
		if !item.removed {
			sealed := sealed_for_delete(input.volumes, item.id)
			if !secret_sealed(sealed) {
				append(&failed, fmt.tprintf("volume %s on %s: no sealed order for the machine", item.name, item.bridge_id))
				continue
			}
			err = svc.machine.delete_volume(svc.machine.ctx, target, sealed)
		}
		if err.code == .None || delete_bridge_is_missing(err) do err = checkpoint_delete(svc, target, domain.App_Volume_ID(item.id))
		if err.code != .None do append(&failed, fmt.tprintf("volume %s on %s: %s", item.name, item.bridge_id, error_reason(err)))
	}
	if len(failed) > 0 do return refuse("app_delete_pending", fmt.tprintf("Volumes still to remove. Retry deletion: %s", strings.join(failed[:], ", ", context.temp_allocator)))

	for run in runs {
		read, read_err := app_scope(svc, auth, .Delete, ref)
		if read_err.code != .None do return read_err
		processes, process_err := read.repo.process_list(read.repo.ctx, owner, run.run_id)
		scope_close(&read)
		if process_err.code != .None do return process_err
		for p in processes {
			if p.generation == 0 do continue // never dispatched to a machine
			target := shells.App_Target{owner_user_id = owner, bridge_id = p.bridge_id, app_id = app.app_id, env_id = run.env_id, project_id = app.project_id}
			removed, enrollment_err := delete_bridge_removed(svc, target)
			if removed do continue
			err = enrollment_err
			if err.code == .None do err = svc.machine.purge_log(svc.machine.ctx, target, p.session_id)
			if err.code != .None && !delete_bridge_is_missing(err) do append(&failed, fmt.tprintf("log %s on %s: %s", p.session_id, p.bridge_id, error_reason(err)))
		}
	}

	if len(failed) > 0 do return refuse("app_delete_pending", fmt.tprintf("Logs still to remove. Retry deletion: %s", strings.join(failed[:], ", ", context.temp_allocator)))

	last, last_err := app_scope(svc, auth, .Delete, ref)
	if last_err.code != .None do return last_err
	defer scope_close(&last)
	if err = last.repo.delete_app(last.repo.ctx, owner, app.app_id, actor, now); err.code != .None do return err
	if err = scope_commit(svc, &last); err.code != .None do return err
	for affected in refs do announce(svc, owner, domain.App_ID(affected.app_id))
	return {}
}

// A removed bridge is no longer manageable, so only forget its Hub records. Never
// mistake a connection or repository failure for removal.
@(private)
delete_bridge_removed :: proc(svc: ^Service, target: shells.App_Target) -> (bool, domain.Domain_Error) {
	if svc.machine.enrollment == nil do return false, {}
	err := svc.machine.enrollment(svc.machine.ctx, target)
	if delete_bridge_is_missing(err) do return true, {}
	return false, err
}

@(private)
delete_bridge_is_missing :: proc(err: domain.Domain_Error) -> bool {
	return err.code == .Not_Found && err.cause == shells.APP_BRIDGE_MISSING
}

@(private)
delete_target :: proc(app: domain.App, item: App_Delete_Item) -> shells.App_Target {
	return {owner_user_id = app.owner_user_id, bridge_id = domain.Bridge_ID(item.bridge_id), app_id = app.app_id, env_id = domain.App_Env_ID(item.env_id), project_id = app.project_id}
}

@(private)
checkpoint_delete :: proc(svc: ^Service, target: shells.App_Target, volume: domain.App_Volume_ID) -> domain.Domain_Error {
	uow, began, err := iface.unit_of_work_begin(svc.factory)
	if !began do return err
	defer tx_end(&uow)
	repo := &uow.repos.apps
	now := platform.clock_now(svc.clock)
	if volume == "" {
		err = repo.grant_set(repo.ctx, {env_id = target.env_id, bridge_id = target.bridge_id, owner_user_id = target.owner_user_id, updated_at = now}, false)
	} else {
		err = repo.volume_set_state(repo.ctx, target.owner_user_id, volume, .Deleted, now)
	}
	if err.code != .None do return err
	return tx_commit(&uow)
}
