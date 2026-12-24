package main

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import app "odin_test:hub/app"
import contracts "odin_test:contracts"
import bots "odin_test:hub/service/bots"
import crashlog "odin_test:lib/crashlog"
import platform "odin_test:hub/platform"
import user_service "odin_test:hub/service/user"
import httpc "odin_test:lib/httpc"
import nats "odin_test:lib/nats"


main :: proc() {
	crashlog.install("ham-hub")
	// libcurl global init, once, before any thread (src/lib/httpc).
	if ok, message := httpc.init(); !ok {
		fmt.eprintln("ham-hub:", message)
		os.exit(1)
	}
	// Records the linked client without opening a connection or starting threads.
	fmt.eprintln("ham-hub: nats.c", nats.version())
	config := app.default_config()
	// Before anything else, including the users/tokens subcommands.
	legacy_value, legacy_present := os.lookup_env("HAM_AUTH_MODE", context.allocator)
	if ok, message := app.check_legacy_auth_mode(legacy_value, legacy_present); !ok {
		fmt.eprintln(message)
		os.exit(2)
	}
	apply_oidc_env(&config)
	parse_nats_args(&config)
	if is_users_command() {
		ok, message := run_users_command(&config)
		if !ok {
			fmt.eprintln(message)
			os.exit(1)
		}
		return
	}
	if is_remote_bridges_command() {
		ok, message := run_remote_bridges_command(&config)
		if !ok {
			fmt.eprintln(message)
			os.exit(1)
		}
		if message != "" do fmt.println(message)
		return
	}
	if is_tokens_command() {
		fmt.eprintln("ham-hub tokens was removed: Ninjy user tokens are no longer supported; users sign in with OIDC")
		os.exit(1)
	}
	parse_args(&config, strict = true)
	if strings.trim_space(config.nats_url) == "" { fmt.eprintln("ham-hub: --nats-url / HEIMDALL_NATS_URL is required"); os.exit(2) }
	// Flags and env validate the host as they set it; this also covers the default.
	if ok, message := app.validate_bind_host(config.bind_host); !ok {
		fmt.eprintln("ham-hub:", message)
		os.exit(2)
	}
	if app.vapid_is_configured(config) && strings.trim_space(config.vapid_subject) == "" {
		fmt.eprintln("ham-hub: WARNING VAPID keys are set but HEIMDALL_VAPID_SUBJECT / --vapid-subject is empty; push services may reject VAPID JWTs without a mailto: or https: contact")
	}
	// The server requires OIDC bearer + browser login configuration; there is no
	// other way for a user to authenticate.
	if oidc_ok, oidc_error := app.require_oidc_config(config); !oidc_ok {
		fmt.eprintln(oidc_error)
		os.exit(2)
	}
	if config.oidc_allow_insecure_localhost {
		fmt.eprintln("ham-hub: WARNING HAM_OIDC_ALLOW_INSECURE_LOCALHOST is set: http:// OIDC endpoints on localhost are accepted. Local development only.")
	}
	normalized_preview_origin, preview_ok, preview_error := app.normalize_preview_origin(config.preview_origin, config.ui_origin)
	if !preview_ok {
		fmt.eprintln(preview_error)
		os.exit(2)
	}
	config.preview_origin = normalized_preview_origin
	fmt.eprintln(app.preview_legacy_path_notice(config.preview_origin, config.preview_legacy_path))
	app_hosts, app_hosts_ok, app_hosts_error := app.parse_app_origin(config)
	if !app_hosts_ok {
		fmt.eprintln(app_hosts_error)
		os.exit(2)
	}
	config.app_hosts = app_hosts
	fmt.eprintln(app.app_origin_notice(config.app_hosts))
	pairing_origins, pairing_ok, pairing_error := app.parse_pairing_hub_origins(config.pairing_hub_origins)
	if !pairing_ok {
		fmt.eprintln(pairing_error)
		os.exit(2)
	}
	config.pairing_hub_origin_list = pairing_origins
	if config.metrics_addr != "" {
		if _, _, metrics_ok, metrics_error := app.parse_metrics_addr(config.metrics_addr); !metrics_ok {
			fmt.eprintln(metrics_error)
			os.exit(2)
		}
	}
	static_ui_dir, static_ui_ok, static_ui_error := app.validate_static_ui_dir(config.static_ui_dir)
	if !static_ui_ok {
		fmt.eprintln("ham-hub:", static_ui_error)
		os.exit(2)
	}
	config.static_ui_dir = static_ui_dir
	if static_ui_dir != "" do fmt.eprintln("ham-hub: serving the Web UI from", static_ui_dir, "on the Hub host (unmatched GET/HEAD outside /api)")
	ok, message := app.run(config)
	if !ok {
		// Non-zero so systemd (and scripts) see a failed boot, e.g. an
		// unsupported HEIMDALL_DB_TELEMETRY value, instead of a clean exit.
		fmt.eprintln(message)
		os.exit(1)
	}
	fmt.println(message)
}

is_tokens_command :: proc() -> bool {
	for i := 1; i < len(os.args); i += 1 {
		if os.args[i] == "tokens" do return true
	}
	return false
}

is_users_command :: proc() -> bool {
	for i := 1; i < len(os.args); i += 1 {
		if os.args[i] == "users" do return true
	}
	return false
}

users_index :: proc() -> int {
	for i := 1; i < len(os.args); i += 1 {
		if os.args[i] == "users" do return i
	}
	return -1
}

run_users_command :: proc(config: ^app.Hub_Config) -> (bool, string) {
	idx := users_index()
	if idx < 0 || idx + 1 >= len(os.args) do return false, USERS_USAGE
	action := os.args[idx + 1]
	parse_token_global_args(config)
	graph: app.App_Graph
	ok, message := app.build_graph(&graph, config^)
	if !ok do return false, message
	defer app.shutdown_graph(&graph)
	switch action {
	case "link-oidc", "unlink-oidc", "logout", "disable", "enable":
		return run_users_oidc_link_command(&graph, action)
	case "create":
		name := arg_value("--name")
		email := arg_value("--email")
		if name == "" || email == "" do return false, "--name and --email are required"
		created, created_ok, created_err := user_service.create_user(&graph.users, user_service.Create_User_Input{name = name, email = email})
		if !created_ok do return false, created_err.message
		fmt.println("user_id=", string(created.user_id))
		fmt.println("next: ham-hub users link-oidc --user", string(created.user_id), "--subject <oidc-subject>")
		return true, ""
	}
	return false, USERS_USAGE
}

