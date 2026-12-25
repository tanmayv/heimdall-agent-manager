package app

import webhooks "odin_test:hub/service/webhooks"

import "core:strings"
import contracts "odin_test:contracts"
import "core:encoding/json"
import domain "odin_test:hub/domain"
import actions "odin_test:hub/service/actions"
import bots "odin_test:hub/service/bots"
import "core:strconv"
import "core:net"
import "core:os"
import vault "odin_test:lib/vault"
import auth_service "odin_test:hub/service/auth"
import budgets_service "odin_test:hub/service/budgets"

Hub_Config :: struct {
 action_filter_limits:actions.Filter_Limits,
 action_snapshot_limits:actions.Snapshot_Limits,
 webhook_limits:webhooks.Limits,
	// HEIMDALL_BUDGETS_JSON (budgets Q0 8.3): Hub-level budget values and mode
	// changes, validated at startup (main exits 2 on an unknown name or value).
	budgets_json: string,
 automation_max_per_owner:int,
	// Default on until catalog v1 staging parity is approved.
	legacy_event_notices: Maybe(bool),
	nats_url, nats_creds_file, nats_ca_file: string,
 event_inbox_reconcile_seconds: int, // <=0 defaults to 300 seconds.
	telegram_bot_token:                     string, // secret; never logged
	canonical_telegram: bool,
	telegram_api_base:                      string,
	canonical_whatsapp_owner: string, // exact owner ID for the first shared-chat pilot
	whatsapp_access_token:                  string, // secret; never logged
	whatsapp_app_secret:                    string, // secret; never logged
	whatsapp_verify_token:                  string, // secret; never logged
	whatsapp_phone_number_id:               string,
	whatsapp_business_account_id:           string,
	whatsapp_api_base:                      string,
	bot_timers:                             bots.Bot_Timer_Config,
	// U0 synthetic OAuth probe only. Off by default; never grants vault access.
	mcp_oauth_spike: bool,
	// U1 delegated OAuth: explicit opt-in with stable deployment envelope keys.
	mcp_oauth_key_file: string,
	// OIDC provider settings (docs/auth-oidc.md, "Configuration"). Explicit endpoints, no
	// discovery fetch at startup. Setting oidc_issuer enables OIDC bearer
	// authentication for native clients; see validate_oidc_config.
	oidc_issuer: string, // exact `iss`, trailing slash preserved
	oidc_jwks_url: string,
	oidc_userinfo_url: string,
	oidc_api_audience: string, // bearer `aud` required for native access tokens
	oidc_api_scope: string, // bearer scope required for native access tokens
	// Browser (web client) flow settings, consumed by the session login flow.
	oidc_authorize_url: string,
	oidc_token_url: string,
	oidc_end_session_url: string,
	oidc_web_client_id: string,
	oidc_web_client_secret_file: string, // a path; the secret itself is never in env/argv
	oidc_redirect_uri: string,
	// Browser session lifetime (absolute / idle), hours. <=0 → 168 / 24.
	session_ttl_hours: int,
	// DEVELOPMENT ONLY (HAM_OIDC_ALLOW_INSECURE_LOCALHOST=1 /
	// --oidc-allow-insecure-localhost): accept http:// OIDC endpoints, ui_origin and
	// redirect URI whose host is exactly localhost, 127.0.0.1 or [::1].
	oidc_allow_insecure_localhost: bool,
	session_idle_hours: int,
	// Opt-in: an unlinked OIDC subject may claim the existing user whose name
	// equals its preferred_username. Default false (operator links instead).
	oidc_claim_existing_users: bool,
	// Explicit auto_provision_users from HAM_AUTO_PROVISION_USERS /
	// --auto-provision-users. Unset: true without OIDC, false with OIDC.
	auto_provision_users_setting: Maybe(bool),
	// Unset: any Paddle credential/price enables limits. Explicit false opts out.
	billing_enforce_plan_limits: Maybe(bool),
	paddle_environment: string,
	paddle_api_key: string,
	paddle_client_token: string,
	paddle_webhook_secret: string,
	// GitHub App for delivery (contracts/forge_wire.odin); unset = no GitHub connection.
	github_app_slug, github_client_id, github_client_secret, github_webhook_secret: string,
	github_web_url, github_api_url: string,
	github_private_key: string, // PEM; never printed
	paddle_hobbyist_price_id: string,
	paddle_past_due_grace_seconds: int,
	runtime_max_live_bridges: int,
	runtime_max_live_bridges_per_owner: int,
	runtime_max_active_instances: int,
	runtime_max_active_instances_per_owner: int,
	runtime_terminal_entries_per_bridge: int,
	runtime_terminal_retention_seconds: int,
	bind_host: string,
	port: int,
	database_path: string,
	migrations_dir: string,
	// Reverse-proxy peers whose X-Forwarded-For is trusted when resolving the
	// client IP (rate limits, device-approval audit). No authentication meaning.
	forwarded_for_trusted_cidrs: []string,
	// The same for app hosts, where strangers come in: only what the operator set, without the default.
	app_forwarded_for_trusted_cidrs: []string,
	auto_provision_users: bool,
	// Browser origin the Hub returns as `verification_uri` from device authorize.
	// Empty is deliberately invalid for bridge enrollment: the bridge refuses to
	// guess a UI hostname from the Hub API hostname.
	ui_origin: string,
	// Browser-isolated origin used exclusively for shell previews. Empty disables
	// previews unless preview_legacy_path opts into the same-origin route.
	preview_origin: string,
	// Open the same-origin /api/v1/preview/** route. Default false, with or without
	// preview_origin: a previewed app served from the Hub origin can call every Hub API
	// as the viewer, so it is an explicit, warned opt-in (local dev stacks, old links).
	preview_legacy_path: bool,
	// Hosts of apps, https://*-app.<domain>; "" gives apps no addresses. main fills app_hosts from it.
	app_origin: string,
	app_hosts: domain.App_Hosts,
	// --static-ui-dir / HEIMDALL_STATIC_UI_DIR: the built Web UI (dist/) served on
	// the Hub host for unmatched GET/HEAD requests (transport/http/static_ui.odin).
	// "" (the default) serves none. main resolves it to an absolute path with
	// validate_static_ui_dir and refuses to start on a bad directory.
	static_ui_dir: string,
	device_auth_expires_in: int,
	device_auth_interval: int,
	device_auth_rate_limit: int,
	device_auth_rate_window: int,
	// Background stale-instance reaper cadence (seconds). A dedicated hub thread
	// sweeps agent instances whose bridge stopped heartbeating and flips them to
	// 'unreachable', INDEPENDENT of inbound bridge traffic (self-heals a fully-dead
	// bridge, a lost WS close, or a hub restart with a persisted DB). <=0 falls back
	// to the default; it never blocks startup.
	reaper_interval_seconds: int,
	chain_archive_idle_days: int,
	// Retention modes, "<policy>=off|dry-run|delete[,...]" (--retention /
	// HEIMDALL_RETENTION). A policy not named here stays in dry run, which deletes
	// nothing. An unknown policy or mode fails boot. See docs/retention.md.
	retention_modes: string,
	// Cooldown (seconds) between activity-gated title-nudges for the same
	// conversation (REQ-4,5,6). Default 3600 (1h). <=0 falls back to the engine
	// default DEFAULT_TITLE_NUDGE_COOLDOWN_SECONDS.
	title_nudge_cooldown_seconds: int,
	// Coordinator idle-stop timers (REQ-CIS-1), hub-wide only. X: stop a chain
	// coordinator this long after the last user event while all its chains are
	// Completed. Y: stop it this long after the last user event whatever the
	// chain status. 0 disables the timer. Defaults 3600 / 21600.
	coordinator_idle_completed_seconds: int,
	coordinator_idle_seconds:           int,
	// Silence window (seconds) before a confirmed work lease's holder is
	// nudged, and again before the coordinator gets a lease_stalled notice.
	// 0 disables; default DEFAULT_LEASE_STALL_SECONDS (20 min). A chain may
	// override it with defaults_json.lease_stall_seconds.
	lease_stall_seconds: int,
	// System problems (stuck in review, out of attempts, agent not running,
	// unplaceable) become coordinator recovery tasks (taskv2/recovery.odin).
	// Default on; off with --recovery-tasks false / HEIMDALL_RECOVERY_TASKS=false.
	recovery_tasks: bool,
	// VAPID keypair for Web Push (WP-STORE-2). Both keys are unpadded base64url;
	// the public key is the uncompressed P-256 point served to clients, the
	// private key is the 32-byte scalar used to sign VAPID JWTs. The private key
	// is a SECRET and MUST NEVER be logged. When either is empty, push sending is
	// disabled (the endpoints still work) — see vapid_is_configured.
	vapid_public_key: string,
	vapid_private_key: string,
	// VAPID JWT `sub` claim — a contact URI (mailto:/https:) per RFC 8292.
	vapid_subject: string,
	// Public origin (scheme://host[:port]) of the deployed PWA, used to build the
	// absolute `href` in Web Push payloads that the service worker opens on click
	// (WP-SEND). The Hub serves only /api/v1; the SW/manifest are same-origin here.
	public_app_origin: string,
	// Loopback "host:port" for the private Prometheus /metrics listener
	// (plan 4.2). Empty (the default) disables the listener; in-process
	// counters are still maintained. Must never be the public bind address:
	// /metrics exposes owner ids via heimdall_bridge_info.
	metrics_addr: string,
	// Optional log backend for relayed bridge error events (bridge_logs plan v2
	// §4.2): base URL of a VictoriaLogs/Loki instance; the writer thread POSTs
	// `<url>/insert/loki/api/v1/push`. Empty (the default) disables the push;
	// the SQLite ring and the owner API work regardless.
	log_push_url: string,
	// Remote bridges (C1.2): the Cloudflare Worker that runs each user's cloud
	// bridge (deploy/cloudflare). Empty disables remote bridges. The key is the
	// Worker's HUB_KEY secret; never logged.
	remote_worker_url: string,
	remote_worker_key: string, // secret; never logged
	// C5.4: HEIMDALL_REMOTE_BRIDGES_PAUSED=1 forces the cloud bridge kill switch on;
	// `ham-hub remote-bridges resume` is refused while it is set.
	remote_bridges_paused: bool,
	// The enrol-ticket signing key (C6.1): a P-256 PKCS#8 PEM read from the file named
	// by HEIMDALL_REMOTE_TICKET_KEY_FILE (never the database). Empty: Enable answers
	// not_configured. Malformed: the hub refuses to start. Secret; never logged.
	remote_ticket_key: string,
	// Optional operator Grafana base URL (http/https, e.g. https://grafana.example).
	// When set, the Home Recall widget offers "Open in Grafana" on the
	// "Heimdall / Recall" dashboard (tools/telemetry/hub). Empty hides the link.
	grafana_url: string,
	// DB latency telemetry (docs/reference/db-telemetry.md). Read once at boot
	// from HEIMDALL_DB_TELEMETRY ("" / "basic" = default basic, "off" opts out;
	// "full" is not implemented and is rejected), HEIMDALL_DB_SLOW_MS (default 250, 0
	// disables threshold records) and HEIMDALL_DB_SAMPLE_N (default 1000, 0
	// disables sampling). -1 = unset (use the default).
	db_telemetry: string,
	db_read_pool_size: int, // HEIMDALL_DB_READ_POOL_SIZE, 0 means default
	db_lock: string, // HEIMDALL_DB_LOCK: mutex by default, fair to opt in
	db_slow_ms: int,
	db_sample_n: int,
	// --pairing-hub-origins / HEIMDALL_PAIRING_HUB_ORIGINS (comma-separated): the
	// OTHER hub addresses a new device may have enrolled against and still be
	// approved here (an API alias such as https://hub.example next to the UI's own
	// origin). The approver accepts a pending device's declared pairing origin only
	// if it is its own API origin or one of these. Raw value; main canonicalizes it
	// into pairing_hub_origin_list (parse_pairing_hub_origins) and refuses to start
	// on a malformed entry.
	pairing_hub_origins: string,
	pairing_hub_origin_list: []string,
}

