package domain

import "core:encoding/json"
import "core:fmt"
import "core:strings"
import vault "odin_test:lib/vault"

// Apps & Scripts, phase 1: owner-only. An App is a package: an app, its scripts or
// both, sharing versions, secrets and volumes. It belongs to one project of the same owner.
// Access is decided by service/apps app_authorize; nothing here grants access to anyone else.
// Timestamps are RFC 3339 text. Names and descriptions may be vault-sealed; ids, slugs, url
// labels and refs are always plaintext.

App_ID :: distinct string
App_Env_ID :: distinct string
App_Version_ID :: distinct string
App_Run_ID :: distinct string
App_Process_ID :: distinct string
App_Volume_ID :: distinct string
App_Secret_ID :: distinct string

APP_NAME_MAX_BYTES :: 120
APP_DESCRIPTION_MAX_BYTES :: 4000
APP_SLUG_MAX_BYTES :: 63
APP_MANIFEST_PATH_MAX_BYTES :: 1024
APP_REF_MAX_BYTES :: 255
APP_MANIFEST_DIR :: ".ninjy/apps/"
APP_INPUTS_MAX_BYTES :: 64 * 1024
APP_PACKAGE_MAX_BYTES :: 256 * 1024
APP_SECRET_SEALED_MAX_BYTES :: 64 * 1024
// One message for "absent" and "not yours" (REQ-AZ-5).
APP_NOT_FOUND_MESSAGE :: "app not found"

App_State :: enum {Active, Archived}
// Exactly one publish rule is active per app: a branch whose tip is published, or a tag pattern.
App_Release_Kind :: enum {Branch, Tag}
App_Env_Name :: enum {Prod, Dev}
App_Desired_State :: enum {Stopped, Running}
App_Run_Source :: enum {Published, Dev}
App_Run_Status :: enum {Preparing, Starting, Running, Degraded, Stopping, Stopped, Failed}
App_Process_Status :: enum {Pending, Starting, Running, Stopping, Stopped, Failed}
App_Endpoint_Protocol :: enum {HTTP, TCP}
// Gone keeps the generation that ended it, so a late Ready of an older start is refused.
App_Endpoint_State :: enum {Ready, Gone}
// Deleted is a tombstone: it records that the owner explicitly deleted the data.
App_Volume_State :: enum {Pending, Ready, Deleted}
// Mcp is an AI connection (a delegated MCP grant) acting for the owner.
App_Actor_Kind :: enum {User, Agent, Internal, Mcp}

// Stored and wire names. Stored values are never renamed.
@(rodata) APP_STATE_NAMES := [App_State]string{.Active = "active", .Archived = "archived"}
@(rodata) APP_RELEASE_KIND_NAMES := [App_Release_Kind]string{.Branch = "branch", .Tag = "tag"}
@(rodata) APP_ENV_NAMES := [App_Env_Name]string{.Prod = "prod", .Dev = "dev"}
@(rodata) APP_DESIRED_STATE_NAMES := [App_Desired_State]string{.Stopped = "stopped", .Running = "running"}
@(rodata) APP_RUN_SOURCE_NAMES := [App_Run_Source]string{.Published = "published", .Dev = "dev"}
@(rodata) APP_RUN_STATUS_NAMES := [App_Run_Status]string {
	.Preparing = "preparing", .Starting = "starting", .Running = "running", .Degraded = "degraded",
	.Stopping = "stopping", .Stopped = "stopped", .Failed = "failed",
}
@(rodata) APP_PROCESS_STATUS_NAMES := [App_Process_Status]string {
	.Pending = "pending", .Starting = "starting", .Running = "running",
	.Stopping = "stopping", .Stopped = "stopped", .Failed = "failed",
}
@(rodata) APP_ENDPOINT_PROTOCOL_NAMES := [App_Endpoint_Protocol]string{.HTTP = "http", .TCP = "tcp"}
@(rodata) APP_ENDPOINT_STATE_NAMES := [App_Endpoint_State]string{.Ready = "ready", .Gone = "gone"}
@(rodata) APP_VOLUME_STATE_NAMES := [App_Volume_State]string{.Pending = "pending", .Ready = "ready", .Deleted = "deleted"}
@(rodata) APP_ACTOR_KIND_NAMES := [App_Actor_Kind]string{.User = "user", .Agent = "agent", .Internal = "internal", .Mcp = "mcp"}

