package contracts

// Hub to bridge commands for Apps & Scripts (docs/app-grants.md). The Hub names what to prepare or
// run; the bridge checks the owner's grant and derives every command itself.
//
// An old bridge ignores commands it does not know, and shell_start would turn an unknown session
// kind into a plain run. The Hub therefore sends none of these without the feature.
BRIDGE_FEATURE_APP_SESSION_V1 :: "app_session_v1"

// A bridge with app_streams_v1 takes app_registry and the remote_needs of app_start: it opens a
// loopback listener for each need that runs on another machine (docs/app-runs.md). The Hub sends
// neither to a bridge without it.
BRIDGE_FEATURE_APP_STREAMS_V1 :: "app_streams_v1"
BRIDGE_FEATURE_APP_DELETE_V1 :: "app_delete_v1" // verified volume targets and physical log removal

APP_GRANT_OP_COMMAND :: "app_grant_op"
APP_RELEASE_COMMAND :: "app_release"
APP_PREPARE_COMMAND :: "app_prepare"
APP_PREPARE_STATUS_COMMAND :: "app_prepare_status"
APP_START_COMMAND :: "app_start"
APP_STATUS_COMMAND :: "app_status"
APP_RUN_INPUT_COMMAND :: "app_run_input"
APP_VOLUME_DELETE_COMMAND :: "app_volume_delete"
APP_PURGE_LOG_COMMAND :: "app_purge_log"
APP_REGISTRY_COMMAND :: "app_registry"

// App_Registry_Entry_Wire is one service of a run in app_registry: where it runs and whether it is
// ready. It carries no port: a service on another machine is reached through the Hub (B2).
App_Registry_Entry_Wire :: struct {
	service, bridge_id, protocol, state: string, // protocol "http" or "tcp"; state "ready" or "gone"
	generation:                          i64,
}

// App_Registry_Wire is the whole registry of one run. A bridge keeps the snapshot with the highest
// revision and ignores an older one that arrives late.
App_Registry_Wire :: struct {
	type, command_id, run_id: string,
	revision:                 i64,
	services:                 []App_Registry_Entry_Wire,
}

// App_Remote_Need_Wire is one need of a starting process that runs on another machine. The bridge
// gives the process a loopback listener for it instead of the service's own port.
App_Remote_Need_Wire :: struct {
	service, protocol: string,
}

// App_Secret_Wire is one secret in app_start: ciphertext the Hub cannot open. The bridge opens it and
// takes the value only if the sealed document names this very app, environment and secret, or the
// source that the owner's sealed reference names.
App_Secret_Wire :: struct {
	name, sealed: string,
	reference:    string, // sealed; "" for the app's own secret
}

// App_Volume_Wire is one volume in app_start. Without `create` the directory must exist.
App_Volume_Wire :: struct {
	name:   string,
	create: bool,
}

// The documents an owner's device seals with the vault. Exactly these members.
APP_SECRET_DOCUMENT :: "app_secret"
APP_SECRET_REFERENCE_DOCUMENT :: "app_secret_reference"

App_Secret_Document :: struct {
	type, app_id, env_id, name, value: string,
}

App_Secret_Reference_Document :: struct {
	type, app_id, env_id, name:         string,
	from_app_id, from_env_id, from_name: string,
}

// The owner's order to delete a volume's data. It passes the checks of a grant; session_id is the environment.
App_Volume_Delete_Document :: struct {
	bridge_id, session_id, kind, boot_id, nonce, app_id, name: string,
	timestamp:                                                i64,
}