// vapid_is_configured reports whether a usable VAPID keypair is present. Push
// send is gated on this; when false, subscription endpoints still function.
vapid_is_configured :: proc(config: Hub_Config) -> bool {
	return config.vapid_public_key != "" && config.vapid_private_key != ""
}

// set_forwarded_for_trusted_cidrs applies --forwarded-for-trusted-cidr /
// HEIMDALL_FORWARDED_FOR_TRUSTED_CIDR(S): a comma-separated list (whitespace
// trimmed, empty entries skipped) that REPLACES the loopback default. Once set,
// the Hub and app hosts trust the same list (one shared slice, owned by config);
// until then app hosts trust no proxy. A list with no entry fails.
set_forwarded_for_trusted_cidrs :: proc(config: ^Hub_Config, raw: string, source := "--forwarded-for-trusted-cidr") -> (bool, string) {
	parts := strings.split(raw, ",", context.temp_allocator)
	cidrs := make([dynamic]string, 0, len(parts))
	for part in parts {
		entry := strings.trim_space(part)
		if entry != "" do append(&cidrs, strings.clone(entry))
	}
	if len(cidrs) == 0 {
		delete(cidrs)
		return false, strings.concatenate({source, " needs at least one CIDR (comma-separated, e.g. 172.16.0.0/12,10.0.0.0/8)"}, context.temp_allocator)
	}
	// app_forwarded_for_trusted_cidrs is non-nil only after an explicit set, and
	// then shares its owned slice with forwarded_for_trusted_cidrs. Otherwise the
	// Hub list is the default slice, whose single entry is a string literal.
	if config.app_forwarded_for_trusted_cidrs != nil {
		for cidr in config.app_forwarded_for_trusted_cidrs do delete(cidr)
		delete(config.app_forwarded_for_trusted_cidrs)
	} else {
		delete(config.forwarded_for_trusted_cidrs)
	}
	config.forwarded_for_trusted_cidrs = cidrs[:]
	config.app_forwarded_for_trusted_cidrs = cidrs[:]
	return true, ""
}