// app_enum_parse maps a stored or wire name back to its enum; unknown names are refused.
app_enum_parse :: proc(names: [$E]string, name: string) -> (value: E, ok: bool) {
	names := names
	for candidate, v in names do if candidate == name do return v, true
	return {}, false
}

// App_Actor is the principal that acted, kept apart from the resource owner (REQ-AZ-3).
// id is the user id (User, Internal), the agent instance id (Agent) or the MCP grant id (Mcp).
App_Actor :: struct {
	kind: App_Actor_Kind,
	id:   string,
}

App :: struct {
	app_id:        App_ID,
	owner_user_id: User_ID,
	project_id:    Project_ID,
	slug:          string,
	name:          string,
	description:   string,
	state:         App_State,
	deleting:      bool, // hard-delete started; the app record remains until cleanup completes
	manifest_path: string,
	release_kind:  App_Release_Kind,
	release_ref:   string, // branch name, or tag pattern
	newest_version_id: App_Version_ID, // what the rule publishes, as last seen; "" until then
	checked_at:    string, // the last look at the rule, successful or not
	check_error:   string, // stable code: why that look found nothing
	created_at:    string,
	updated_at:    string,
}

App_Env :: struct {
	env_id:             App_Env_ID,
	app_id:             App_ID,
	owner_user_id:      User_ID,
	name:               App_Env_Name,
	url_label:          string, // Hub-generated and opaque; unique across owners
	desired_state:      App_Desired_State,
	desired_changed_by: App_Actor,
	desired_changed_at: string,
	created_at:         string,
}

// App_Binding places a manifest role on one of the owner's bridges.
App_Binding :: struct {
	env_id:        App_Env_ID,
	owner_user_id: User_ID,
	role:          string,
	bridge_id:     Bridge_ID,
	updated_at:    string,
}

// App_Grant_Flag: the owner granted this environment on this bridge. Display only; the grant itself
// is on the bridge (docs/app-grants.md).
App_Grant_Flag :: struct {
	env_id:        App_Env_ID,
	bridge_id:     Bridge_ID,
	owner_user_id: User_ID,
	updated_at:    string,
}

// App_Version is immutable. source_ref is the ref that published it; moving a tag later
// does not change the recorded commit.
App_Version :: struct {
	version_id:    App_Version_ID,
	app_id:        App_ID,
	owner_user_id: User_ID,
	number:        int,
	source_ref:    string,
	commit_sha:    string,
	manifest_hash: string,
	created_at:    string,
}

App_Run :: struct {
	run_id:        App_Run_ID,
	app_id:        App_ID,
	env_id:        App_Env_ID,
	owner_user_id: User_ID,
	version_id:    App_Version_ID, // set for published runs, empty for dev runs
	script:        string, // the script this run is, or "" for the app itself
	source:        App_Run_Source,
	commit_sha:    string, // dev runs may start empty until a bridge resolves the commit
	dirty:         bool,
	status:        App_Run_Status,
	inputs_json:   string, // script inputs as a JSON object; never secret values
	exit_code:     Maybe(int),
	desired:       App_Desired_State, // the durable intent: running until it ends by itself, or stopped
	stopped_by:    App_Actor, // who asked to stop it; empty until then
	bridge_id:     Bridge_ID, // where it is prepared and runs
	reason:        string, // stable code: why it is blocked, degraded or failed
	reason_detail: string, // a process, script, secret or input name, or a short message
	started_by:    App_Actor,
	created_at:    string,
	started_at:    string,
	finished_at:   string,
}

App_Process :: struct {
	process_id:    App_Process_ID,
	run_id:        App_Run_ID,
	owner_user_id: User_ID,
	name:          string,
	role:          string,
	bridge_id:     Bridge_ID,
	session_id:    string,
	status:        App_Process_Status,
	restart_count: int,
	generation:    int, // starts so far; stored before each start is sent
	unhealthy_since: string,
	exit_code:     Maybe(int),
	started_at:    string,
	finished_at:   string,
}

