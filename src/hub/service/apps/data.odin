package apps

import "core:strings"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import platform "odin_test:hub/platform"
import shells "odin_test:hub/service/shell_session"
import app_manifest "odin_test:lib/app_manifest"
import vault "odin_test:lib/vault"

// Secrets and volumes of an environment (docs/app-data.md). A secret is ciphertext that only the
// owner's devices and bridges open; nothing here returns it. A volume's data is on its bridge; the Hub
// knows where it is and never loses track of it without an explicit deletion.

START_SECRETS_MAX_BYTES :: 512 * 1024 // a bridge command holds 1 MiB

// ── Secrets ─────────────────────────────────────────────────────────────────

// Secret_Info is all that is ever shown of a secret.
Secret_Info :: struct {
	name:        string,
	version:     int,
	set:         bool, // it has a value; a reference, that its source has one
	from_app_id: domain.App_ID, // a reference's source; "" otherwise
	from_env_id: domain.App_Env_ID,
	from_name:   string,
	changed_by:  domain.App_Actor,
	changed_at:  string,
}

// put_secret stores a sealed App_Secret_Document as the secret's next version.
put_secret :: proc(svc: ^Service, auth: contracts.Auth_Context, env_id: domain.App_Env_ID, name, sealed: string) -> (info: Secret_Info, err: domain.Domain_Error) {
	return write_secret(svc, auth, env_id, name, sealed, "", "")
}

// put_secret_reference makes a secret the same as one of another environment or app of the owner.
// `sealed` is the App_Secret_Reference_Document that allows it.
put_secret_reference :: proc(svc: ^Service, auth: contracts.Auth_Context, env_id: domain.App_Env_ID, name: string, from_env: domain.App_Env_ID, from_name, sealed: string) -> (info: Secret_Info, err: domain.Domain_Error) {
	if from_env == "" || from_name == "" do return {}, domain.domain_error(.Validation_Failed, "choose the secret to reuse")
	return write_secret(svc, auth, env_id, name, sealed, from_env, from_name)
}

// remove_secret drops the value. The version goes on counting.
remove_secret :: proc(svc: ^Service, auth: contracts.Auth_Context, env_id: domain.App_Env_ID, name: string) -> (info: Secret_Info, err: domain.Domain_Error) {
	context.allocator = context.temp_allocator
	s: Scope
	s, err = scope_open(svc, auth, .Secrets, env_id)
	if err.code != .None do return
	defer scope_close(&s)
	if s.app.deleting do return {}, app_delete_locked()
	if _, err = s.repo.secret_get(s.repo.ctx, s.owner, env_id, name); err.code != .None do return
	return store_secret(svc, &s, {name = name})
}

@(private)
write_secret :: proc(svc: ^Service, auth: contracts.Auth_Context, env_id: domain.App_Env_ID, name, sealed: string, from_env: domain.App_Env_ID, from_name: string) -> (info: Secret_Info, err: domain.Domain_Error) {
	context.allocator = context.temp_allocator
	s: Scope
	s, err = scope_open(svc, auth, .Secrets, env_id)
	if err.code != .None do return
	defer scope_close(&s)
	if s.app.deleting do return {}, app_delete_locked()
	if !app_manifest.env_name_valid(name) || app_manifest.env_name_reserved(name) do return {}, domain.domain_error(.Validation_Failed, "a secret's name is an environment variable: A-Z, 0-9 and underscores, and not one the platform reserves")
	if !secret_sealed(sealed) do return {}, domain.domain_error(.Validation_Failed, "a secret must be sealed on your device and at most 64 KiB")
	row := domain.App_Secret{name = name, sealed = sealed}
	if from_env != "" {
		source: domain.App_Secret
		source, err = readable_secret(&s, auth, from_env, from_name)
		if err.code != .None do return
		if source.env_id == env_id && source.name == name do return {}, refuse("secret_reference", "a secret cannot be a reference to itself")
		if source.source_secret_id != "" do return {}, refuse("secret_reference", "reuse the original secret, not another reference")
		row.source_secret_id = source.secret_id
	}
	return store_secret(svc, &s, row)
}