// Core_Setting pairs a core server flag with its environment variable. Each
// resolves built-in default -> environment (apply_core_env) -> flag (main's
// argument loop), and both sources go through apply_core_setting. Order
// matters: HEIMDALL_LISTEN comes first so HEIMDALL_HOST / HEIMDALL_PORT refine it.
Core_Setting :: struct {
	flag, env: string,
}

CORE_SETTINGS := [?]Core_Setting {
	{"--listen", "HEIMDALL_LISTEN"},
	{"--host", "HEIMDALL_HOST"},
	{"--port", "HEIMDALL_PORT"},
	{"--db", "HEIMDALL_DB"},
	{"--migrations-dir", "HEIMDALL_MIGRATIONS_DIR"},
	{"--ui-origin", "HEIMDALL_UI_ORIGIN"},
	{"--preview-origin", "HEIMDALL_PREVIEW_ORIGIN"},
	{"--preview-legacy-path", "HEIMDALL_PREVIEW_LEGACY_PATH"},
	{"--app-origin", "HEIMDALL_APP_ORIGIN"},
	{"--static-ui-dir", "HEIMDALL_STATIC_UI_DIR"},
}

FORWARDED_FOR_FLAG :: "--forwarded-for-trusted-cidr"
FORWARDED_FOR_ENV :: "HEIMDALL_FORWARDED_FOR_TRUSTED_CIDR"
FORWARDED_FOR_ENV_LIST :: "HEIMDALL_FORWARDED_FOR_TRUSTED_CIDRS"

// is_core_flag reports whether arg is a value-taking flag apply_core_setting handles.
is_core_flag :: proc(arg: string) -> bool {
	if arg == FORWARDED_FOR_FLAG do return true
	for setting in CORE_SETTINGS do if setting.flag == arg do return true
	return false
}

// apply_core_env applies the HEIMDALL_* variables of the core settings. lookup
// returns "" for an unset variable (an empty value counts as unset). Setting
// both forwarded-for variables to different values is refused as ambiguous.
apply_core_env :: proc(config: ^Hub_Config, lookup: proc(name: string) -> string) -> (bool, string) {
	for setting in CORE_SETTINGS {
		value := lookup(setting.env)
		if value == "" do continue
		if ok, message := apply_core_setting(config, setting.flag, value, setting.env); !ok do return false, message
	}
	single, list := lookup(FORWARDED_FOR_ENV), lookup(FORWARDED_FOR_ENV_LIST)
	if single != "" && list != "" && single != list {
		return false, "set only one of " + FORWARDED_FOR_ENV + " and " + FORWARDED_FOR_ENV_LIST
	}
	if list != "" do return set_forwarded_for_trusted_cidrs(config, list, FORWARDED_FOR_ENV_LIST)
	if single != "" do return set_forwarded_for_trusted_cidrs(config, single, FORWARDED_FOR_ENV)
	return true, ""
}

// apply_core_setting validates and stores one core setting. flag names the
// setting; source (the flag or variable actually used) names it in errors.
// Stored strings are cloned, so value may be temporary.
apply_core_setting :: proc(config: ^Hub_Config, flag, value, source: string) -> (bool, string) {
	switch flag {
	case "--listen":
		colon := strings.last_index_byte(value, ':')
		if colon < 0 do return false, strings.concatenate({source, " must be <ipv4>:<port> (e.g. 0.0.0.0:8081)"}, context.temp_allocator)
		port, port_ok, port_message := parse_listen_port(value[colon + 1:], source)
		if !port_ok do return false, port_message
		if ok, message := validate_bind_host(value[:colon], strings.concatenate({source, " host"}, context.temp_allocator)); !ok do return false, message
		config.bind_host = strings.clone(value[:colon])
		config.port = port
	case "--host":
		if ok, message := validate_bind_host(value, source); !ok do return false, message
		config.bind_host = strings.clone(value)
	case "--port":
		port, ok, message := parse_listen_port(value, source)
		if !ok do return false, message
		config.port = port
	case "--db":
		config.database_path = strings.clone(value)
	case "--migrations-dir":
		config.migrations_dir = strings.clone(value)
	case "--ui-origin":
		config.ui_origin = strings.clone(value)
	case "--preview-origin":
		config.preview_origin = strings.clone(value)
	case "--app-origin":
		config.app_origin = strings.clone(value)
	case "--static-ui-dir":
		// Checked once on the final value by validate_static_ui_dir, so a flag
		// can still replace a bad HEIMDALL_STATIC_UI_DIR.
		config.static_ui_dir = strings.clone(value)
	case "--preview-legacy-path":
		parsed, ok := parse_bool_setting(value)
		if !ok do return false, strings.concatenate({source, " must be true or false"}, context.temp_allocator)
		config.preview_legacy_path = parsed
	case FORWARDED_FOR_FLAG:
		return set_forwarded_for_trusted_cidrs(config, value, source)
	case:
		return false, strings.concatenate({"not a core setting: ", flag}, context.temp_allocator)
	}
	return true, ""
}