// C5.4: the cloud bridge kill switch, run on the hub host (no HTTP route).
is_remote_bridges_command :: proc() -> bool {
	return len(os.args) > 1 && os.args[1] == "remote-bridges"
}

REMOTE_BRIDGES_USAGE :: "usage: ham-hub remote-bridges pause|resume [--owner <user_id>] | remote-bridges status"

run_remote_bridges_command :: proc(config: ^app.Hub_Config) -> (bool, string) {
	args, ok, message := remote_bridges_args(os.args[:])
	if !ok do return false, message
	parse_token_global_args(config)
	// Every remaining flag must be a known hub flag (a mistyped --user must not turn a
	// per-account command into the hub-wide one).
	if gok, gmsg := parse_arg_list(config, args.global, true); !gok do return false, gmsg
	graph: app.App_Graph
	built, bmsg := app.build_graph(&graph, config^)
	if !built do return false, bmsg
	defer app.shutdown_graph(&graph)
	return app.remote_bridges_switch_command(&graph, args.action, args.owner)
}

Remote_Bridges_Args :: struct {
	action: string,
	owner:  string,
	global: []string, // [program, the hub's own flags...] for parse_arg_list
}

// remote_bridges_args validates `ham-hub remote-bridges <action> [--owner <id>]
// [hub flags]`. A kill switch must not widen its scope on a typo: --owner needs a
// value, may appear once and not with status; any other word after the action is
// refused here, and any other flag by parse_arg_list (strict).
remote_bridges_args :: proc(argv: []string) -> (Remote_Bridges_Args, bool, string) {
	if len(argv) < 3 || argv[1] != "remote-bridges" do return {}, false, REMOTE_BRIDGES_USAGE
	out := Remote_Bridges_Args{action = argv[2]}
	switch out.action {
	case "pause", "resume", "status":
	case:
		return {}, false, REMOTE_BRIDGES_USAGE
	}
	global := make([dynamic]string, 0, len(argv), context.temp_allocator)
	append(&global, argv[0])
	owner_seen := false
	for i := 3; i < len(argv); i += 1 {
		a := argv[i]
		if a == "--owner" || strings.has_prefix(a, "--owner=") {
			if owner_seen do return {}, false, "--owner may be given once"
			owner_seen = true
			v := ""
			if a == "--owner" {
				if i + 1 < len(argv) {
					v = argv[i + 1]
					i += 1
				}
			} else {
				v = a[len("--owner="):]
			}
			v = strings.trim_space(v)
			if v == "" || strings.has_prefix(v, "-") do return {}, false, "--owner needs an account id (user_id)"
			out.owner = v
			continue
		}
		if !strings.has_prefix(a, "--") do return {}, false, fmt.tprintf("unexpected argument %q; %s", a, REMOTE_BRIDGES_USAGE)
		append(&global, a)
		// A hub flag's value travels with it.
		if !strings.contains(a, "=") && i + 1 < len(argv) && !strings.has_prefix(argv[i + 1], "--") {
			append(&global, argv[i + 1])
			i += 1
		}
	}
	if out.action == "status" && owner_seen do return {}, false, "status takes no --owner"
	out.global = global[:]
	return out, true, ""
}

USERS_USAGE :: "usage: ham-hub users create --name <name> --email <email> | users link-oidc --user <user_id> [--issuer <iss>] --subject <sub> | users unlink-oidc --user <user_id> [--issuer <iss>] | users logout --user <user_id> | users disable|enable --user <user_id>"

// run_users_oidc_link_command binds/unbinds an OIDC (issuer, subject) to an
// existing Hub user. This is how an operator maps an existing account to its
// identity-provider subject when automatic claiming is off (the default).
run_users_oidc_link_command :: proc(graph: ^app.App_Graph, action: string) -> (bool, string) {
	user_id := arg_value("--user")
	issuer := arg_value("--issuer")
	return app.users_oidc_link_command(&graph.db, graph.config.oidc_issuer, platform.clock_now(&graph.clock), action, user_id, issuer, arg_value("--subject"))
}

// The users subcommand has its own flags (--name, --email, --user, ...), so
// unknown flags are tolerated there.
parse_token_global_args :: proc(config: ^app.Hub_Config) {
	parse_args(config, strict = false)
}

arg_value :: proc(name: string) -> string {
	for i := 1; i + 1 < len(os.args); i += 1 {
		if os.args[i] == name do return os.args[i + 1]
	}
	return ""
}

// env_lookup is the process-environment lookup for app.apply_core_env.
env_lookup :: proc(name: string) -> string {
	return os.get_env_alloc(name, context.temp_allocator)
}