@(private)
secret_sealed :: proc(sealed: string) -> bool {
	_, _, _, res := vault.envelope_header(sealed)
	return res == .Ok && len(sealed) <= domain.APP_SECRET_SEALED_MAX_BYTES
}

// readable_secret finds a secret in any environment whose secrets the principal may use.
@(private)
readable_secret :: proc(s: ^Scope, auth: contracts.Auth_Context, env_id: domain.App_Env_ID, name: string) -> (secret: domain.App_Secret, err: domain.Domain_Error) {
	env: domain.App_Env
	app: domain.App
	env, err = s.repo.env_get(s.repo.ctx, s.owner, env_id)
	if err.code == .None do app, err = s.repo.get(s.repo.ctx, s.owner, env.app_id)
	if err.code != .None && err.code != .Not_Found do return
	if _, err = app_authorize(auth, .Secrets, app); err.code != .None do return
	if app.deleting do return {}, app_delete_locked()
	secret, err = s.repo.secret_get(s.repo.ctx, s.owner, env_id, name)
	if err.code == .Not_Found || (err.code == .None && secret.sealed == "") do return {}, domain.domain_error(.Not_Found, "the secret to reuse has no value")
	return
}

// store_secret writes the next version and commits.
@(private)
store_secret :: proc(svc: ^Service, s: ^Scope, secret: domain.App_Secret) -> (info: Secret_Info, err: domain.Domain_Error) {
	row := secret
	row.secret_id = domain.App_Secret_ID(platform.generate_id(svc.ids, "appsec_"))
	row.env_id, row.owner_user_id, row.changed_by = s.env.env_id, s.owner, s.actor
	row.changed_at = platform.clock_now(svc.clock)
	if err = s.repo.secret_put(s.repo.ctx, row); err.code != .None do return
	stored: domain.App_Secret
	stored, err = s.repo.secret_get(s.repo.ctx, s.owner, s.env.env_id, secret.name)
	if err.code != .None do return
	info, err = secret_info(s, stored)
	if err.code != .None do return {}, err
	if err = scope_commit(svc, s); err.code != .None do return {}, err
	for run in s.open do nudge(svc, run.run_id) // it may be waiting for this
	return
}

@(private)
secret_info :: proc(s: ^Scope, row: domain.App_Secret) -> (info: Secret_Info, err: domain.Domain_Error) {
	info = {name = row.name, version = row.version, set = row.sealed != "", changed_by = row.changed_by, changed_at = row.changed_at}
	if row.source_secret_id == "" do return
	source: domain.App_Secret
	source, err = s.repo.secret_by_id(s.repo.ctx, s.owner, row.source_secret_id)
	if err.code != .None do return {}, err
	env: domain.App_Env
	env, err = s.repo.env_get(s.repo.ctx, s.owner, source.env_id)
	if err.code != .None do return {}, err
	info.from_app_id, info.from_env_id, info.from_name = env.app_id, source.env_id, source.name
	info.set &&= source.sealed != "" && source.source_secret_id == ""
	return
}

// list_secrets shows the secrets of an environment, removed ones too, never a value or ciphertext.
list_secrets :: proc(svc: ^Service, auth: contracts.Auth_Context, env_id: domain.App_Env_ID) -> (list: []Secret_Info, err: domain.Domain_Error) {
	context.allocator = context.temp_allocator
	s: Scope
	s, err = scope_open(svc, auth, .Secrets, env_id)
	if err.code != .None do return
	defer scope_close(&s)
	rows: []domain.App_Secret
	rows, err = s.repo.secret_list(s.repo.ctx, s.owner, env_id)
	if err.code != .None do return
	list = make([]Secret_Info, len(rows))
	for row, i in rows {
		list[i], err = secret_info(&s, row)
		if err.code != .None do return nil, err
	}
	return
}