// validate_bind_host accepts only an IPv4 address literal: the listener binds
// IPv4 and never resolves names, so anything else must fail startup instead of
// silently binding somewhere the operator did not ask for.
validate_bind_host :: proc(host: string, source := "--host") -> (bool, string) {
	if _, ok := net.parse_ip4_address(host); ok do return true, ""
	return false, strings.concatenate({source, " must be an IPv4 address literal such as 127.0.0.1 or 0.0.0.0, got \"", host, "\""}, context.temp_allocator)
}

STATIC_UI_DIR_SOURCE :: "--static-ui-dir / HEIMDALL_STATIC_UI_DIR"

// validate_static_ui_dir resolves the static UI directory to an absolute, clean
// path and checks that it is a directory holding a readable regular index.html
// (not a symlink: the server refuses symlinks below the root). "" stays ""
// (off). The resolved path is allocated with allocator.
validate_static_ui_dir :: proc(dir: string, allocator := context.allocator) -> (resolved: string, ok: bool, message: string) {
	if dir == "" do return "", true, ""
	absolute, abs_err := os.get_absolute_path(dir, context.temp_allocator)
	if abs_err != nil do return "", false, strings.concatenate({STATIC_UI_DIR_SOURCE, ": cannot resolve \"", dir, "\" (missing or unreadable directory?)"}, context.temp_allocator)
	cleaned, clean_err := os.clean_path(absolute, context.temp_allocator)
	if clean_err != nil do return "", false, strings.concatenate({STATIC_UI_DIR_SOURCE, ": cannot resolve \"", dir, "\""}, context.temp_allocator)
	if !os.is_directory(cleaned) do return "", false, strings.concatenate({STATIC_UI_DIR_SOURCE, ": \"", cleaned, "\" is not a directory"}, context.temp_allocator)
	index := strings.concatenate({strings.trim_right(cleaned, "/"), "/index.html"}, context.temp_allocator)
	info, stat_err := os.lstat(index, context.temp_allocator)
	if stat_err != nil || info.type != .Regular {
		return "", false, strings.concatenate({STATIC_UI_DIR_SOURCE, ": \"", cleaned, "\" has no regular index.html (point it at the built Web UI, dist/)"}, context.temp_allocator)
	}
	file, open_err := os.open(index)
	if open_err != nil do return "", false, strings.concatenate({STATIC_UI_DIR_SOURCE, ": \"", index, "\" is not readable"}, context.temp_allocator)
	os.close(file)
	return strings.clone(cleaned, allocator), true, ""
}

@(private = "file")
parse_listen_port :: proc(value, source: string) -> (int, bool, string) {
	parsed, ok := strconv.parse_int(value, 10)
	if !ok || parsed < 1 || parsed > 65535 do return 0, false, strings.concatenate({source, " port must be an integer from 1 through 65535"}, context.temp_allocator)
	return parsed, true, ""
}

// resolve_public_app_origin: public_app_origin has no built-in default; when
// unset, the PWA is the UI origin, so Web Push click links go there.
resolve_public_app_origin :: proc(config: ^Hub_Config) {
	if strings.trim_space(config.public_app_origin) == "" do config.public_app_origin = config.ui_origin
}

default_config :: proc() -> Hub_Config {
	cidrs := make([]string, 1)
	cidrs[0] = "127.0.0.1/32"
	return Hub_Config{
  action_filter_limits=actions.FILTER_DEFAULT_LIMITS,
  action_snapshot_limits=actions.SNAPSHOT_DEFAULT_LIMITS,
 webhook_limits=webhooks.DEFAULT_LIMITS,
 automation_max_per_owner=actions.DEFAULT_MAX_PER_OWNER,
		telegram_api_base = "https://api.telegram.org",
		whatsapp_api_base = "https://graph.facebook.com",
		bot_timers = bots.default_bot_timer_config(),
		paddle_environment = "sandbox",
		paddle_past_due_grace_seconds = 3 * 86400,
		bind_host = "127.0.0.1",
		port = 8081,
		database_path = "./hub.db",
		migrations_dir = "src/hub/repository/sqlite/migrations",
		forwarded_for_trusted_cidrs = cidrs,
		auto_provision_users = true,
		recovery_tasks = true,
		ui_origin = "",
		preview_origin = "",
		preview_legacy_path = false,
		device_auth_expires_in = 300,
		device_auth_interval = 5,
		device_auth_rate_limit = 10,
		device_auth_rate_window = 60,
		reaper_interval_seconds = 20,
		chain_archive_idle_days = contracts.Chain_Archive_Default_Idle_Days,
		title_nudge_cooldown_seconds = 3600,
		coordinator_idle_completed_seconds = DEFAULT_COORDINATOR_IDLE_COMPLETED_SECONDS,
		coordinator_idle_seconds = DEFAULT_COORDINATOR_IDLE_SECONDS,
		lease_stall_seconds = DEFAULT_LEASE_STALL_SECONDS,
		// No deployment-specific defaults: an empty vapid_subject is warned about
		// at startup when push is configured, and an empty public_app_origin
		// falls back to ui_origin (resolve_public_app_origin).
		vapid_subject = "",
		public_app_origin = "",
		metrics_addr = "",
		retention_modes = "",
		log_push_url = "",
		remote_worker_url = "",
		remote_worker_key = "",
		remote_ticket_key = "",
		grafana_url = "",
		db_telemetry = "",
		db_slow_ms = -1,
		db_sample_n = -1,
	}
}