// parse_args resolves configuration as built-in default -> environment ->
// flags, then exits 2 on any invalid core setting or (strict, server mode) an
// unknown flag.
parse_args :: proc(config: ^app.Hub_Config, strict: bool) {
	// VAPID config resolves as: built-in default -> environment -> flags. Applying
	// env first (below) and flags second (in the loop) keeps precedence uniform
	// across all VAPID fields.
	apply_vapid_env(config)
	apply_action_filter_env(config)
	apply_telegram_env(config)
	apply_whatsapp_env(config)
	apply_remote_worker_env(config)
	apply_paddle_env(config)
	apply_github_env(config)
	apply_coordinator_idle_env(config)
	// Core server settings (HEIMDALL_LISTEN, HEIMDALL_HOST, HEIMDALL_PORT,
	// HEIMDALL_DB, ...): see app.CORE_SETTINGS. Flags below override them.
	if ok, message := app.apply_core_env(config, env_lookup); !ok {
		fmt.eprintln("ham-hub:", message)
		os.exit(2)
	}

	// public_app_origin resolves env -> flag -> ui_origin (no built-in default).
	//
	// It is the origin baked into the absolute click href of every Web Push
	// notification (agent_action_handlers.odin -> build_push_payload_json), so
	// each deployment must point it at its own PWA; app.resolve_public_app_origin
	// falls back to ui_origin, where the PWA normally lives.
	if v := os.get_env_alloc("HEIMDALL_PUBLIC_APP_ORIGIN", context.allocator); v != "" {
		config.public_app_origin = v
	}
	// metrics_addr resolves default (off) -> env -> flag. Loopback only by
	// convention; see Hub_Config.metrics_addr.
	if v := os.get_env_alloc("HEIMDALL_METRICS_ADDR", context.allocator); v != "" {
		config.metrics_addr = v
	}
	// retention_modes resolves default (dry run) -> env -> flag.
	if v := os.get_env_alloc("HEIMDALL_RETENTION", context.allocator); v != "" {
		config.retention_modes = v
	}
	// log_push_url resolves default (off) -> env -> flag. Loopback by convention
	// (VictoriaLogs on 127.0.0.1:9428 in tools/telemetry/hub).
	if v := os.get_env_alloc("HEIMDALL_LOG_PUSH_URL", context.allocator); v != "" {
		config.log_push_url = v
	}
	if v := os.get_env_alloc("HEIMDALL_GRAFANA_URL", context.allocator); v != "" {
		config.grafana_url = v
	}
	// DB telemetry is env-only (boot-time; docs/reference/db-telemetry.md).
	config.db_lock = os.get_env_alloc("HEIMDALL_DB_LOCK", context.allocator)
	if v := os.get_env_alloc("HEIMDALL_DB_READ_POOL_SIZE", context.allocator); v != "" {
		config.db_read_pool_size = -1
		if parsed, ok := strconv.parse_int(v); ok && parsed >= 1 && parsed <= 16 {
			config.db_read_pool_size = int(parsed)
		}
	}
	config.db_telemetry = os.get_env_alloc("HEIMDALL_DB_TELEMETRY", context.allocator)
	if v := os.get_env_alloc("HEIMDALL_DB_SLOW_MS", context.allocator); v != "" {
		if parsed, ok := strconv.parse_int(v); ok && parsed >= 0 do config.db_slow_ms = int(parsed)
	}
	if v := os.get_env_alloc("HEIMDALL_DB_SAMPLE_N", context.allocator); v != "" {
		if parsed, ok := strconv.parse_int(v); ok && parsed >= 0 do config.db_sample_n = int(parsed)
	}
	// pairing_hub_origins resolves default (none) -> env -> flag.
	if v := os.get_env_alloc("HEIMDALL_PAIRING_HUB_ORIGINS", context.allocator); v != "" {
		config.pairing_hub_origins = v
	}
	if ok, message := parse_arg_list(config, os.args[:], strict); !ok {
		fmt.eprintln(message)
		os.exit(2)
	}
	app.resolve_public_app_origin(config)
}