// list_run_secrets shows which version of which secret a run was sent.
list_run_secrets :: proc(svc: ^Service, auth: contracts.Auth_Context, run_id: domain.App_Run_ID) -> (list: []domain.App_Run_Secret, err: domain.Domain_Error) {
	context.allocator = context.temp_allocator
	s: Scope
	s, _, err = run_scope(svc, auth, .View, run_id)
	if err.code != .None do return
	defer scope_close(&s)
	return s.repo.run_secret_list(s.repo.ctx, s.owner, run_id)
}

@(private)
Resolved_Secret :: struct {
	wire: contracts.App_Secret_Wire,
	used: domain.App_Secret, // whose value it is
}

// resolve_secret follows a reference. `found` is false when there is no value.
@(private)
resolve_secret :: proc(repo: ^iface.App_Repository, owner: domain.User_ID, env_id: domain.App_Env_ID, name: string) -> (secret: Resolved_Secret, found: bool, err: domain.Domain_Error) {
	missing :: proc(err: domain.Domain_Error) -> domain.Domain_Error {
		return {} if err.code == .Not_Found else err
	}
	row, row_err := repo.secret_get(repo.ctx, owner, env_id, name)
	if row_err.code != .None do return {}, false, missing(row_err)
	if row.sealed == "" do return
	if row.source_secret_id == "" do return {{name = name, sealed = row.sealed}, row}, true, {}
	source, source_err := repo.secret_by_id(repo.ctx, owner, row.source_secret_id)
	if source_err.code != .None do return {}, false, missing(source_err)
	if source.sealed == "" || source.source_secret_id != "" do return
	return {{name = name, sealed = source.sealed, reference = row.sealed}, source}, true, {}
}

// missing_secrets names every declared secret without a value, or "".
@(private)
missing_secrets :: proc(repo: ^iface.App_Repository, run: domain.App_Run, p: ^Package) -> (names: string, err: domain.Domain_Error) {
	declared := make([dynamic]string, context.temp_allocator)
	if run.script != "" {
		if script := package_script(p, run.script); script != nil do append(&declared, ..script.secrets)
	} else do for process in p.processes do append(&declared, ..process.secrets)
	missing := make([dynamic]string, context.temp_allocator)
	next: for name, i in declared {
		for earlier in declared[:i] do if earlier == name do continue next
		found: bool
		_, found, err = resolve_secret(repo, run.owner_user_id, run.env_id, name)
		if err.code != .None do return "", err
		if !found do append(&missing, name)
	}
	return strings.join(missing[:], ", ", context.temp_allocator), {}
}

// ── Volumes ─────────────────────────────────────────────────────────────────

// list_volumes shows the volumes of an environment, deleted ones too.
list_volumes :: proc(svc: ^Service, auth: contracts.Auth_Context, env_id: domain.App_Env_ID) -> ([]domain.App_Volume, domain.Domain_Error) {
	context.allocator = context.temp_allocator
	s, err := scope_open(svc, auth, .Data, env_id)
	if err.code != .None do return nil, err
	defer scope_close(&s)
	return s.repo.volume_list(s.repo.ctx, s.owner, env_id)
}