// canonical_pair_hub_origin turns an operator-written origin ("https://Hub.Example/",
// "http://127.0.0.1:8081") into the canonical pairing form "scheme://host:port"
// (lowercase, explicit default port, no trailing slash) and validates it with
// vault.valid_pair_hub_origin. The result is temp-allocated.
canonical_pair_hub_origin :: proc(value: string) -> (string, bool) {
	s := strings.to_lower(strings.trim_space(value), context.temp_allocator)
	if strings.has_suffix(s, "/") do s = s[:len(s) - 1]
	scheme_end := strings.index(s, "://")
	if scheme_end < 0 do return "", false
	scheme := s[:scheme_end]
	if scheme != "https" && scheme != "http" do return "", false
	rest := s[scheme_end + 3:]
	has_port := false
	if strings.has_prefix(rest, "[") {
		close_br := strings.index_byte(rest, ']')
		if close_br < 0 do return "", false
		has_port = close_br + 1 < len(rest) && rest[close_br + 1] == ':'
	} else {
		has_port = strings.index_byte(rest, ':') >= 0
	}
	if !has_port do s = strings.concatenate({s, ":443" if scheme == "https" else ":80"}, context.temp_allocator)
	if !vault.valid_pair_hub_origin(s) do return "", false
	return s, true
}

// parse_pairing_hub_origins validates the comma-separated --pairing-hub-origins
// value into canonical pairing origins (duplicates dropped). Empty is valid (no
// aliases: approvers accept only their own API origin). Any malformed entry fails.
parse_pairing_hub_origins :: proc(raw: string, allocator := context.allocator) -> ([]string, bool, string) {
	out := make([dynamic]string, 0, 4, allocator)
	for part in strings.split(raw, ",", context.temp_allocator) {
		if strings.trim_space(part) == "" do continue
		origin, ok := canonical_pair_hub_origin(part)
		if !ok {
			for o in out do delete(o, allocator)
			delete(out)
			return nil, false, strings.concatenate({"--pairing-hub-origins: not an http(s) origin (scheme://host[:port], no path): ", strings.trim_space(part)}, context.temp_allocator)
		}
		dup := false
		for o in out do if o == origin do dup = true
		if !dup do append(&out, strings.clone(origin, allocator))
	}
	return out[:], true, ""
}

// parse_metrics_addr validates a `host:port` for the metrics listener. Only
// IPv4 literals are accepted (no DNS: this is an operator-supplied loopback
// address). Returns ok=false with a message for anything else.
parse_metrics_addr :: proc(value: string) -> (address: net.IP4_Address, port: int, ok: bool, message: string) {
	colon := strings.last_index_byte(value, ':')
	if colon <= 0 || colon == len(value) - 1 do return {}, 0, false, "--metrics-addr must be host:port (e.g. 127.0.0.1:9464)"
	parsed_port, port_ok := strconv.parse_int(value[colon+1:])
	if !port_ok || parsed_port < 1 || parsed_port > 65535 do return {}, 0, false, "--metrics-addr port must be between 1 and 65535"
	addr, addr_ok := net.parse_ip4_address(value[:colon])
	if !addr_ok do return {}, 0, false, "--metrics-addr host must be an IPv4 address literal"
	return addr, int(parsed_port), true, ""
}

// normalize_preview_origin validates the public preview origin and returns a
// heap-owned canonical value without a trailing slash.
normalize_preview_origin :: proc(preview_origin, ui_origin: string) -> (string, bool, string) {
	if preview_origin == "" do return "", true, ""
	if !strings.has_prefix(strings.to_lower(preview_origin, context.temp_allocator), "https://") {
		return "", false, "--preview-origin must start with https://"
	}
	canonical := preview_origin
	if len(canonical) > len("https://") && strings.has_suffix(canonical, "/") do canonical = canonical[:len(canonical)-1]
	authority := canonical[len("https://"):]
	if authority == "" || strings.contains_any(authority, "/?#@ \t\r\n") {
		return "", false, "--preview-origin must contain only scheme and host[:port] (no path)"
	}
	host := authority
	port := ""
	if strings.has_prefix(authority, "[") {
		close := strings.index_byte(authority, ']')
		if close <= 1 || (close + 1 < len(authority) && authority[close+1] != ':') {
			return "", false, "--preview-origin must contain a valid host[:port]"
		}
		host = authority[1:close]
		if _, ipv6_ok := net.parse_ip6_address(host); !ipv6_ok {
			return "", false, "--preview-origin must contain a valid IPv6 host"
		}
		if close + 1 < len(authority) do port = authority[close+2:]
	} else if colon := strings.last_index_byte(authority, ':'); colon >= 0 {
		if strings.index_byte(authority, ':') != colon {
			return "", false, "--preview-origin IPv6 hosts must use brackets"
		}
		host, port = authority[:colon], authority[colon+1:]
	}
	if host == "" {
		return "", false, "--preview-origin must contain a non-empty host"
	}
	if !strings.has_prefix(authority, "[") && !preview_origin_host_valid(host) {
		return "", false, "--preview-origin must contain a valid hostname or IP address"
	}
	if port != "" {
		port_number, port_ok := strconv.parse_int(port)
		if !port_ok || port_number < 1 || port_number > 65535 {
			return "", false, "--preview-origin port must be between 1 and 65535"
		}
	} else if strings.has_suffix(authority, ":") {
		return "", false, "--preview-origin must contain a valid host[:port]"
	}
	ui_canonical := strings.trim_right(ui_origin, "/")
	if ui_canonical != "" && strings.equal_fold(canonical, ui_canonical) {
		return "", false, "--preview-origin must differ from --ui-origin"
	}
	return strings.clone(canonical), true, ""
}