// parse_arg_list applies command-line flags (args[0] is the program name) over
// the environment-resolved config. Invalid core settings fail; with strict set
// (server mode) so does any other unrecognised --flag, or a flag missing its
// value. Other existing validation failures still exit 2 directly.
parse_arg_list :: proc(config: ^app.Hub_Config, args: []string, strict: bool) -> (bool, string) {
	for i := 1; i < len(args); i += 1 {
		arg := args[i]
		if arg == "--telegram-bot-token-file" && i + 1 < len(args) {
			config.telegram_bot_token = read_key_file(args[i + 1]); i += 1
		} else if arg == "--telegram-api-base" && i + 1 < len(args) {
			config.telegram_api_base = strings.clone(args[i + 1]); i += 1
		} else if arg == "--whatsapp-access-token-file" && i + 1 < len(args) {
			config.whatsapp_access_token = read_key_file(args[i + 1]); i += 1
		} else if arg == "--whatsapp-app-secret-file" && i + 1 < len(args) {
			config.whatsapp_app_secret = read_key_file(args[i + 1]); i += 1
		} else if arg == "--whatsapp-verify-token-file" && i + 1 < len(args) {
			config.whatsapp_verify_token = read_key_file(args[i + 1]); i += 1
		} else if arg == "--whatsapp-phone-number-id" && i + 1 < len(args) {
			config.whatsapp_phone_number_id = strings.clone(args[i + 1]); i += 1
		} else if arg == "--whatsapp-business-account-id" && i + 1 < len(args) {
			config.whatsapp_business_account_id = strings.clone(args[i + 1]); i += 1
		} else if arg == "--whatsapp-api-base" && i + 1 < len(args) {
			config.whatsapp_api_base = strings.clone(args[i + 1]); i += 1
		} else if app.is_core_flag(arg) {
			// --listen, --host, --port, --db, --migrations-dir, --ui-origin,
			// --preview-origin, --preview-legacy-path, --app-origin,
			// --static-ui-dir and --forwarded-for-trusted-cidr (comma-separated).
			if i + 1 >= len(args) do return false, fmt.tprintf("ham-hub: %s requires a value", arg)
			if ok, message := app.apply_core_setting(config, arg, args[i + 1], arg); !ok do return false, strings.concatenate({"ham-hub: ", message}, context.temp_allocator)
			i += 1
		} else if arg == "--nats-url" || arg == "--nats-creds-file" || arg == "--nats-ca-file" || arg == "--event-inbox-reconcile-seconds" || arg == "--legacy-event-notices" {
			// Applied (and their values validated) by parse_nats_args.
			i += 1
		} else if arg == "--trusted-proxy-cidr" || arg == "--login-url" || arg == "--logout-url" {
			// Removed with trusted-proxy authentication. Fail loudly so a stale
			// deployment config is noticed instead of silently ignored.
			fmt.eprintfln("ham-hub: %s was removed: users authenticate only with OIDC (see --oidc-* / HAM_OIDC_*). For client-IP resolution behind a proxy use --forwarded-for-trusted-cidr.", arg)
			os.exit(2)
		} else if arg == "--mcp-oauth-spike" {
			config.mcp_oauth_spike = true
		} else if arg == "--mcp-oauth-key-file" && i + 1 < len(args) {
			config.mcp_oauth_key_file = strings.clone(args[i + 1]); i += 1
		} else if arg == "--oidc-allow-insecure-localhost" {
			config.oidc_allow_insecure_localhost = true
		} else if arg == "--oidc-issuer" && i + 1 < len(args) {
			config.oidc_issuer = strings.clone(args[i + 1]); i += 1
		} else if arg == "--oidc-jwks-url" && i + 1 < len(args) {
			config.oidc_jwks_url = strings.clone(args[i + 1]); i += 1
		} else if arg == "--oidc-userinfo-url" && i + 1 < len(args) {
			config.oidc_userinfo_url = strings.clone(args[i + 1]); i += 1
		} else if arg == "--oidc-api-audience" && i + 1 < len(args) {
			config.oidc_api_audience = strings.clone(args[i + 1]); i += 1
		} else if arg == "--oidc-api-scope" && i + 1 < len(args) {
			config.oidc_api_scope = strings.clone(args[i + 1]); i += 1
		} else if arg == "--oidc-authorize-url" && i + 1 < len(args) {
			config.oidc_authorize_url = strings.clone(args[i + 1]); i += 1
		} else if arg == "--oidc-token-url" && i + 1 < len(args) {
			config.oidc_token_url = strings.clone(args[i + 1]); i += 1
		} else if arg == "--oidc-end-session-url" && i + 1 < len(args) {
			config.oidc_end_session_url = strings.clone(args[i + 1]); i += 1
		} else if arg == "--oidc-web-client-id" && i + 1 < len(args) {
			config.oidc_web_client_id = strings.clone(args[i + 1]); i += 1
		} else if arg == "--oidc-web-client-secret-file" && i + 1 < len(args) {
			config.oidc_web_client_secret_file = strings.clone(args[i + 1]); i += 1
		} else if arg == "--oidc-redirect-uri" && i + 1 < len(args) {
			config.oidc_redirect_uri = strings.clone(args[i + 1]); i += 1
		} else if arg == "--session-ttl-hours" && i + 1 < len(args) {
			parsed, ok := strconv.parse_int(args[i + 1])
			if !ok || parsed <= 0 { fmt.eprintln("--session-ttl-hours must be a positive integer"); os.exit(2) }
			config.session_ttl_hours = int(parsed)
			i += 1
		} else if arg == "--session-idle-hours" && i + 1 < len(args) {
			parsed, ok := strconv.parse_int(args[i + 1])
			if !ok || parsed <= 0 { fmt.eprintln("--session-idle-hours must be a positive integer"); os.exit(2) }
			config.session_idle_hours = int(parsed)
			i += 1
		} else if arg == "--oidc-claim-existing-users" && i + 1 < len(args) {
			parsed, ok := app.parse_bool_setting(args[i + 1])
			if !ok { fmt.eprintln("--oidc-claim-existing-users must be true or false"); os.exit(2) }
			config.oidc_claim_existing_users = parsed
			i += 1
		} else if arg == "--auto-provision-users" && i + 1 < len(args) {
			parsed, ok := app.parse_bool_setting(args[i + 1])
			if !ok { fmt.eprintln("--auto-provision-users must be true or false"); os.exit(2) }
			config.auto_provision_users_setting = parsed
			i += 1
		} else if arg == "--billing-enforce-plan-limits" {
			if i + 1 >= len(args) {
				fmt.eprintln("--billing-enforce-plan-limits requires true or false")
				os.exit(2)
			}
			config.billing_enforce_plan_limits = parse_plan_limits_setting(args[i + 1], "--billing-enforce-plan-limits")
			i += 1
		} else if arg == "--pairing-hub-origins" && i + 1 < len(args) {
			config.pairing_hub_origins = strings.clone(args[i + 1]); i += 1
		} else if arg == "--public-app-origin" && i + 1 < len(args) {
			config.public_app_origin = strings.clone(args[i + 1]); i += 1
		} else if arg == "--metrics-addr" && i + 1 < len(args) {
			config.metrics_addr = strings.clone(args[i + 1]); i += 1
		} else if arg == "--remote-worker-url" && i + 1 < len(args) {
			config.remote_worker_url = strings.clone(args[i + 1]); i += 1
		} else if arg == "--log-push-url" && i + 1 < len(args) {
			config.log_push_url = strings.clone(args[i + 1]); i += 1
		} else if arg == "--grafana-url" && i + 1 < len(args) {
			config.grafana_url = strings.clone(args[i + 1]); i += 1
		} else if arg == "--retention" {
			// A missing value must not be dropped: this is also the off switch.
			if i + 1 >= len(args) {
				fmt.eprintln("--retention requires <policy>=off|dry-run|delete")
				os.exit(2)
			}
			config.retention_modes = strings.clone(args[i + 1]); i += 1
		} else if arg == "--chain-archive-idle-days" {
			parsed, ok := 0, false
			if i + 1 < len(args) do parsed, ok = strconv.parse_int(args[i + 1])
			if !ok || parsed < 0 || parsed > contracts.Chain_Archive_Max_Idle_Days {
				fmt.eprintfln("--chain-archive-idle-days requires an integer from 0 (off) through %d", contracts.Chain_Archive_Max_Idle_Days)
				os.exit(2)
			}
			config.chain_archive_idle_days = parsed
			i += 1
		} else if arg == "--reaper-interval-seconds" && i + 1 < len(args) {
			if parsed, ok := strconv.parse_int(args[i + 1]); ok do config.reaper_interval_seconds = int(parsed)
			i += 1
		} else if arg == "--runtime-max-live-bridges" && i + 1 < len(args) {
			parsed, ok := strconv.parse_int(args[i + 1])
			if !ok || parsed <= 0 { fmt.eprintln("max-live-bridges must be a positive integer"); os.exit(2) }
			config.runtime_max_live_bridges = int(parsed)
			i += 1
		} else if arg == "--runtime-max-live-bridges-per-owner" && i + 1 < len(args) {
			parsed, ok := strconv.parse_int(args[i + 1])
			if !ok || parsed <= 0 { fmt.eprintln("max-live-bridges-per-owner must be a positive integer"); os.exit(2) }
			config.runtime_max_live_bridges_per_owner = int(parsed)
			i += 1
		} else if arg == "--runtime-max-active-instances" && i + 1 < len(args) {
			parsed, ok := strconv.parse_int(args[i + 1])
			if !ok || parsed <= 0 { fmt.eprintln("max-active-instances must be a positive integer"); os.exit(2) }
			config.runtime_max_active_instances = int(parsed)
			i += 1
		} else if arg == "--runtime-max-active-instances-per-owner" && i + 1 < len(args) {
			parsed, ok := strconv.parse_int(args[i + 1])
			if !ok || parsed <= 0 { fmt.eprintln("max-active-instances-per-owner must be a positive integer"); os.exit(2) }
			config.runtime_max_active_instances_per_owner = int(parsed)
			i += 1
		} else if arg == "--runtime-terminal-entries-per-bridge" && i + 1 < len(args) {
			parsed, ok := strconv.parse_int(args[i + 1])
			if !ok || parsed <= 0 { fmt.eprintln("terminal-entries-per-bridge must be a positive integer"); os.exit(2) }
			config.runtime_terminal_entries_per_bridge = int(parsed)
			i += 1
		} else if arg == "--runtime-terminal-retention-seconds" && i + 1 < len(args) {
			parsed, ok := strconv.parse_int(args[i + 1])
			if !ok || parsed <= 0 { fmt.eprintln("terminal-retention-seconds must be a positive integer"); os.exit(2) }
			config.runtime_terminal_retention_seconds = int(parsed)
			i += 1
		} else if (arg == "--coordinator-idle-completed-seconds" || arg == "--coordinator-idle-seconds") && i + 1 < len(args) {
			parsed, ok := app.parse_idle_seconds(args[i + 1])
			if !ok { fmt.eprintln(arg, "must be a nonnegative integer (0 disables)"); os.exit(2) }
			if arg == "--coordinator-idle-completed-seconds" {
				config.coordinator_idle_completed_seconds = parsed
			} else {
				config.coordinator_idle_seconds = parsed
			}
			i += 1
		} else if arg == "--lease-stall-seconds" && i + 1 < len(args) {
			parsed, ok := app.parse_idle_seconds(args[i + 1])
			if !ok { fmt.eprintln(arg, "must be a nonnegative integer (0 disables)"); os.exit(2) }
			config.lease_stall_seconds = parsed
			i += 1
		} else if arg == "--recovery-tasks" && i + 1 < len(args) {
			parsed, ok := app.parse_bool_setting(args[i + 1])
			if !ok { fmt.eprintln(arg, "must be true or false"); os.exit(2) }
			config.recovery_tasks = parsed
			i += 1
		} else if arg == "--title-nudge-cooldown-seconds" && i + 1 < len(args) {
			if parsed, ok := strconv.parse_int(args[i + 1]); ok do config.title_nudge_cooldown_seconds = int(parsed)
			i += 1
		} else if arg == "--vapid-public-key" && i + 1 < len(args) {
			config.vapid_public_key = strings.clone(args[i + 1]); i += 1
		} else if arg == "--vapid-private-key" && i + 1 < len(args) {
			config.vapid_private_key = strings.clone(args[i + 1]); i += 1
		} else if arg == "--vapid-private-key-file" && i + 1 < len(args) {
			config.vapid_private_key = read_key_file(args[i + 1]); i += 1
		} else if arg == "--vapid-subject" && i + 1 < len(args) {
			config.vapid_subject = strings.clone(args[i + 1]); i += 1
		} else if strict && strings.has_prefix(arg, "--") {
			// Fail on a typo instead of silently running with a default (e.g. a
			// misspelled --forwarded-for-trusted-cidr). Known flags land here only
			// when their value is missing.
			return false, fmt.tprintf("ham-hub: unknown flag or missing value: %s", arg)
		}
	}
	return true, ""
}