// App_Endpoint is where a process of a run listens: the run's service registry (docs/app-runs.md).
// Its service name is the process name. A higher generation replaces a lower one; a late
// registration never does the reverse. A Gone endpoint's address is no longer true.
App_Endpoint :: struct {
	process_id:    App_Process_ID,
	run_id:        App_Run_ID,
	owner_user_id: User_ID,
	service:       string,
	bridge_id:     Bridge_ID,
	protocol:      App_Endpoint_Protocol,
	port:          int,
	generation:    i64,
	updated_at:    string,
	state:         App_Endpoint_State,
}

// App_Package is what a bridge reported about a prepared commit. It never holds a command.
App_Package :: struct {
	app_id:        App_ID,
	owner_user_id: User_ID,
	commit_sha:    string,
	manifest_hash: string,
	package_json:  string,
	updated_at:    string,
}

// App_Volume belongs to an environment, never to a run, and stays on its bridge. The app and its
// scripts share it as the manifest says.
App_Volume :: struct {
	volume_id:     App_Volume_ID,
	env_id:        App_Env_ID,
	owner_user_id: User_ID,
	name:          string,
	bridge_id:     Bridge_ID,
	state:         App_Volume_State,
	created_at:    string,
	updated_at:    string,
}

// App_Secret is one secret of an environment. sealed is vault ciphertext, or "" when the secret was
// removed; only the bridge commands of a start ever carry it. A reference names its source and holds
// the owner's sealed reference instead of a value.
App_Secret :: struct {
	secret_id:        App_Secret_ID,
	env_id:           App_Env_ID,
	owner_user_id:    User_ID,
	name:             string, // the environment variable
	source_secret_id: App_Secret_ID, // "" unless it is a reference
	version:          int,
	sealed:           string,
	changed_by:       App_Actor,
	created_at:       string,
	changed_at:       string,
}

// App_Run_Secret: a run was sent this version. For a reference, the secret is its source.
App_Run_Secret :: struct {
	run_id:        App_Run_ID,
	owner_user_id: User_ID,
	name:          string,
	secret_id:     App_Secret_ID,
	version:       int,
	used_at:       string,
}

// app_run_is_open: something of the run may still exist. A failed run stays open until its processes
// are gone.
app_run_is_open :: proc(run: App_Run) -> bool {
	return run.finished_at == ""
}

// app_slug_valid accepts a DNS label: 1-63 bytes of a-z, 0-9 and inner dashes. Slugs and url
// labels both use it.
app_slug_valid :: proc(slug: string) -> bool {
	if len(slug) == 0 || len(slug) > APP_SLUG_MAX_BYTES do return false
	if slug[0] == '-' || slug[len(slug) - 1] == '-' do return false
	for c in transmute([]byte)slug {
		switch c {
		case 'a' ..= 'z', '0' ..= '9', '-':
		case: return false
		}
	}
	return true
}

// app_manifest_slug is the slug in .ninjy/apps/<slug>.json, the only place a manifest can be.
app_manifest_slug :: proc(path: string) -> (slug: string, ok: bool) {
	if !strings.has_prefix(path, APP_MANIFEST_DIR) || !strings.has_suffix(path, ".json") || len(path) < len(APP_MANIFEST_DIR) + len(".json") do return
	slug = path[len(APP_MANIFEST_DIR):len(path) - len(".json")]
	return slug, app_slug_valid(slug)
}

// app_name_valid accepts a manifest identifier (process, script, role, volume): 1-63 bytes of
// letters, digits, '-' and '_'.
app_name_valid :: proc(name: string) -> bool {
	if len(name) == 0 || len(name) > APP_SLUG_MAX_BYTES do return false
	for c in transmute([]byte)name {
		switch c {
		case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9', '-', '_':
		case: return false
		}
	}
	return true
}

// app_commit_valid accepts a full lowercase SHA-1 or SHA-256 commit id.
app_commit_valid :: proc(sha: string) -> bool {
	if len(sha) != 40 && len(sha) != 64 do return false
	for c in transmute([]byte)sha {
		switch c {
		case 'a' ..= 'f', '0' ..= '9':
		case: return false
		}
	}
	return true
}