// delete_volume deletes a volume's data for good. `confirm` repeats its name, and `sealed` is the
// owner's App_Volume_Delete_Document, without which no bridge deletes anything. A volume whose bridge was
// removed is only forgotten: what is on that machine stays there.
delete_volume :: proc(svc: ^Service, auth: contracts.Auth_Context, env_id: domain.App_Env_ID, volume_id: domain.App_Volume_ID, confirm, sealed: string) -> domain.Domain_Error {
	context.allocator = context.temp_allocator
	mutation := owner_mutation_lock(svc, auth.user_id)
	defer owner_mutation_unlock(svc, mutation)
	s, err := scope_open(svc, auth, .Data, env_id)
	if err.code != .None do return err
	if s.app.deleting {
		scope_close(&s)
		return app_delete_locked()
	}
	defer scope_close(&s)
	volume: domain.App_Volume
	volumes: []domain.App_Volume
	volumes, err = s.repo.volume_list(s.repo.ctx, s.owner, env_id)
	if err.code != .None do return err
	for v in volumes do if v.volume_id == volume_id do volume = v
	if volume.volume_id == "" do return domain.domain_error(.Not_Found, "volume not found")
	if volume.state == .Deleted do return {}
	if confirm != volume.name do return {code = .Validation_Failed, cause = "confirm_required", message = "type the volume's name to delete its data"}
	if !secret_sealed(sealed) do return domain.domain_error(.Validation_Failed, "deleting data must be confirmed on your device")
	if len(s.open) > 0 do return refuse(REASON_VOLUME_IN_USE, "stop the app and its scripts first")
	target := shells.App_Target{owner_user_id = s.owner, bridge_id = volume.bridge_id, app_id = s.app.app_id, env_id = env_id, project_id = s.app.project_id}
	scope_close(&s) // the bridge may take a while; it refuses on its own while anything uses the volume

	err = svc.machine.delete_volume(svc.machine.ctx, target, sealed)
	if err.code != .None && err.cause != shells.APP_BRIDGE_MISSING do return err
	uow, began, begin_err := iface.unit_of_work_begin(svc.factory)
	if !began do return begin_err
	defer tx_end(&uow)
	repo := &uow.repos.apps
	if err = repo.volume_set_state(repo.ctx, target.owner_user_id, volume_id, .Deleted, platform.clock_now(svc.clock)); err.code != .None do return err
	if err = tx_commit(&uow); err.code != .None do return err
	announce(svc, target.owner_user_id, target.app_id)
	return {}
}

// live_volume is the volume that has a name now, or nil.
@(private)
live_volume :: proc(volumes: []domain.App_Volume, name: string) -> ^domain.App_Volume {
	for &v in volumes do if v.name == name && v.state != .Deleted do return &v
	return nil
}

// run_volumes names every volume a run uses, once. With `process` only that process's (or script's).
@(private)
run_volumes :: proc(v: ^View, process := "") -> []string {
	list := make([dynamic]string, context.temp_allocator)
	add :: proc(list: ^[dynamic]string, names: []string) {
		next: for name in names {
			for have in list do if have == name do continue next
			append(list, name)
		}
	}
	if v.run.script != "" {
		if script := package_script(&v.reported, v.run.script); script != nil do add(&list, script.volumes)
	} else do for p in v.reported.processes do if process == "" || p.name == process do add(&list, p.volumes)
	return list[:]
}

// admit_volumes pins each new volume of the run to the machine of the process that uses it. A volume stays
// on its machine: one that is on another machine than a process using it is never replaced by an empty
// one here, and the run is refused; so is a volume that processes on two machines use.
@(private)
admit_volumes :: proc(svc: ^Service, repo: ^iface.App_Repository, v: ^View, bindings: []domain.App_Binding) -> (reason, detail: string, err: domain.Domain_Error) {
	names := run_volumes(v)
	if len(names) == 0 do return
	volumes: []domain.App_Volume
	volumes, err = repo.volume_list(repo.ctx, v.run.owner_user_id, v.run.env_id)
	if err.code != .None do return
	where_used := make([]domain.Bridge_ID, len(names)) // the machine of each name's processes
	for name, i in names {
		users := make([dynamic]domain.Bridge_ID, context.temp_allocator)
		if v.run.script != "" do append(&users, v.run.bridge_id)
		else do for p in v.reported.processes do for used in p.volumes do if used == name do add_machine(&users, placed(v, bindings, p.name, p.role))
		if len(users) != 1 do return REASON_VOLUME_ELSEWHERE, name, {}
		where_used[i] = users[0]
		if volume := live_volume(volumes, name); volume != nil && volume.bridge_id != users[0] do return REASON_VOLUME_ELSEWHERE, name, {}
	}
	for name, i in names {
		if live_volume(volumes, name) != nil do continue
		err = repo.volume_create(repo.ctx, {
			volume_id = domain.App_Volume_ID(platform.generate_id(svc.ids, "appvol_")), env_id = v.run.env_id, owner_user_id = v.run.owner_user_id,
			name = name, bridge_id = where_used[i], state = .Pending, created_at = v.now, updated_at = v.now,
		})
		if err.code != .None do return
	}
	return
}