// apply_oidc_env seeds OIDC provider settings from HAM_OIDC_* (flags parsed
// later override these). It runs before the users/tokens subcommands so they see
// whether OIDC is configured. No issuer, endpoint or audience is hard-coded.
apply_oidc_env :: proc(config: ^app.Hub_Config) {
	if v := os.get_env_alloc("HEIMDALL_EVENT_INBOX_RECONCILE_SECONDS", context.temp_allocator); v != "" {
  parsed,ok:=strconv.parse_int(v)
  if !ok || parsed<1 || parsed>86400 {fmt.eprintln("HEIMDALL_EVENT_INBOX_RECONCILE_SECONDS requires 1..86400"); os.exit(2)}
  config.event_inbox_reconcile_seconds=int(parsed)
 }
 if v := os.get_env_alloc("HEIMDALL_NATS_URL", context.allocator); v != "" do config.nats_url = v
	if v := os.get_env_alloc("HEIMDALL_NATS_CREDS_FILE", context.allocator); v != "" do config.nats_creds_file = v
	if v := os.get_env_alloc("HEIMDALL_NATS_CA_FILE", context.allocator); v != "" do config.nats_ca_file = v
	if v := os.get_env_alloc("HAM_OIDC_ISSUER", context.allocator); v != "" do config.oidc_issuer = v
	if v := os.get_env_alloc("HAM_OIDC_JWKS_URL", context.allocator); v != "" do config.oidc_jwks_url = v
	if v := os.get_env_alloc("HAM_OIDC_USERINFO_URL", context.allocator); v != "" do config.oidc_userinfo_url = v
	if v := os.get_env_alloc("HAM_OIDC_API_AUDIENCE", context.allocator); v != "" do config.oidc_api_audience = v
	if v := os.get_env_alloc("HAM_OIDC_API_SCOPE", context.allocator); v != "" do config.oidc_api_scope = v
	if v := os.get_env_alloc("HAM_OIDC_AUTHORIZE_URL", context.allocator); v != "" do config.oidc_authorize_url = v
	if v := os.get_env_alloc("HAM_OIDC_TOKEN_URL", context.allocator); v != "" do config.oidc_token_url = v
	if v := os.get_env_alloc("HAM_OIDC_END_SESSION_URL", context.allocator); v != "" do config.oidc_end_session_url = v
	if v := os.get_env_alloc("HAM_OIDC_WEB_CLIENT_ID", context.allocator); v != "" do config.oidc_web_client_id = v
	if v := os.get_env_alloc("HAM_OIDC_WEB_CLIENT_SECRET_FILE", context.allocator); v != "" do config.oidc_web_client_secret_file = v
	if v := os.get_env_alloc("HAM_OIDC_REDIRECT_URI", context.allocator); v != "" do config.oidc_redirect_uri = v
	if v := os.get_env_alloc("HAM_SESSION_TTL_HOURS", context.allocator); v != "" {
		parsed, ok := strconv.parse_int(v)
		if !ok || parsed <= 0 { fmt.eprintln("HAM_SESSION_TTL_HOURS must be a positive integer"); os.exit(2) }
		config.session_ttl_hours = int(parsed)
	}
	if v := os.get_env_alloc("HAM_SESSION_IDLE_HOURS", context.allocator); v != "" {
		parsed, ok := strconv.parse_int(v)
		if !ok || parsed <= 0 { fmt.eprintln("HAM_SESSION_IDLE_HOURS must be a positive integer"); os.exit(2) }
		config.session_idle_hours = int(parsed)
	}
	// Development only: accept http:// OIDC endpoints whose host is exactly a
	// loopback name. Never set in production; startup prints a warning.
	if v := os.get_env_alloc("HAM_OIDC_ALLOW_INSECURE_LOCALHOST", context.allocator); v != "" {
		if v != "1" { fmt.eprintln("HAM_OIDC_ALLOW_INSECURE_LOCALHOST must be 1 when set"); os.exit(2) }
		config.oidc_allow_insecure_localhost = true
	}
	if v := os.get_env_alloc("HAM_OIDC_CLAIM_EXISTING_USERS", context.allocator); v != "" {
		parsed, ok := app.parse_bool_setting(v)
		if !ok { fmt.eprintln("HAM_OIDC_CLAIM_EXISTING_USERS must be true or false"); os.exit(2) }
		config.oidc_claim_existing_users = parsed
	}
	if v := os.get_env_alloc("HAM_AUTO_PROVISION_USERS", context.allocator); v != "" {
		parsed, ok := app.parse_bool_setting(v)
		if !ok { fmt.eprintln("HAM_AUTO_PROVISION_USERS must be true or false"); os.exit(2) }
		config.auto_provision_users_setting = parsed
	}
}