// parse_app_origin validates --app-origin: https://*<suffix>[:port], where * is the app's label and the suffix
// starts with "-" or "." so that a label is one DNS label. The Hub's own hosts, the preview host and the
// identity provider's hosts must not match it: an app could otherwise be given their name.
parse_app_origin :: proc(config: Hub_Config) -> (hosts: domain.App_Hosts, ok: bool, message: string) {
	if config.app_origin == "" do return {}, true, ""
	PREFIX :: "https://*"
	value := strings.to_lower(config.app_origin, context.temp_allocator)
	value = strings.trim_suffix(value, "/")
	if !strings.has_prefix(value, PREFIX) || strings.count(value, "*") != 1 do return {}, false, "--app-origin must be like https://*-app.example.com"
	suffix, port := value[len(PREFIX):], ""
	if colon := strings.index_byte(suffix, ':'); colon >= 0 {
		port = suffix[colon + 1:]
		suffix = suffix[:colon]
		number, number_ok := strconv.parse_int(port, 10)
		if !number_ok || number < 1 || number > 65535 || len(port) > 5 || port[0] < '1' || port[0] > '9' do return {}, false, "--app-origin port must be between 1 and 65535"
		if number == 443 do port = ""
	}
	sample := strings.concatenate({"abcdefgh", suffix}, context.temp_allocator)
	if suffix == "" || (suffix[0] != '-' && suffix[0] != '.') || strings.count(suffix, ".") < 1 || strings.has_suffix(suffix, ".") || !preview_origin_host_valid(sample) {
		return {}, false, "--app-origin must be like https://*-app.example.com: the label, then - or ., then a host name"
	}
	if config.ui_origin == "" do return {}, false, "--app-origin needs --ui-origin: it is where owners sign in, and what protects the Hub from apps"
	hosts = {suffix = suffix, port = port}
	taken := [?][2]string {
		{"--ui-origin", config.ui_origin}, {"--preview-origin", config.preview_origin}, {"public_app_origin", config.public_app_origin},
		{"oidc_issuer", config.oidc_issuer}, {"oidc_jwks_url", config.oidc_jwks_url}, {"oidc_userinfo_url", config.oidc_userinfo_url},
		{"oidc_authorize_url", config.oidc_authorize_url}, {"oidc_token_url", config.oidc_token_url},
		{"oidc_end_session_url", config.oidc_end_session_url}, {"oidc_redirect_uri", config.oidc_redirect_uri},
	}
	covers :: proc(hosts: domain.App_Hosts, url: string) -> bool {
		_, matches := domain.app_host_match(hosts, domain.app_url_host(url, context.temp_allocator))
		return matches
	}
	for entry in taken do if covers(hosts, entry[1]) {
		return {}, false, strings.concatenate({"--app-origin covers the host of ", entry[0], "; an app could get its name"}, context.temp_allocator)
	}
	for origin in strings.split(config.pairing_hub_origins, ",", context.temp_allocator) do if covers(hosts, origin) {
		return {}, false, "--app-origin covers a host of --pairing-hub-origins; an app could get its name"
	}
	return {strings.clone(suffix), strings.clone(port)}, true, ""
}

// app_origin_notice is the startup line that says whether apps can be opened.
app_origin_notice :: proc(hosts: domain.App_Hosts) -> string {
	if hosts.suffix == "" do return "--app-origin is not set: apps run but cannot be opened (SELF_HOSTING.md 1.6c)"
	return strings.concatenate({"apps are opened at https://<label>", hosts.suffix, ":" if hosts.port != "" else "", hosts.port, "/"}, context.temp_allocator)
}

// preview_legacy_path_notice is the startup line describing how previews are isolated,
// so an operator can see from the log whether previewed apps share the Hub origin.
preview_legacy_path_notice :: proc(preview_origin: string, legacy_path: bool) -> string {
	if preview_origin == "" && !legacy_path {
		return "--preview-origin is not set: previews are disabled (SELF_HOSTING.md 1.6a); --preview-legacy-path true serves them from the Hub origin instead, which is unsafe"
	}
	if preview_origin == "" {
		return "WARNING: --preview-legacy-path true serves previews from the Hub origin (/api/v1/preview/); a previewed app can use the Hub API as its viewer. Set --preview-origin instead"
	}
	if legacy_path {
		return "WARNING: --preview-legacy-path true keeps the same-origin /api/v1/preview/ route open next to --preview-origin; previewed apps reached through it can use the Hub API as their viewer"
	}
	return "previews are isolated on --preview-origin; the same-origin /api/v1/preview/ route is closed"
}