// volumes_used records that a process had its volumes, so from now on they must exist. Only a session
// the bridge reports counts: a start that failed may not have made them.
@(private)
volumes_used :: proc(svc: ^Service, v: ^View, state: shells.App_Run_State) -> bool {
	used := make([dynamic]domain.App_Volume, context.temp_allocator)
	for p in v.processes {
		if _, found := find_session(state, p.session_id).?; !found do continue
		for name in run_volumes(v, p.name) {
			volume := live_volume(v.volumes, name)
			if volume == nil || volume.state != .Pending do continue
			volume.state = .Ready // in the view; stored below
			append(&used, volume^)
		}
	}
	if len(used) == 0 do return true
	uow, began, _ := iface.unit_of_work_begin(svc.factory)
	if !began do return false
	defer tx_end(&uow)
	repo := &uow.repos.apps
	for volume in used {
		if repo.volume_set_state(repo.ctx, volume.owner_user_id, volume.volume_id, .Ready, v.now).code != .None do return false
	}
	if tx_commit(&uow).code != .None do return false
	announce(svc, v.run.owner_user_id, v.run.app_id)
	return true
}

// ── What a start is sent ────────────────────────────────────────────────────

@(private)
Start_Data :: struct {
	secrets: []contracts.App_Secret_Wire,
	volumes: []contracts.App_Volume_Wire,
}

// start_data collects the secrets and volumes of one process, which runs on `bridge`, and records the versions it is sent. With
// a reason nothing is sent and nothing recorded.
@(private)
start_data :: proc(svc: ^Service, v: ^View, process: string, bridge: domain.Bridge_ID) -> (data: Start_Data, reason, detail: string, ok: bool) {
	names: []string
	if v.run.script != "" {
		if script := package_script(&v.reported, v.run.script); script != nil do names = script.secrets
	} else if p := package_process(&v.reported, process); p != nil do names = p.secrets
	volume_names := run_volumes(v, process)
	if len(names) == 0 && len(volume_names) == 0 do return {}, "", "", true

	uow, began, _ := iface.unit_of_work_begin(svc.factory)
	if !began do return
	defer tx_end(&uow)
	repo := &uow.repos.apps
	volumes, list_err := repo.volume_list(repo.ctx, v.run.owner_user_id, v.run.env_id)
	if list_err.code != .None do return
	wires := make([dynamic]contracts.App_Volume_Wire, context.temp_allocator)
	for name in volume_names {
		volume := live_volume(volumes, name)
		if volume == nil do return {}, REASON_VOLUME_MISSING, name, true
		if volume.bridge_id != bridge do return {}, REASON_VOLUME_ELSEWHERE, name, true
		append(&wires, contracts.App_Volume_Wire{name, volume.state == .Pending})
	}
	secrets := make([dynamic]contracts.App_Secret_Wire, context.temp_allocator)
	size := 0
	for name in names {
		secret, found, err := resolve_secret(repo, v.run.owner_user_id, v.run.env_id, name)
		if err.code != .None do return
		if !found do return {}, REASON_SECRET_MISSING, name, true
		size += len(secret.wire.sealed) + len(secret.wire.reference)
		if size > START_SECRETS_MAX_BYTES do return {}, REASON_SECRETS_TOO_LARGE, name, true
		append(&secrets, secret.wire)
		if repo.run_secret_add(repo.ctx, {v.run.run_id, v.run.owner_user_id, name, secret.used.secret_id, secret.used.version, v.now}).code != .None do return
	}
	if len(secrets) > 0 && tx_commit(&uow).code != .None do return
	return {secrets[:], wires[:]}, "", "", true
}