// apply_vapid_env seeds VAPID config from the environment:
// HEIMDALL_VAPID_PUBLIC_KEY, HEIMDALL_VAPID_PRIVATE_KEY (inline) or
// HEIMDALL_VAPID_PRIVATE_KEY_FILE (path), and HEIMDALL_VAPID_SUBJECT. Command
// line flags are applied afterwards and override these. The private key is a
// secret and is never printed.
apply_vapid_env :: proc(config: ^app.Hub_Config) {
	if v := os.get_env_alloc("HEIMDALL_VAPID_PUBLIC_KEY", context.allocator); v != "" do config.vapid_public_key = v
	if v := os.get_env_alloc("HEIMDALL_VAPID_PRIVATE_KEY", context.allocator); v != "" {
		config.vapid_private_key = v
	} else if path := os.get_env_alloc("HEIMDALL_VAPID_PRIVATE_KEY_FILE", context.allocator); path != "" {
		config.vapid_private_key = read_key_file(path)
	}
	if v := os.get_env_alloc("HEIMDALL_VAPID_SUBJECT", context.allocator); v != "" do config.vapid_subject = v
}

// read_key_file loads a secret key from a file, trimming trailing
// whitespace/newlines. Returns "" if missing or unreadable. The generic warning
// never includes the path or contents; both may contain secret text.
read_key_file :: proc(path: string) -> string {
	data, err := os.read_entire_file(path, context.allocator)
	if err != nil {
		fmt.eprintln("ham-hub: WARNING could not read secret key file")
		return ""
	}
	defer delete(data)
	return strings.clone(strings.trim_space(string(data)))
}

// Reject malformed overrides rather than silently disabling enforcement.
parse_plan_limits_setting :: proc(value, source: string) -> bool {
	normalized := strings.to_lower(value, context.temp_allocator)
	if normalized == "true" do return true
	if normalized == "false" do return false
	fmt.eprintln(source, "must be true or false")
	os.exit(2)
}

// GitHub App for delivery: secrets stay on the server and are never printed.
apply_github_env :: proc(config: ^app.Hub_Config) {
	config.github_app_slug = os.get_env_alloc("HEIMDALL_GITHUB_APP_SLUG", context.allocator)
	config.github_client_id = os.get_env_alloc("HEIMDALL_GITHUB_CLIENT_ID", context.allocator)
	config.github_client_secret = os.get_env_alloc("HEIMDALL_GITHUB_CLIENT_SECRET", context.allocator)
	config.github_webhook_secret = os.get_env_alloc("HEIMDALL_GITHUB_WEBHOOK_SECRET", context.allocator)
	config.github_web_url = os.get_env_alloc("HEIMDALL_GITHUB_WEB_URL", context.allocator)
	config.github_api_url = os.get_env_alloc("HEIMDALL_GITHUB_API_URL", context.allocator)
	// The app's private key (PEM), from a file (preferred) or the variable.
	if path := os.get_env_alloc("HEIMDALL_GITHUB_PRIVATE_KEY_FILE", context.temp_allocator); path != "" {
		config.github_private_key = read_key_file(path)
	} else {
		config.github_private_key = os.get_env_alloc("HEIMDALL_GITHUB_PRIVATE_KEY", context.allocator)
	}
}

