package contracts

// Hub to bridge commands for Apps & Scripts (docs/app-grants.md). The Hub names what to prepare or
// run; the bridge checks the owner's grant and derives every command itself.
//
// An old bridge ignores commands it does not know, and shell_start would turn an unknown session
// kind into a plain run. The Hub therefore sends none of these without the feature.
BRIDGE_FEATURE_APP_SESSION_V1 :: "app_session_v1"

APP_GRANT_OP_COMMAND :: "app_grant_op"
APP_RELEASE_COMMAND :: "app_release"
APP_PREPARE_COMMAND :: "app_prepare"
APP_PREPARE_STATUS_COMMAND :: "app_prepare_status"
APP_START_COMMAND :: "app_start"
APP_STATUS_COMMAND :: "app_status"
APP_RUN_INPUT_COMMAND :: "app_run_input"
APP_VOLUME_DELETE_COMMAND :: "app_volume_delete"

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