// app_inputs_valid accepts a bounded JSON object. The tokenizer treats a raw NUL as end of
// input, so NUL is refused before parsing, and it allows trailing commas, so the repository
// also applies SQLite's strict json_valid. Keeping secrets out is the caller's job: only
// the manifest says which inputs are secret.
app_inputs_valid :: proc(inputs: string) -> bool {
	if len(inputs) == 0 || len(inputs) > APP_INPUTS_MAX_BYTES do return false
	for c in transmute([]byte)inputs do if c == 0 do return false
	parser := json.make_parser(transmute([]byte)inputs, .JSON, false, context.temp_allocator)
	value, err := json.parse_value(&parser)
	if err != nil do return false
	_, is_object := value.(json.Object)
	return is_object && parser.curr_token.kind == .EOF
}

app_actor_valid :: proc(actor: App_Actor) -> bool {
	return actor.id != ""
}

@(private = "file")
app_invalid :: proc(message: string) -> Domain_Error {
	return domain_error(.Validation_Failed, message)
}

// validate_app checks an app before it is stored. It returns a zero error when valid.
validate_app :: proc(app: App) -> Domain_Error {
	if app.app_id == "" || app.owner_user_id == "" || app.project_id == "" do return app_invalid("app id, owner and project are required")
	if !app_slug_valid(app.slug) do return app_invalid("app slug must be 1-63 characters of a-z, 0-9 and inner dashes")
	if app.name == "" do return app_invalid("app name is required")
	if err := validate_capped_text("app name", app.name, APP_NAME_MAX_BYTES); err.code != .None do return err
	if err := validate_capped_text("app description", app.description, APP_DESCRIPTION_MAX_BYTES); err.code != .None do return err
	if len(app.manifest_path) == 0 || len(app.manifest_path) > APP_MANIFEST_PATH_MAX_BYTES do return app_invalid(fmt.tprintf("app manifest path must be 1-%d bytes", APP_MANIFEST_PATH_MAX_BYTES))
	if len(app.release_ref) == 0 || len(app.release_ref) > APP_REF_MAX_BYTES do return app_invalid(fmt.tprintf("app release ref must be 1-%d bytes", APP_REF_MAX_BYTES))
	return {}
}

// validate_app_version checks a version before it is recorded.
validate_app_version :: proc(v: App_Version) -> Domain_Error {
	if v.version_id == "" do return app_invalid("app version id is required")
	if !app_commit_valid(v.commit_sha) do return app_invalid("app version commit must be a full commit id")
	if v.manifest_hash == "" || len(v.manifest_hash) > APP_REF_MAX_BYTES do return app_invalid("app version manifest hash is required")
	if len(v.source_ref) > APP_REF_MAX_BYTES do return app_invalid("app version ref is too long")
	return {}
}

// validate_app_secret checks a secret before it is stored: one complete vault token, or "" to remove it.
validate_app_secret :: proc(secret: App_Secret) -> Domain_Error {
	if secret.secret_id == "" || secret.name == "" || len(secret.name) > APP_SLUG_MAX_BYTES do return app_invalid("app secret id and name are required")
	if !app_actor_valid(secret.changed_by) do return app_invalid("an app secret needs the acting principal")
	if secret.sealed == "" do return {}
	if len(secret.sealed) > APP_SECRET_SEALED_MAX_BYTES do return app_invalid("the sealed app secret is too large")
	if _, _, _, res := vault.envelope_header(secret.sealed); res != .Ok do return app_invalid("an app secret must be sealed on your device")
	return {}
}

// validate_app_run checks a run before it is created. A published run is pinned to a version
// and a clean commit; only a dev run may be dirty or not yet resolved.
validate_app_run :: proc(run: App_Run) -> Domain_Error {
	if run.run_id == "" do return app_invalid("app run id is required")
	if run.script != "" && !app_name_valid(run.script) do return app_invalid("app run script name is invalid")
	if !app_actor_valid(run.started_by) do return app_invalid("app run needs the acting principal")
	if run.commit_sha != "" && !app_commit_valid(run.commit_sha) do return app_invalid("app run commit must be a full commit id")
	switch run.source {
	case .Published:
		if run.version_id == "" || run.commit_sha == "" || run.dirty do return app_invalid("a published run needs a version and a clean commit")
	case .Dev:
		if run.version_id != "" do return app_invalid("a dev run has no published version")
	}
	if run.inputs_json != "" && !app_inputs_valid(run.inputs_json) do return app_invalid("app run inputs must be a JSON object of at most 64 KiB")
	return {}
}