// Paddle secrets stay on the server and are never printed.
apply_paddle_env :: proc(config: ^app.Hub_Config) {
	if v := os.get_env_alloc("HEIMDALL_BILLING_ENFORCE_PLAN_LIMITS", context.allocator); v != "" {
		config.billing_enforce_plan_limits = parse_plan_limits_setting(v, "HEIMDALL_BILLING_ENFORCE_PLAN_LIMITS")
	}
	if v := os.get_env_alloc("HEIMDALL_PADDLE_ENVIRONMENT", context.allocator); v != "" do config.paddle_environment = v
	config.paddle_api_key = os.get_env_alloc("HEIMDALL_PADDLE_API_KEY", context.allocator)
	config.paddle_client_token = os.get_env_alloc("HEIMDALL_PADDLE_CLIENT_TOKEN", context.allocator)
	config.paddle_webhook_secret = os.get_env_alloc("HEIMDALL_PADDLE_WEBHOOK_SECRET", context.allocator)
	config.paddle_hobbyist_price_id = os.get_env_alloc("HEIMDALL_PADDLE_HOBBYIST_PRICE_ID", context.allocator)
	if v := os.get_env_alloc("HEIMDALL_PADDLE_PAST_DUE_GRACE_SECONDS", context.allocator); v != "" {
		parsed, ok := strconv.parse_int(v)
		config.paddle_past_due_grace_seconds = int(parsed) if ok && parsed >= 0 else -1
	}
}

// apply_coordinator_idle_env: the coordinator idle-stop timers (and the
// lease stall window, HEIMDALL_LEASE_STALL_SECONDS) resolve
// default -> env -> flag (REQ-CIS-1). A malformed value fails loudly rather
// than silently disabling or shortening the timer.
apply_coordinator_idle_env :: proc(config: ^app.Hub_Config) {
	if v := os.get_env_alloc("HEIMDALL_RECOVERY_TASKS", context.temp_allocator); v != "" {
		parsed, ok := app.parse_bool_setting(v)
		if !ok { fmt.eprintln("HEIMDALL_RECOVERY_TASKS must be true or false"); os.exit(2) }
		config.recovery_tasks = parsed
	}
	names := [3]string{"HEIMDALL_COORDINATOR_IDLE_COMPLETED_SECONDS", "HEIMDALL_COORDINATOR_IDLE_SECONDS", "HEIMDALL_LEASE_STALL_SECONDS"}
	targets := [3]^int{&config.coordinator_idle_completed_seconds, &config.coordinator_idle_seconds, &config.lease_stall_seconds}
	for name, i in names {
		v := os.get_env_alloc(name, context.temp_allocator)
		if v == "" do continue
		parsed, ok := app.parse_idle_seconds(v)
		if !ok { fmt.eprintln(name, "must be a nonnegative integer (0 disables)"); os.exit(2) }
		targets[i]^ = parsed
	}
}

// apply_remote_worker_env reads the remote-bridge Worker settings (C1.2) and the
// enrol-ticket signing key (C6.1). The URL may be overridden by --remote-worker-url;
// the keys come only from the environment or a file, and are never logged.
apply_remote_worker_env :: proc(config: ^app.Hub_Config) {
	if v := os.get_env_alloc("HEIMDALL_REMOTE_WORKER_URL", context.allocator); v != "" do config.remote_worker_url = v
	if v := os.get_env_alloc("HEIMDALL_REMOTE_BRIDGES_PAUSED", context.temp_allocator); v == "1" || v == "true" do config.remote_bridges_paused = true
	if key := os.get_env_alloc("HEIMDALL_REMOTE_WORKER_KEY", context.allocator); key != "" {
		config.remote_worker_key = key
	} else if path := os.get_env_alloc("HEIMDALL_REMOTE_WORKER_KEY_FILE", context.temp_allocator); path != "" {
		config.remote_worker_key = read_key_file(path)
	}
	// The enrol-ticket signing key (C6.1): a file only, never an inline value. A set
	// but unreadable file is a configuration error; the key's form is checked when
	// the graph is built (a malformed key refuses the start).
	if path := os.get_env_alloc("HEIMDALL_REMOTE_TICKET_KEY_FILE", context.temp_allocator); path != "" {
		config.remote_ticket_key = read_key_file(path)
		if config.remote_ticket_key == "" {
			fmt.eprintln("HEIMDALL_REMOTE_TICKET_KEY_FILE is set but could not be read (or is empty)")
			os.exit(2)
		}
	}
}

// apply_telegram_env seeds configuration before flags; secrets are never logged.
apply_telegram_env :: proc(config: ^app.Hub_Config) {

	if token := os.get_env_alloc("HEIMDALL_TELEGRAM_BOT_TOKEN", context.allocator); token != "" {
		config.telegram_bot_token = token
	} else if path := os.get_env_alloc("HEIMDALL_TELEGRAM_BOT_TOKEN_FILE", context.allocator); path != "" {
		config.telegram_bot_token = read_key_file(path)
	}
	config.canonical_telegram = os.get_env_alloc("HEIMDALL_CANONICAL_TELEGRAM", context.temp_allocator) == "true"
	if base := os.get_env_alloc("HEIMDALL_TELEGRAM_API_BASE", context.allocator); base != "" do config.telegram_api_base = base
	if raw := os.get_env_alloc("HEIMDALL_BOT_TIMERS_JSON", context.allocator); raw != "" {
		if !bots.apply_bot_timers_json(&config.bot_timers, raw) {
			fmt.eprintln("HEIMDALL_BOT_TIMERS_JSON must be an object with known timer keys and integer values")
			os.exit(2)
		}
	}
}