preview_origin_host_valid :: proc(host: string) -> bool {
	if len(host) == 0 || len(host) > 253 do return false
	if _, ok := net.parse_ip4_address(host); ok do return true
	numeric_address := true
	label_start := 0
	for i in 0..<len(host) {
		c := host[i]
		if c == '.' {
			label_len := i - label_start
			if label_len == 0 || label_len > 63 || host[label_start] == '-' || host[i-1] == '-' do return false
			label_start = i + 1
			continue
		}
		if !((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '-') do return false
		if c < '0' || c > '9' do numeric_address = false
	}
	label_len := len(host) - label_start
	return !numeric_address && label_len > 0 && label_len <= 63 && host[label_start] != '-' && host[len(host)-1] != '-'
}

// oidc_configured reports whether OIDC bearer authentication is enabled.
oidc_configured :: proc(config: Hub_Config) -> bool {
	return config.oidc_issuer != ""
}

// validate_oidc_config fails closed on a partial OIDC configuration: an issuer
// without the endpoints and API audience/scope needed to validate bearers, or
// OIDC settings with no issuer. Provider endpoints must be https.
validate_oidc_config :: proc(config: Hub_Config) -> (bool, string) {
	if !oidc_configured(config) {
		others := [?]string{
			config.oidc_jwks_url, config.oidc_userinfo_url, config.oidc_api_audience, config.oidc_api_scope,
			config.oidc_authorize_url, config.oidc_token_url, config.oidc_end_session_url,
			config.oidc_web_client_id, config.oidc_web_client_secret_file, config.oidc_redirect_uri,
		}
		for value in others {
			if value != "" do return false, "OIDC settings are present but oidc_issuer (HAM_OIDC_ISSUER / --oidc-issuer) is not set"
		}
		return true, ""
	}
	Required :: struct { value, name: string, url: bool }
	required := [?]Required{
		{config.oidc_issuer, "oidc_issuer (HAM_OIDC_ISSUER / --oidc-issuer)", true},
		{config.oidc_jwks_url, "oidc_jwks_url (HAM_OIDC_JWKS_URL / --oidc-jwks-url)", true},
		{config.oidc_userinfo_url, "oidc_userinfo_url (HAM_OIDC_USERINFO_URL / --oidc-userinfo-url)", true},
		{config.oidc_api_audience, "oidc_api_audience (HAM_OIDC_API_AUDIENCE / --oidc-api-audience)", false},
		{config.oidc_api_scope, "oidc_api_scope (HAM_OIDC_API_SCOPE / --oidc-api-scope)", false},
	}
	for r in required {
		if strings.trim_space(r.value) == "" do return false, strings.concatenate({r.name, " is required when OIDC is enabled"})
		if strings.trim_space(r.value) != r.value || strings.contains_any(r.value, " \t\r\n") do return false, strings.concatenate({r.name, " must not contain whitespace"})
		if r.url && !oidc_url_allowed(config, r.value) do return false, strings.concatenate({r.name, " must be an https:// URL"})
	}
	optional_urls := [?]Required{
		{config.oidc_authorize_url, "oidc_authorize_url (HAM_OIDC_AUTHORIZE_URL / --oidc-authorize-url)", true},
		{config.oidc_token_url, "oidc_token_url (HAM_OIDC_TOKEN_URL / --oidc-token-url)", true},
		{config.oidc_end_session_url, "oidc_end_session_url (HAM_OIDC_END_SESSION_URL / --oidc-end-session-url)", true},
	}
	for r in optional_urls {
		if r.value != "" && !oidc_url_allowed(config, r.value) do return false, strings.concatenate({r.name, " must be an https:// URL"})
	}
	// Browser login is all-or-nothing: any web-client key requires the rest.
	web_keys := config.oidc_authorize_url != "" || config.oidc_token_url != "" || config.oidc_web_client_id != "" || config.oidc_web_client_secret_file != "" || config.oidc_redirect_uri != ""
	if web_keys {
		if config.oidc_authorize_url == "" || config.oidc_token_url == "" || config.oidc_web_client_id == "" {
			return false, "browser login needs oidc_authorize_url, oidc_token_url and oidc_web_client_id (HAM_OIDC_AUTHORIZE_URL, HAM_OIDC_TOKEN_URL, HAM_OIDC_WEB_CLIENT_ID)"
		}
		ui := strings.trim_space(config.ui_origin)
		if ui == "" do return false, "browser login needs ui_origin (--ui-origin): it is the CSRF origin and the default redirect URI base"
		if !oidc_url_allowed(config, ui) do return false, "ui_origin must be an https:// origin (http on localhost only with HAM_OIDC_ALLOW_INSECURE_LOCALHOST=1)"
		redirect := web_redirect_uri(config)
		if !oidc_url_allowed(config, redirect) {
			return false, "oidc_redirect_uri must be an https:// URL"
		}
	}
	return true, ""
}

// oidc_url_allowed: https always; http only for an exact loopback host and only
// in the explicit development mode (HAM_OIDC_ALLOW_INSECURE_LOCALHOST=1).
oidc_url_allowed :: proc(config: Hub_Config, url: string) -> bool {
	if strings.has_prefix(url, "https://") do return true
	return config.oidc_allow_insecure_localhost && loopback_http_url(url)
}

// require_oidc_config is the server-start check: users can only authenticate
// through OIDC, so the bearer settings AND browser login must be configured.
require_oidc_config :: proc(config: Hub_Config) -> (bool, string) {
	if ok, msg := validate_oidc_config(config); !ok do return false, msg
	if !oidc_configured(config) {
		return false, "OIDC is required: set HAM_OIDC_ISSUER, HAM_OIDC_JWKS_URL, HAM_OIDC_USERINFO_URL, HAM_OIDC_API_AUDIENCE, HAM_OIDC_API_SCOPE and browser login (HAM_OIDC_AUTHORIZE_URL, HAM_OIDC_TOKEN_URL, HAM_OIDC_WEB_CLIENT_ID, --ui-origin). For local development see tools/mock-oidc/README.md."
	}
	if !web_login_configured(config) {
		return false, "browser login is required: set HAM_OIDC_AUTHORIZE_URL, HAM_OIDC_TOKEN_URL, HAM_OIDC_WEB_CLIENT_ID and --ui-origin"
	}
	return true, ""
}

// web_login_configured reports whether the Hub runs the browser OIDC login.
web_login_configured :: proc(config: Hub_Config) -> bool {
	return oidc_configured(config) && config.oidc_authorize_url != "" && config.oidc_token_url != "" && config.oidc_web_client_id != ""
}

// web_redirect_uri is oidc_redirect_uri, defaulting to <ui_origin>/api/v1/auth/callback.
web_redirect_uri :: proc(config: Hub_Config) -> string {
	if config.oidc_redirect_uri != "" do return config.oidc_redirect_uri
	return strings.concatenate({strings.trim_right(strings.trim_space(config.ui_origin), "/"), "/api/v1/auth/callback"}, context.temp_allocator)
}

// effective_auto_provision_users: an explicit setting wins; otherwise unknown
// users are provisioned only when OIDC is not configured.
effective_auto_provision_users :: proc(config: Hub_Config) -> bool {
	if v, set := config.auto_provision_users_setting.?; set do return v
	if oidc_configured(config) do return false
	return config.auto_provision_users
}

// check_legacy_auth_mode refuses a leftover HAM_AUTH_MODE: it no longer selects
// anything, and silently ignoring it could leave a hub without OIDC that the
// operator believes has it.
check_legacy_auth_mode :: proc(value: string, present: bool) -> (bool, string) {
	if !present do return true, ""
	return false, "HAM_AUTH_MODE is no longer supported; remove it. OIDC is enabled by setting HAM_OIDC_ISSUER, HAM_OIDC_JWKS_URL, HAM_OIDC_USERINFO_URL, HAM_OIDC_API_AUDIENCE and HAM_OIDC_API_SCOPE (or the matching --oidc-* flags)"
}

// parse_bool_setting accepts exactly true/false (case-insensitive).
parse_bool_setting :: proc(value: string) -> (bool, bool) {
	normalized := strings.to_lower(strings.trim_space(value), context.temp_allocator)
	if normalized == "true" do return true, true
	if normalized == "false" do return false, true
	return false, false
}

loopback_http_url :: proc(url: string) -> bool {
	return auth_service.loopback_http_url(url)
}

// configured is true only when all five WhatsApp credentials are usable.
// Problems contain names only; never include configured values.
app_whatsapp_config_state :: proc(config: Hub_Config) -> (configured: bool, problem: string) {
	values := [5]string {
		config.whatsapp_access_token,
		config.whatsapp_app_secret,
		config.whatsapp_verify_token,
		config.whatsapp_phone_number_id,
		config.whatsapp_business_account_id,
	}
	names := [5]string {
		"HEIMDALL_WHATSAPP_ACCESS_TOKEN",
		"HEIMDALL_WHATSAPP_APP_SECRET",
		"HEIMDALL_WHATSAPP_VERIFY_TOKEN",
		"HEIMDALL_WHATSAPP_PHONE_NUMBER_ID",
		"HEIMDALL_WHATSAPP_BUSINESS_ACCOUNT_ID",
	}
	missing: [5]string
	count := 0
	for value, i in values {
		if value == "" {missing[count] = names[i]; count += 1}
	}
	if count == 5 do return false, ""
	if count > 0 {
		joined := strings.join(missing[:count], ",", context.temp_allocator)
		return false, strings.concatenate({"bots: whatsapp disabled: missing ", joined})
	}
	for id in ([2]string{config.whatsapp_phone_number_id, config.whatsapp_business_account_id}) {
		for b in transmute([]u8)id {
			if b < '0' || b > '9' do return false, "bots: whatsapp disabled: phone number id and business account id must be digits"
		}
	}
	if len(config.whatsapp_verify_token) < 16 do return false, "bots: whatsapp disabled: verify token must be at least 16 characters"
	return true, ""
}

DEFAULT_COORDINATOR_IDLE_COMPLETED_SECONDS :: 60 * 60
DEFAULT_COORDINATOR_IDLE_SECONDS           :: 6 * 60 * 60
DEFAULT_LEASE_STALL_SECONDS                :: 20 * 60

// parse_idle_seconds parses a coordinator idle-stop setting: a nonnegative
// integer number of seconds, where 0 disables the timer (REQ-CIS-1).
parse_idle_seconds :: proc(value: string) -> (int, bool) {
	parsed, ok := strconv.parse_int(strings.trim_space(value))
	if !ok || parsed < 0 do return 0, false
	return int(parsed), true
}

// One JSON object keeps all filter defaults and their bounds in one place.
// Unknown keys, fractional values and invalid bounds fail before startup.
apply_action_filter_limits_json :: proc(config:^Hub_Config,raw:string)->bool {
 value:json.Value
 if json.unmarshal_string(raw,&value)!=nil do return false
 defer json.destroy_value(value)
 obj,ok:=value.(json.Object)
 if !ok do return false
 l:=actions.filter_limits(config.action_filter_limits)
 for key,item in obj {
  number,valid:=item.(json.Integer)
  if !valid || number<1 || number>1048576 do return false
  n:=int(number)
  switch key {
  case "max_depth": l.max_depth=n
  case "max_checks": l.max_checks=n
  case "max_nodes": l.max_nodes=n
  case "max_children": l.max_children=n
  case "max_values": l.max_values=n
  case "max_value_bytes": l.max_value_bytes=n
  case "max_field_bytes": l.max_field_bytes=n
  case "max_path_segments": l.max_path_segments=n
  case "max_segment_bytes": l.max_segment_bytes=n
  case "max_bytes": l.max_bytes=n
  case: return false
  }
 }
 if !actions.filter_limits_valid(l) do return false
 config.action_filter_limits=l
 return true
}

apply_action_snapshot_limits_json :: proc(config:^Hub_Config,raw:string)->bool {
 value:json.Value
 if json.unmarshal_string(raw,&value)!=nil do return false
 defer json.destroy_value(value)
 obj,ok:=value.(json.Object)
 if !ok do return false
 l:=actions.snapshot_limits(config.action_snapshot_limits)
 for key,item in obj {
  number,valid:=item.(json.Integer)
  if !valid || number<1 || number>1048576 do return false
  switch key {
  case "total_bytes":l.total_bytes=int(number)
  case "value_bytes":l.value_bytes=int(number)
  case "json_bytes":l.json_bytes=int(number)
  case "template_paths":l.template_paths=int(number)
  case:return false
  }
 }
 if !actions.snapshot_limits_valid(l) do return false
 config.action_snapshot_limits=l
 return true
}

apply_webhook_limits_json :: proc(config:^Hub_Config,raw:string)->bool {
 value:json.Value
 if json.unmarshal_string(raw,&value)!=nil do return false
 defer json.destroy_value(value)
 obj,ok:=value.(json.Object)
 if !ok do return false
 l:=webhooks.resolve_limits(config.webhook_limits)
 for key,item in obj {
  number,valid:=item.(json.Integer)
  if !valid || number<1 || number>1048576 do return false
  n:=int(number)
  switch key {
  case "body_bytes": l.body_bytes=n
  case "pre_auth_per_minute": l.pre_auth_per_minute=n
  case "per_webhook_per_minute": l.per_webhook_per_minute=n
  case "failed_auth_per_ip": l.failed_auth_per_ip=n
  case "per_owner": l.per_owner=n
  case: return false
  }
 }
 if !webhooks.limits_valid(l) do return false
 config.webhook_limits=l
 return true
}

// validate_budgets_json checks HEIMDALL_BUDGETS_JSON against the real resource
// catalog without building a Hub, so main can exit 2 before anything starts.
validate_budgets_json :: proc(raw: string) -> (bool, string) {
	c: budgets_service.Catalog
	budgets_service.catalog_init(&c)
	defer budgets_service.catalog_destroy(&c)
	return budgets_service.apply_settings(&c, raw)
}