// ── Owned rows: repositories return cloned strings; release them with these. ──

app_destroy :: proc(row: ^App) {
	delete(string(row.app_id)); delete(string(row.owner_user_id)); delete(string(row.project_id))
	delete(row.slug); delete(row.name); delete(row.description); delete(row.manifest_path)
	delete(row.release_ref); delete(row.created_at); delete(row.updated_at)
	delete(string(row.newest_version_id)); delete(row.checked_at); delete(row.check_error)
	row^ = {}
}

app_env_destroy :: proc(row: ^App_Env) {
	delete(string(row.env_id)); delete(string(row.app_id)); delete(string(row.owner_user_id))
	delete(row.url_label); delete(row.desired_changed_by.id)
	delete(row.desired_changed_at); delete(row.created_at)
	row^ = {}
}

app_binding_destroy :: proc(row: ^App_Binding) {
	delete(string(row.env_id)); delete(string(row.owner_user_id)); delete(row.role)
	delete(string(row.bridge_id)); delete(row.updated_at)
	row^ = {}
}

app_grant_flag_destroy :: proc(row: ^App_Grant_Flag) {
	delete(string(row.env_id)); delete(string(row.bridge_id)); delete(string(row.owner_user_id)); delete(row.updated_at)
	row^ = {}
}

app_version_destroy :: proc(row: ^App_Version) {
	delete(string(row.version_id)); delete(string(row.app_id)); delete(string(row.owner_user_id))
	delete(row.source_ref); delete(row.commit_sha); delete(row.manifest_hash); delete(row.created_at)
	row^ = {}
}

app_run_destroy :: proc(row: ^App_Run) {
	delete(string(row.run_id)); delete(string(row.app_id)); delete(string(row.env_id))
	delete(string(row.owner_user_id)); delete(string(row.version_id)); delete(row.script); delete(row.commit_sha)
	delete(row.inputs_json); delete(row.started_by.id); delete(row.stopped_by.id)
	delete(string(row.bridge_id)); delete(row.reason); delete(row.reason_detail); delete(row.created_at)
	delete(row.started_at); delete(row.finished_at)
	row^ = {}
}

app_process_destroy :: proc(row: ^App_Process) {
	delete(string(row.process_id)); delete(string(row.run_id)); delete(string(row.owner_user_id))
	delete(row.name); delete(row.role); delete(string(row.bridge_id)); delete(row.session_id)
	delete(row.started_at); delete(row.finished_at); delete(row.unhealthy_since)
	row^ = {}
}

app_package_destroy :: proc(row: ^App_Package) {
	delete(string(row.app_id)); delete(string(row.owner_user_id)); delete(row.commit_sha)
	delete(row.manifest_hash); delete(row.package_json); delete(row.updated_at)
	row^ = {}
}

app_endpoint_destroy :: proc(row: ^App_Endpoint) {
	delete(string(row.process_id)); delete(string(row.run_id)); delete(string(row.owner_user_id))
	delete(row.service); delete(string(row.bridge_id)); delete(row.updated_at)
	row^ = {}
}

app_volume_destroy :: proc(row: ^App_Volume) {
	delete(string(row.volume_id)); delete(string(row.env_id)); delete(string(row.owner_user_id))
	delete(row.name); delete(string(row.bridge_id))
	delete(row.created_at); delete(row.updated_at)
	row^ = {}
}

app_secret_destroy :: proc(row: ^App_Secret) {
	delete(string(row.secret_id)); delete(string(row.env_id)); delete(string(row.owner_user_id))
	delete(row.name); delete(string(row.source_secret_id)); delete(row.sealed); delete(row.changed_by.id)
	delete(row.created_at); delete(row.changed_at)
	row^ = {}
}

app_run_secret_destroy :: proc(row: ^App_Run_Secret) {
	delete(string(row.run_id)); delete(string(row.owner_user_id)); delete(row.name)
	delete(string(row.secret_id)); delete(row.used_at)
	row^ = {}
}

// app_rows_destroy releases a list returned by the app repository.
app_rows_destroy :: proc(rows: []$T, destroy: proc(row: ^T)) {
	for &row in rows do destroy(&row)
	delete(rows)
}