// Environment is resolved before flags; credential values are never logged.
apply_whatsapp_env :: proc(config: ^app.Hub_Config) {
	if value := os.get_env_alloc("HEIMDALL_WHATSAPP_ACCESS_TOKEN", context.temp_allocator); value != "" {
		config.whatsapp_access_token = strings.clone(value)
	} else if path := os.get_env_alloc("HEIMDALL_WHATSAPP_ACCESS_TOKEN_FILE", context.temp_allocator); path != "" {
		config.whatsapp_access_token = read_key_file(path)
	}
	if value := os.get_env_alloc("HEIMDALL_WHATSAPP_APP_SECRET", context.temp_allocator); value != "" {
		config.whatsapp_app_secret = strings.clone(value)
	} else if path := os.get_env_alloc("HEIMDALL_WHATSAPP_APP_SECRET_FILE", context.temp_allocator); path != "" {
		config.whatsapp_app_secret = read_key_file(path)
	}
	if value := os.get_env_alloc("HEIMDALL_WHATSAPP_VERIFY_TOKEN", context.temp_allocator); value != "" {
		config.whatsapp_verify_token = strings.clone(value)
	} else if path := os.get_env_alloc("HEIMDALL_WHATSAPP_VERIFY_TOKEN_FILE", context.temp_allocator); path != "" {
		config.whatsapp_verify_token = read_key_file(path)
	}
	if value := os.get_env_alloc("HEIMDALL_WHATSAPP_PHONE_NUMBER_ID", context.temp_allocator); value != "" {
		config.whatsapp_phone_number_id = strings.clone(value)
	} else if path := os.get_env_alloc("HEIMDALL_WHATSAPP_PHONE_NUMBER_ID_FILE", context.temp_allocator); path != "" {
		config.whatsapp_phone_number_id = read_key_file(path)
	}
	if value := os.get_env_alloc("HEIMDALL_WHATSAPP_BUSINESS_ACCOUNT_ID", context.temp_allocator); value != "" {
		config.whatsapp_business_account_id = strings.clone(value)
	} else if path := os.get_env_alloc("HEIMDALL_WHATSAPP_BUSINESS_ACCOUNT_ID_FILE", context.temp_allocator);
	   path != "" {
		config.whatsapp_business_account_id = read_key_file(path)
	}
	config.canonical_whatsapp_owner = strings.clone(strings.trim_space(os.get_env_alloc("HEIMDALL_CANONICAL_WHATSAPP_OWNER", context.temp_allocator)))
	if base := os.get_env_alloc("HEIMDALL_WHATSAPP_API_BASE", context.temp_allocator); base != "" do config.whatsapp_api_base = strings.clone(base)
}

// Parse before users subcommands as well as server startup.
parse_nats_args :: proc(config: ^app.Hub_Config) {
	for i := 1; i < len(os.args); i += 1 {
		arg := os.args[i]
		if arg == "--event-inbox-reconcile-seconds" {
   if i+1>=len(os.args) {fmt.eprintln(arg,"requires 1..86400"); os.exit(2)}
   parsed,ok:=strconv.parse_int(os.args[i+1])
   if !ok || parsed<1 || parsed>86400 {fmt.eprintln(arg,"requires 1..86400"); os.exit(2)}
   config.event_inbox_reconcile_seconds=int(parsed)
   i+=1
   continue
  }
  if arg == "--legacy-event-notices" {
			if i + 1 >= len(os.args) { fmt.eprintln(arg, "requires true or false"); os.exit(2) }
			value, ok := app.parse_bool_setting(os.args[i + 1])
			if !ok { fmt.eprintln(arg, "requires true or false"); os.exit(2) }
			config.legacy_event_notices = value
			i += 1
			continue
		}
		if arg != "--nats-url" && arg != "--nats-creds-file" && arg != "--nats-ca-file" do continue
		if i + 1 >= len(os.args) || strings.has_prefix(os.args[i + 1], "--") {
			fmt.eprintln(arg, "requires a value"); os.exit(2)
		}
		value := strings.clone(os.args[i + 1])
		if arg == "--nats-url" do config.nats_url = value
		if arg == "--nats-creds-file" do config.nats_creds_file = value
		if arg == "--nats-ca-file" do config.nats_ca_file = value
		i += 1
	}
}

apply_action_filter_env :: proc(config:^app.Hub_Config) {
 if raw:=os.get_env_alloc("HEIMDALL_AUTOMATION_MAX_PER_OWNER",context.temp_allocator);raw!="" {
  n,ok:=strconv.parse_int(raw)
  if !ok || n<1 {fmt.eprintln("HEIMDALL_AUTOMATION_MAX_PER_OWNER must be a positive integer");os.exit(2)}
  config.automation_max_per_owner=n
 }

 if raw:=os.get_env_alloc("HEIMDALL_ACTION_SNAPSHOT_LIMITS_JSON",context.temp_allocator);raw!="" {
  if !app.apply_action_snapshot_limits_json(config,raw) {
   fmt.eprintln("HEIMDALL_ACTION_SNAPSHOT_LIMITS_JSON contains invalid snapshot limits")
   os.exit(2)
  }
 }
 if raw:=os.get_env_alloc("HEIMDALL_BUDGETS_JSON",context.temp_allocator);raw!="" {
  if ok,message:=app.validate_budgets_json(raw);!ok {
   fmt.eprintln("HEIMDALL_BUDGETS_JSON", message)
   os.exit(2)
  }
  config.budgets_json=strings.clone(raw)
 }
 if raw:=os.get_env_alloc("HEIMDALL_WEBHOOK_LIMITS_JSON",context.temp_allocator);raw!="" {
  if !app.apply_webhook_limits_json(config,raw) {
   fmt.eprintln("HEIMDALL_WEBHOOK_LIMITS_JSON contains invalid webhook limits")
   os.exit(2)
  }
 }
 if raw:=os.get_env_alloc("HEIMDALL_ACTION_FILTER_LIMITS_JSON",context.temp_allocator);raw!="" {
  if !app.apply_action_filter_limits_json(config,raw) {
   fmt.eprintln("HEIMDALL_ACTION_FILTER_LIMITS_JSON contains invalid filter limits")
   os.exit(2)
  }
 }
}
