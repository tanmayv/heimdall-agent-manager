package contracts

import "core:strings"

// Provider registry: the compiled source of truth for provider IDENTITY and
// TRAITS (names, telemetry symbol, default CLI binary, PTY launch recipe,
// version-output format, config-directory convention, profile fields,
// extension kind, model probe and user-facing hints). The Hub's SQLite
// provider_catalog stays the source of truth for display data, models and
// detection tuning, but never for what a bridge executes: the binary and every
// launch argument come from this compiled registry (Provider_Launch_Recipe),
// and a bridge refuses a catalog whose registered rows disagree with it.
// acp_provider.odin stays the source of truth for the ACP runtime recipe
// (linked by provider id). Every consumer resolves these facts here instead of
// comparing provider names (G7, G9).
//
// Heimdall never installs a provider CLI (G2): install_hint is guidance the user
// follows, never a command Heimdall runs. It carries no version number: the
// minimum version is provider_min_version (from the ACP recipe), appended where
// the hint is shown.

// How `<binary> --version` prints its version.
Provider_Version_Format :: enum u8 {
	Raw,             // not parsed: the output is reported verbatim, never validated
	Leading_Numeric, // "2.1.3 (Claude Code)": the leading digits-and-dots run
	Labelled,        // "<version_label><x.y.z>[.] ...": label, then the first token
	Bare,            // "1.19.6": the whole output is the version
}

// How the bridge discovers a provider's models (provider_model_discovery.odin).
Provider_Model_Probe :: enum u8 { None, Claude_Control, Codex_App_Server, Pi_Rpc, Copilot_Rpc, Agy_Models, ACP }

// How the bridge double-checks an ACP prompt turn that ended normally
// (acp_turn_outcome.odin). Antigravity reports an upstream API failure (quota,
// rate limit, account verification) as a chat message and stopReason end_turn;
// its own session log ends that turn with an error step, which the bridge
// reads to fail the runtime with a classified provider fault. Copilot CLI does
// the same ("Error: ..." chunk, end_turn) and records a session.error event in
// <COPILOT_HOME>/session-state/<sessionId>/events.jsonl.
Provider_Turn_Outcome :: enum u8 { None, Antigravity_Session_Log, Copilot_Session_Events }

// Which Heimdall extension mechanism a provider supports (None: not installable).
Provider_Extension_Kind :: enum u8 { None, Claude_Plugin, Codex_Plugin, Antigravity_Plugin }

// Which provider-profile field holds the provider's config directory.
Provider_Config_Field :: enum u8 { None, Config_Dir, Home_Path }

// A private config home for profiles other than the provider's default one
// (Antigravity; t3code antigravityAuthSupport.ts). Without it every profile
// shares the bridge user's config directory, and so one sign-in and one quota.
// A profile that sets no directory (field or env row) gets the generated
// ~/.heimdall-<provider>-<profile id>; the default profile keeps the bridge's.
Provider_Private_Home :: struct {
	generated:     bool,
	// Paths relative to the config directory linked from the bridge's own one
	// (global skills, rules and MCP servers), never credentials.
	shared:        []string,
	// Set in the env of a launch that uses a private home.
	env:           [][2]string,
	// Set only when the bridge environment has no value, for profiles signing
	// in with one of sign_in_auth_methods ("" is the CLI's default sign-in).
	sign_in_env:          [][2]string,
	sign_in_auth_methods: []string,
}

// A provider-specific profile config field exported to the CLI as `env`.
// label and help are the UI's field name and hint (sent with the Hub's
// provider status rows as profile_fields).
Provider_Profile_Env_Field :: struct {
	field, env:  string,
	secret:      bool,
	label, help: string,
}

// Provider_Launch_Recipe is everything a PTY launch adds around the binary:
// the compiled argv template, the starter prompt and where the bootstrap file
// and skills go, plus the argv the extension detector runs. The Hub catalog
// carries the same fields for older bridges; a bridge launches from these.
Provider_Launch_Recipe :: struct {
	base_args, yolo_args, ask_args, prompt_args: []string,
	model_flag, prompt_delivery, starter_prompt: string,
	bootstrap_file, skill_dir:                   string,
	extension_detect_argv:                       []string,
	// Startup prompts the bridge answers by itself (Enter, after the parallel
	// pre-key, when the pattern shows during the startup probe). Compiled, so
	// the Hub catalog cannot make a bridge send keystrokes to an agent.
	auto_enter_patterns, auto_enter_pre_keys:    []string,
}

// PROVIDER_GENERIC_LAUNCH is the recipe of a provider the registry does not
// know. It only runs with a binary the user sealed into a provider profile,
// whose own sealed launch args follow the model flag.
PROVIDER_GENERIC_LAUNCH :: Provider_Launch_Recipe{
	model_flag = "--model", prompt_delivery = "flag-injection",
	starter_prompt = "First, run: {ctl_bin} agent start-success. Then read AGENTS.md for context.",
	bootstrap_file = "AGENTS.md", skill_dir = ".agents/skills",
}

Provider_Descriptor :: struct {
	provider, display_name: string,
	aliases:                []string, // accepted alternative ids, e.g. "claude-code"
	program_names:          []string, // lowercase process basenames for telemetry
	log_sym:                Bridge_Log_Sym,
	binary:                 string, // default CLI command (bare name, resolved on PATH)
	launch:                 Provider_Launch_Recipe,
	version_format:         Provider_Version_Format,
	version_label:          string, // Labelled only: text before the version
	// Config directory: the profile field that sets it, the env var the CLI
	// reads, its home-relative default, and env vars derived from it as
	// {env, subdirectory} (Kiro keeps credentials under XDG_DATA_HOME=<dir>/data).
	config_field:           Provider_Config_Field,
	config_dir_env:         string,
	config_dir_default:     string,
	config_dir_derived_env: [][2]string,
	// The provider's primary config file (or directory) relative to its config
	// directory; `ham-ctl setup` checks it for a read-only managed symlink
	// (Nix/home-manager) that needs an overlay instead of an in-place edit.
	config_file:            string,
	// Session history directory relative to the config directory, scanned by
	// bridge session-project discovery ("" when not scanned).
	history_dir:            string,
	profile_env_fields:     []Provider_Profile_Env_Field,
	profile_auth_methods:   []string,
	profile_launch_args:    bool,
	profile_custom_models:  bool,
	// Profiles may set a shadow home: a private overlay of the Home_Path config
	// dir with its own authentication and state (Codex, t3code CodexHomeLayout).
	profile_shadow_home:    bool,
	private_home:           Provider_Private_Home,
	// The harness is not known to load its bootstrap file (CLAUDE.md /
	// AGENTS.md) by itself, so the startup prompt keeps an explicit read step.
	keeps_bootstrap_read:   bool,
	extension:              Provider_Extension_Kind,
	extension_dir:          string, // variant directory under the extensions bundle
	extension_marketplace:  string,
	model_probe:            Provider_Model_Probe,
	turn_outcome:           Provider_Turn_Outcome,
	// ACP usage reports context occupancy only: its prompt and cost usage
	// is not counted as consumption (Antigravity counts cached reads outside
	// inputTokens, so its numbers do not fit the generic ACP mapping).
	usage_context_only:     bool,
	// ACP PromptResponse usage reports inputTokens WITHOUT the cache reads
	// and writes (Anthropic semantics: claude-agent-acp 0.108.0
	// session-usage.js tallyTotal sums all four counters), so
	// cachedReadTokens/cachedWriteTokens are added to it, not carved out of
	// it. Unset: the ACP schema reading, inputTokens includes the cache.
	usage_input_excludes_cache: bool,
	// ACP usage_update `_meta` key naming the concrete model the usage
	// belongs to (claude-agent-acp 0.108.0 dist/v2/reports.js sendUsage:
	// update._meta["_claude/model"]). It prices the session's consumption
	// when no model is selected or the selection is an unpriced alias
	// (acp_driver_acp_usage_model). Unset: no such key.
	usage_meta_model_key:   string,
	// ACP PromptResponse `_meta.quota.model_usage` lists, per model, what the
	// whole turn spent: the main loop plus subagents, compaction and side
	// calls such as title generation (claude-agent-acp 0.108.0
	// session-usage.js quotaMeta, v2/outcome.js ResultUsage), while
	// `usage` / `_meta.quota.token_count` cover the main loop only. The rows'
	// excess over the main loop counts as sidechain consumption
	// (acp_driver_acp_side_usage). Unset: no such rows are read.
	usage_quota_model_usage: bool,
	install_hint:           string,
	auth_guidance:          string,
	// PTY delivery key data over the defaults (pty_delivery.odin, CONTRACT-17).
	pty_delivery:           Pty_Delivery_Spec,
	// Closing the PTY must end the CLI's execution, not detach from a shared
	// daemon: PTY launches append --no-daemon when `<binary> --help` lists it
	// (provider_codex_daemon.odin probes the resolved executable).
	pty_no_daemon:          bool,
	// Provider-specific auth/quota detection, tried before the generic
	// DEFAULT_PTY_FAULT_RULES / DEFAULT_ACP_FAULT_RULES (provider_fault.odin).
	// Patterns are grounded in real CLI output (probe task_18ef08fe06d561b4,
	// 2026-12-07) or the catalog's existing startup blocked_patterns.
	fault_rules:            Provider_Fault_Rules,
	// Non-secret first-run config written into a sandbox box's tmpfs HOME before
	// the CLI starts (docs/specs/sandboxed-agents.md §5.2, S1 check 4). Empty:
	// nothing is seeded.
	sandbox_seed:           Provider_Sandbox_Seed,
	// How a sandboxed CLI reaches its model API through the bridge's injecting
	// endpoint (docs/specs/sandboxed-agents.md §5.6). Empty upstream: the
	// provider cannot run sandboxed (the launch is refused).
	sandbox_model:          Provider_Sandbox_Model,
}

// Provider_Sandbox_Model is data, so the bridge never branches on a provider
// name. The box gets base_url_env pointing at its loopback model endpoint and a
// NON-SECRET placeholder credential; the bridge strips every box credential
// header and injects the real one from the host launch environment.
Provider_Sandbox_Model :: struct {
	upstream:          string,   // fixed TLS upstream, e.g. "https://api.anthropic.com"
	base_url_env:      string,   // box env naming the endpoint
	paths:             []string, // exact request paths forwarded (query allowed)
	strip_headers:     []string, // credential headers removed from every box request
	// Formal path: an API key from the host env api_key_env, injected as
	// api_key_header. The box holds box_api_key_env=SANDBOX_MODEL_PLACEHOLDER.
	api_key_env:       string,
	api_key_header:    string,
	box_api_key_env:   string,
	// User-approved, behind [bridge].sandbox_model_oauth (default on): the
	// host's OAuth token replaces the box's placeholder of oauth_env as
	// "Authorization: Bearer <token>". Taken from oauth_env in the host launch
	// env, else from the provider's existing host login (host_login).
	oauth_env:         string,
	oauth_placeholder: string,
	host_login:        Provider_Sandbox_Host_Login,
	// Fixed NAME=value env every box gets, e.g. switches that stop the CLI's own
	// background traffic (telemetry, update checks): in a box each such connection
	// would raise a boundary_access card and use up the ask limits (§5.12).
	box_env:           []string,
}

// Provider_Sandbox_Host_Login says where the provider CLI keeps its own login
// on the host, so a sandbox can use it with no extra setup. The bridge only
// READS it (fresh near expiry) and never refreshes or writes it: the host CLI
// owns the refresh. Empty token_path: the provider has no usable host login.
Provider_Sandbox_Host_Login :: struct {
	// The CLI's config dir: config_dir_env from the launch env (a provider
	// profile), else $HOME/config_dir_default.
	config_dir_env:      string,
	config_dir_default:  string,
	// macOS: a generic-password Keychain item (account = $USER). When
	// config_dir_env is set, the service gets "-" + the first
	// keychain_dir_hash_len hex chars of sha256(config dir).
	keychain_service:      string,
	keychain_dir_hash_len: int,
	// Elsewhere (or no Keychain item): a JSON file in the config dir.
	file:                string,
	// JSON object paths of the access token and its expiry (epoch ms).
	token_path:          []string,
	expiry_path:         []string,
}

// SANDBOX_MODEL_PLACEHOLDER is what a box holds instead of a credential.
SANDBOX_MODEL_PLACEHOLDER :: "heimdall-sandbox-placeholder-not-a-secret"

Provider_Sandbox_Seed :: struct {
	path:    string, // HOME-relative file, e.g. ".claude.json" (sandbox_seed_path_valid)
	content: string, // never a credential: the model endpoint injects auth
	// Absolute box path of the CLI's highest-precedence (managed) JSON settings
	// file. A project's tool profile `provider.settings` is mounted there
	// READ-ONLY, so the agent cannot loosen it (spec §5.11). "": the provider
	// takes no settings (a profile that sets them refuses the launch).
	managed_settings: string,
}

// sandbox_managed_settings_path_valid: an absolute path of plain segments
// (letters, digits, '.', '_', '-'), no '..', and nothing podman's -v syntax
// would split on (':' or ',').
sandbox_managed_settings_path_valid :: proc(path: string) -> bool {
	if len(path) < 2 || len(path) > 128 || path[0] != '/' do return false
	return sandbox_seed_path_valid(path[1:])
}

// sandbox_seed_path_valid: a plain HOME-relative file path (no leading '/', no
// '..' segment, no shell or control characters), so the in-box start script can
// write "$HOME/$path" safely.
sandbox_seed_path_valid :: proc(path: string) -> bool {
	if path == "" || len(path) > 128 || path[0] == '/' do return false
	for c in path do if !((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '.' || c == '_' || c == '-' || c == '/') do return false
	start := 0
	for i := 0; i <= len(path); i += 1 {
		if i == len(path) || path[i] == '/' {
			seg := path[start:i]
			if seg == "" || seg == "." || seg == ".." do return false
			start = i + 1
		}
	}
	return true
}

// Claude Code's non-secret seed (S1 check 4): without it the interactive CLI
// blocks on onboarding or exits trying to reach api.anthropic.com directly.
CLAUDE_SANDBOX_SEED :: `{"hasCompletedOnboarding":true,"theme":"dark","bypassPermissionsModeAccepted":true,"projects":{"/agent/run":{"hasTrustDialogAccepted":true},"/work":{"hasTrustDialogAccepted":true}}}`

// Persistent backing storage (as in acp_provider.odin): descriptors returned by
// lookup keep pointing at these immutable nested arrays.
@(private)
provider_descriptor_table := [?]Provider_Descriptor{
	{
		provider = "claude", display_name = "Claude Code",
		aliases = {"claude-code"},
		program_names = {"claude", "claude-code", "claude-agent-acp"},
		log_sym = .claude, binary = "claude",
		launch = {
			yolo_args = {"--dangerously-skip-permissions"}, ask_args = {"--permission-mode", "default"},
			model_flag = "--model", prompt_delivery = "flag-injection",
			starter_prompt = "First, run: {ctl_bin} agent start-success. Then read your bootstrap file (CLAUDE.md) for context, identity, and what you can do.",
			bootstrap_file = "CLAUDE.md", skill_dir = ".claude/skills",
			extension_detect_argv = {"plugin", "list", "--json"},
			auto_enter_patterns = {"Choose the text style that looks best with your terminal", "Yes, I trust this folder", "Bypass Permissions mode"},
			auto_enter_pre_keys = {"Up", "Up", "Down"},
		},
		version_format = .Leading_Numeric,
		config_field = .Config_Dir, config_dir_env = "CLAUDE_CONFIG_DIR", config_dir_default = ".claude",
		config_file = "settings.json", history_dir = "projects",
		profile_launch_args = true, profile_custom_models = true,
		extension = .Claude_Plugin, extension_dir = "claude-code", extension_marketplace = "heimdall",
		// Managed settings outrank user and project settings and cannot be
		// overridden from inside the box (Claude Code settings precedence).
		sandbox_seed = {path = ".claude.json", content = CLAUDE_SANDBOX_SEED, managed_settings = "/etc/claude-code/managed-settings.json"},
		sandbox_model = {
			upstream = "https://api.anthropic.com", base_url_env = "ANTHROPIC_BASE_URL",
			// S1 check 1: every call the CLI made was POST /v1/messages.
			paths = {"/v1/messages", "/v1/messages/count_tokens"},
			strip_headers = {"authorization", "x-api-key"},
			api_key_env = "ANTHROPIC_API_KEY", api_key_header = "x-api-key", box_api_key_env = "ANTHROPIC_AUTH_TOKEN",
			oauth_env = "CLAUDE_CODE_OAUTH_TOKEN", oauth_placeholder = "sk-ant-oat01-PLACEHOLDER-not-a-secret",
			// No telemetry, error reporting, update checks or other non-model
			// calls to api.anthropic.com: the box reaches the model only here.
			box_env = {"CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1"},
			// Claude Code 2.1.x: Keychain "Claude Code-credentials" (per config
			// dir: "-<sha256[:8]>"), else <config dir>/.credentials.json.
			host_login = {
				config_dir_env = "CLAUDE_CONFIG_DIR", config_dir_default = ".claude",
				keychain_service = "Claude Code-credentials", keychain_dir_hash_len = 8,
				file = ".credentials.json",
				token_path = {"claudeAiOauth", "accessToken"}, expiry_path = {"claudeAiOauth", "expiresAt"},
			},
		},
		model_probe = .Claude_Control,
		usage_input_excludes_cache = true,
		usage_meta_model_key = "_claude/model",
		usage_quota_model_usage = true,
		install_hint = "install Claude Code",
		auth_guidance = "Run claude /login on the bridge host using the selected provider profile, then restart this instance.",
		fault_rules = {
			pty_rules = {
				// Catalog blocked_patterns (058/086) plus the API-401 hint.
				{kind = .Auth_Required, scope = .Profile, phase = .Both, reason_code = "claude_auth_required",
				 patterns = {"Select login method:", "Not logged in. Run claude auth login to authenticate.", "Please run /login"}},
				// Observed (claude 2.1.337, TUI and -p): "You've hit your weekly
				// limit · resets 10:30pm (Asia/Kolkata)", footer "Usage limit
				// reached · ...". The TUI stays alive, so Runtime matters.
				{kind = .Quota_Exhausted, scope = .Profile, phase = .Both, reason_code = "claude_usage_limit",
				 default_cooldown_ms = PROVIDER_FAULT_QUOTA_COOLDOWN_MS,
				 patterns = {
					"You've hit your weekly limit", "You've hit your session limit", "You've hit your usage limit",
					"You've hit your limit", "Usage limit reached", "Credit balance is too low",
				 }},
			},
			acp_rules = {
				// Observed: session/prompt -> -32603 "Internal error: You've hit
				// your weekly limit · ..." with data.errorKind = "rate_limit".
				// The weekly/session cap is a quota, not a short throttle.
				{kind = .Quota_Exhausted, scope = .Profile, reason_code = "claude_usage_limit",
				 default_cooldown_ms = PROVIDER_FAULT_QUOTA_COOLDOWN_MS,
				 error_types = {"rate_limit"}, message_substrings = {"You've hit your", "Usage limit reached"}},
				// -p --output-format json: api_error "usage_limit_reached" (429).
				{kind = .Quota_Exhausted, scope = .Profile, reason_code = "claude_usage_limit",
				 default_cooldown_ms = PROVIDER_FAULT_QUOTA_COOLDOWN_MS,
				 error_types = {"usage_limit_reached"}},
				// claude-agent-acp 0.108.0 data.errorKind values its own
				// providerFailureCategory (session-failure-extension.js:392)
				// files as quota_exhausted: the account cannot run turns until
				// billing is fixed or the hold is lifted, so fail over.
				{kind = .Quota_Exhausted, scope = .Profile, reason_code = "claude_billing_error",
				 default_cooldown_ms = PROVIDER_FAULT_QUOTA_COOLDOWN_MS,
				 error_types = {"billing_error"}},
				{kind = .Quota_Exhausted, scope = .Profile, reason_code = "claude_account_on_hold",
				 default_cooldown_ms = PROVIDER_FAULT_QUOTA_COOLDOWN_MS,
				 error_types = {"account_on_hold"}},
			},
		},
	},
	{
		provider = "codex", display_name = "Codex",
		program_names = {"codex"},
		log_sym = .codex, binary = "codex",
		launch = {
			yolo_args = {"--ask-for-approval", "never", "--sandbox", "danger-full-access"},
			model_flag = "-m", prompt_delivery = "flag-injection",
			starter_prompt = "First, run: {ctl_bin} agent start-success. Then read AGENTS.md for context.",
			bootstrap_file = "AGENTS.md", skill_dir = ".codex/skills",
			extension_detect_argv = {"plugin", "list", "--marketplace", "heimdall-codex", "--json"},
			auto_enter_patterns = {"Do you trust the contents of this directory?", "Allow for this session", "1. Trust and continue"},
			auto_enter_pre_keys = {"", "", ""},
		},
		version_format = .Labelled, version_label = "codex-cli ",
		config_field = .Home_Path, config_dir_env = "CODEX_HOME", config_dir_default = ".codex",
		config_file = "config.toml", history_dir = "sessions",
		profile_launch_args = true, profile_custom_models = true,
		extension = .Codex_Plugin, extension_dir = "codex", extension_marketplace = "heimdall-codex",
		profile_shadow_home = true,
		model_probe = .Codex_App_Server,
		// Codex's composer takes a typed body only as a bracketed paste.
		pty_delivery = {paste_mode = "bracketed"},
		pty_no_daemon = true,
		install_hint = "install Codex CLI",
		auth_guidance = "Run codex login on the bridge host using the selected provider profile and its CODEX_HOME, then restart this instance.",
		fault_rules = {
			pty_rules = {
				// Observed (codex-cli 0.174.0, TUI and exec): "■ You’ve hit your
				// usage limit. Visit ... or try again at Dec 10th, 2026 1:27 PM."
				// (U+2019, folded by normalization). The TUI stays alive. The
				// cooldown runs until that local time when it is printed.
				{kind = .Quota_Exhausted, scope = .Profile, phase = .Both, reason_code = "codex_usage_limit",
				 default_cooldown_ms = PROVIDER_FAULT_QUOTA_COOLDOWN_MS,
				 patterns = {"You've hit your usage limit"}},
				// The ChatGPT login screen of a logged-out CODEX_HOME.
				{kind = .Auth_Required, scope = .Profile, phase = .Startup, reason_code = "codex_auth_required",
				 patterns = {"Sign in with ChatGPT"}},
			},
			acp_rules = {
				// Observed (app-server): an "error" notification and the failed
				// turn/completed carry codexErrorInfo = "usageLimitExceeded".
				{kind = .Quota_Exhausted, scope = .Profile, reason_code = "codex_usage_limit",
				 default_cooldown_ms = PROVIDER_FAULT_QUOTA_COOLDOWN_MS,
				 error_types = {"usageLimitExceeded"}},
				{kind = .Auth_Required, scope = .Profile, reason_code = "codex_auth_required",
				 error_types = {"unauthorized"}},
			},
		},
	},
	{
		provider = "copilot", display_name = "GitHub Copilot",
		program_names = {"copilot", "github-copilot", "gh"},
		log_sym = .copilot, binary = "copilot",
		launch = {
			yolo_args = {"--yolo"}, model_flag = "--model", prompt_args = {"-i"}, prompt_delivery = "flag-injection",
			starter_prompt = "First, run: {ctl_bin} agent start-success. Then read AGENTS.md for context.",
			bootstrap_file = "AGENTS.md", skill_dir = ".agents/skills",
			auto_enter_patterns = {"Do you trust the files in this folder?"}, auto_enter_pre_keys = {""},
		},
		version_format = .Labelled, version_label = "GitHub Copilot CLI ",
		config_field = .Config_Dir, config_dir_env = "COPILOT_HOME", config_dir_default = ".copilot",
		profile_launch_args = true, profile_custom_models = true,
		model_probe = .Copilot_Rpc,
		install_hint = "install GitHub Copilot CLI (npm package @github/copilot)",
		auth_guidance = "Run copilot login on the bridge host using the selected provider profile and its COPILOT_HOME, or configure the profile's sensitive COPILOT_GITHUB_TOKEN or COPILOT_PROVIDER_* environment rows, then restart this instance.",
		// Observed (copilot 1.0.91 on dawnstar, 2026-12-08, loopback model
		// endpoint): a failed model call ends the ACP turn with end_turn and an
		// "Error: <message>" chunk; the session's events.jsonl records
		// session.error {errorType, errorCode, message, statusCode}, which the
		// bridge's reader (turn_outcome) turns into error_type = errorCode,
		// else errorType. Codes and messages are the runtime's own
		// (prebuilds/linux-x64/runtime.node and
		// schemas/session-events.schema.json): quota codes quota_exceeded,
		// additional_spend_limit_reached (session_quota_exceeded is a
		// per-session spending cap a new session clears, so it is not a
		// profile fault); rate-limit codes user_weekly_rate_limited,
		// user_global_rate_limited, user_model_rate_limited,
		// integration_rate_limited, rate_limited. AI credits and the weekly
		// and global limits belong to the GitHub account (Profile); a
		// per-model or generic throttle cools only the entry.
		turn_outcome = .Copilot_Session_Events,
		fault_rules = {
			pty_rules = {
				{kind = .Auth_Required, scope = .Profile, phase = .Both, reason_code = "copilot_auth_required",
				 patterns = {"Authorization error. Your credentials may be expired or invalid.", "Run /login to sign in"}},
				// The runtime's own messages for the quota and rate-limit codes
				// (and the TUI's auto-mode prompt for an eligible rate limit),
				// specific enough not to match an agent that mentions a limit.
				{kind = .Quota_Exhausted, scope = .Profile, phase = .Both, reason_code = "copilot_quota_exhausted",
				 default_cooldown_ms = PROVIDER_FAULT_QUOTA_COOLDOWN_MS,
				 patterns = {
					"You've run out of your included AI credits", "You've run out of your AI credits",
					"You've reached your additional usage limit for your plan",
				 }},
				{kind = .Rate_Limited, scope = .Profile, phase = .Both, reason_code = "copilot_rate_limited",
				 default_cooldown_ms = PROVIDER_FAULT_QUOTA_COOLDOWN_MS,
				 patterns = {"You've reached your weekly rate limit"}},
				{kind = .Rate_Limited, scope = .Profile, phase = .Both, reason_code = "copilot_rate_limited",
				 default_cooldown_ms = PROVIDER_FAULT_RATE_COOLDOWN_MS,
				 patterns = {"You've hit your rate limit"}},
				{kind = .Rate_Limited, scope = .Entry, phase = .Both, reason_code = "copilot_rate_limited",
				 default_cooldown_ms = PROVIDER_FAULT_RATE_COOLDOWN_MS,
				 patterns = {
					"You've hit the rate limit for this model", "You've hit your session rate limit",
					"You've been rate limited on the current model",
				 }},
			},
			acp_rules = {
				{kind = .Quota_Exhausted, scope = .Profile, reason_code = "copilot_quota_exhausted",
				 default_cooldown_ms = PROVIDER_FAULT_QUOTA_COOLDOWN_MS,
				 error_types = {"quota_exceeded", "additional_spend_limit_reached", "quota"}},
				// A weekly limit lasts for days: wait like a quota, not a throttle.
				{kind = .Rate_Limited, scope = .Profile, reason_code = "copilot_rate_limited",
				 default_cooldown_ms = PROVIDER_FAULT_QUOTA_COOLDOWN_MS,
				 error_types = {"user_weekly_rate_limited"}},
				{kind = .Rate_Limited, scope = .Profile, reason_code = "copilot_rate_limited",
				 default_cooldown_ms = PROVIDER_FAULT_RATE_COOLDOWN_MS,
				 error_types = {"user_global_rate_limited"}},
				{kind = .Rate_Limited, scope = .Entry, reason_code = "copilot_rate_limited",
				 default_cooldown_ms = PROVIDER_FAULT_RATE_COOLDOWN_MS,
				 error_types = {"user_model_rate_limited", "integration_rate_limited", "rate_limited", "rate_limit"}},
			},
		},
	},
	{
		provider = "antigravity", display_name = "Antigravity",
		program_names = {"antigravity", "agy"},
		log_sym = .antigravity, binary = "agy",
		launch = {
			yolo_args = {"--dangerously-skip-permissions"}, model_flag = "--model", prompt_args = {"--prompt-interactive"},
			prompt_delivery = "flag-injection",
			starter_prompt = "First, run: {ctl_bin} agent start-success. Then read AGENTS.md for context.",
			bootstrap_file = "AGENTS.md", skill_dir = ".agents/skills",
			extension_detect_argv = {"plugin", "list", "--json"},
			auto_enter_patterns = {"Do you trust the contents of this project?"}, auto_enter_pre_keys = {""},
		},
		// `agy --version` prints only the version ("1.2.16\n", verified on
		// agy 1.2.16; the ACP docs show the same command for agy >= 1.5.0).
		version_format = .Bare,
		// A profile's home_path sets GEMINI_HOME (agy 1.5.25 reads it, not
		// GEMINI_CONFIG_DIR); extension detection and the session-log reader
		// read it from the launch env.
		config_field = .Home_Path, config_dir_env = "GEMINI_HOME", config_dir_default = ".gemini",
		// Each non-default profile gets its own sign-in, conversations and
		// hooks (REQ-AGYQ-6). agy keeps Google sign-ins in one OS keyring entry
		// for every GEMINI_HOME unless it believes it runs over SSH, so a
		// Google sign-in also gets file token storage and SSH_CONNECTION
		// (t3code antigravityAuthSupport.ts antigravityEnvironment).
		private_home = {
			generated = true,
			shared = {"config/skills", "antigravity-cli/skills", "AGENTS.md", "GEMINI.md", "config/skills.json", "config/mcp_config.json"},
			env = {{"AGY_ACP_FORCE_FILE_STORAGE", "1"}},
			sign_in_env = {{"SSH_CONNECTION", "127.0.0.1 0 127.0.0.1 0"}},
			sign_in_auth_methods = {"", "oauth-personal"},
		},
		config_file = "hooks.json",
		// Its loading of AGENTS.md could not be confirmed.
		keeps_bootstrap_read = true,
		profile_env_fields = {
			{field = "api_key", env = "GEMINI_API_KEY", secret = true, label = "API key", help = "Stored as a secret on this bridge."},
			{field = "gcp_project", env = "GOOGLE_CLOUD_PROJECT", label = "Google Cloud project", help = "Used with agent-platform authentication."},
			{field = "gcp_location", env = "GOOGLE_CLOUD_LOCATION", label = "Google Cloud location", help = "Used with agent-platform authentication."},
		},
		profile_auth_methods = {"oauth-personal", "oauth-business", "gemini-api-key", "agent-platform"},
		extension = .Antigravity_Plugin, extension_dir = "antigravity",
		model_probe = .Agy_Models,
		turn_outcome = .Antigravity_Session_Log,
		usage_context_only = true,
		install_hint = "install antigravity-cli (agy); extension: agy plugin install <repo>/extensions/antigravity",
		auth_guidance = "Sign in once with an interactive agy session, or run agy acp --login on the bridge host using the selected provider profile and its GEMINI_HOME (works over SSH; Google OAuth token at <GEMINI_HOME>/antigravity-cli/antigravity-oauth-token, ~/.gemini for the default profile), or set the profile's API key (gemini-api-key) or Google Cloud project and location (agent-platform), then restart this instance.",
		// Observed (agy 1.5.25, 2026-12-08): an exhausted Google account ends
		// the turn with end_turn, the chat line "Individual quota reached ...
		// Resets in 123h22m46s." and an error step whose text is
		// "RESOURCE_EXHAUSTED (code 429): Individual quota reached ..." with
		// ErrorInfo reason QUOTA_EXHAUSTED. The bridge's session-log reader
		// (turn_outcome) turns that step into error_type QUOTA_EXHAUSTED,
		// RESOURCE_EXHAUSTED (a plain 429 throttle) or VALIDATION_REQUIRED (403
		// account verification), matched here. Gemini-backed quota is per model,
		// so quota and rate faults are entry-scoped (failover tries another agy
		// model before another provider).
		fault_rules = {
			pty_rules = {
				// Specific to agy's own error rendering, so an agent that merely
				// mentions a rate limit does not match mid-session.
				{kind = .Quota_Exhausted, scope = .Entry, phase = .Both, reason_code = "antigravity_quota_exhausted",
				 default_cooldown_ms = PROVIDER_FAULT_QUOTA_COOLDOWN_MS,
				 patterns = {"QUOTA_EXHAUSTED", "Individual quota reached"}},
				{kind = .Rate_Limited, scope = .Entry, phase = .Both, reason_code = "antigravity_rate_limited",
				 default_cooldown_ms = PROVIDER_FAULT_RATE_COOLDOWN_MS,
				 patterns = {"RESOURCE_EXHAUSTED (code 429)", "Error 429, Message:"}},
			},
			acp_rules = {
				{kind = .Quota_Exhausted, scope = .Entry, reason_code = "antigravity_quota_exhausted",
				 default_cooldown_ms = PROVIDER_FAULT_QUOTA_COOLDOWN_MS,
				 error_types = {"QUOTA_EXHAUSTED"}},
				{kind = .Quota_Exhausted, scope = .Entry, reason_code = "antigravity_quota_exhausted",
				 default_cooldown_ms = PROVIDER_FAULT_QUOTA_COOLDOWN_MS,
				 message_substrings = {"QUOTA_EXHAUSTED", "Individual quota reached"}},
				{kind = .Rate_Limited, scope = .Entry, reason_code = "antigravity_rate_limited",
				 default_cooldown_ms = PROVIDER_FAULT_RATE_COOLDOWN_MS,
				 error_types = {"RESOURCE_EXHAUSTED"}, http_statuses = {429}},
				// An RPC error naming RESOURCE_EXHAUSTED without a status stays
				// entry-scoped instead of the generic profile-wide quota rule.
				{kind = .Rate_Limited, scope = .Entry, reason_code = "antigravity_rate_limited",
				 default_cooldown_ms = PROVIDER_FAULT_RATE_COOLDOWN_MS,
				 message_substrings = {"RESOURCE_EXHAUSTED"}},
				// 403 PERMISSION_DENIED with ErrorInfo VALIDATION_REQUIRED: the
				// Google account must be verified in a browser.
				{kind = .Auth_Required, scope = .Profile, reason_code = "antigravity_verification_required",
				 error_types = {"VALIDATION_REQUIRED"}},
			},
		},
	},
	{
		provider = "pi", display_name = "Pi",
		program_names = {"pi"},
		log_sym = .pi, binary = "pi",
		launch = {
			yolo_args = {"--approve"}, model_flag = "--model", prompt_args = {"--"}, prompt_delivery = "flag-injection",
			starter_prompt = "First, run: {ctl_bin} agent start-success. Then read AGENTS.md for context.",
			bootstrap_file = "AGENTS.md", skill_dir = ".agents/skills",
		},
		version_format = .Raw, // `pi --version` output format not verified
		// Pi's agent directory; no profile field or env var sets it.
		config_dir_default = ".pi/agent", config_file = "extensions",
		profile_launch_args = true, profile_custom_models = true,
		model_probe = .Pi_Rpc,
		install_hint = "install @earendil-works/pi-coding-agent (npm) or via nix",
		auth_guidance = "set provider key env (e.g. ANTHROPIC_API_KEY) or run pi's OAuth",
		// No ACP mode. Observed (pi 1.8.0, TUI and -p): "No API key found for
		// anthropic." + "Use /login to log into a provider ..." (auth), and
		// "Codex error: The usage limit has been reached" (quota). The TUI
		// stays alive in both. "OAuth refresh failed for" is from catalog 082.
		fault_rules = {
			pty_rules = {
				{kind = .Auth_Required, scope = .Profile, phase = .Both, reason_code = "pi_auth_required",
				 patterns = {"No API key found for", "Use /login to log into a provider", "OAuth refresh failed for"}},
				{kind = .Quota_Exhausted, scope = .Profile, phase = .Both, reason_code = "pi_usage_limit",
				 default_cooldown_ms = PROVIDER_FAULT_QUOTA_COOLDOWN_MS,
				 patterns = {"The usage limit has been reached"}},
			},
		},
	},
	{
		provider = "kiro", display_name = "Kiro",
		program_names = {"kiro-cli"},
		log_sym = .kiro, binary = "kiro-cli",
		launch = {
			prompt_delivery = "flag-injection",
			starter_prompt = "First, run: {ctl_bin} agent start-success. Then read AGENTS.md for context.",
			bootstrap_file = "AGENTS.md", skill_dir = ".agents/skills",
		},
		version_format = .Labelled, version_label = "kiro-cli ",
		// Without a profile dir the CLI's own default (~/.kiro) and login are inherited.
		config_field = .Config_Dir, config_dir_env = "KIRO_HOME", config_dir_default = ".kiro",
		config_dir_derived_env = {{"XDG_DATA_HOME", "data"}},
		profile_launch_args = true, profile_custom_models = true,
		model_probe = .ACP,
		install_hint = "install Kiro CLI (kiro-cli)",
		auth_guidance = "Run kiro-cli login --use-device-flow on the bridge host using the selected provider profile (its KIRO_HOME and XDG_DATA_HOME), or configure the profile's sensitive KIRO_API_KEY environment row, then restart this instance.",
		// Observed (kiro-cli 3.3.0): the TUI blocks on "You are not logged
		// in. Login now? ❯ Yes / No" (never answer it: Enter starts a login);
		// chat/ACP stderr "Not logged in. Set the KIRO_API_KEY environment
		// variable or run `kiro-cli login` first."; ACP session/new -> -32000
		// "Authentication required. Not logged in. ..." (no data).
		fault_rules = {
			pty_rules = {
				{kind = .Auth_Required, scope = .Profile, phase = .Both, reason_code = "kiro_auth_required",
				 patterns = {"You are not logged in. Login now?", "Not logged in. Set the KIRO_API_KEY"}},
			},
			acp_rules = {
				{kind = .Auth_Required, scope = .Profile, reason_code = "kiro_auth_required",
				 jsonrpc_codes = {-32000}, message_substrings = {"Authentication required", "Not logged in"}},
			},
		},
	},
	{
		provider = "opencode", display_name = "OpenCode",
		program_names = {"opencode"},
		log_sym = .opencode, binary = "opencode",
		launch = {
			prompt_delivery = "flag-injection",
			starter_prompt = "First, run: {ctl_bin} agent start-success. Then read AGENTS.md for context.",
			bootstrap_file = "AGENTS.md", skill_dir = ".agents/skills",
		},
		version_format = .Bare,
		// The global config dir is $XDG_CONFIG_HOME/opencode (default below).
		// OPENCODE_CONFIG_DIR adds an extra directory, it does not replace this one.
		config_dir_default = ".config/opencode",
		profile_launch_args = true, profile_custom_models = true,
		model_probe = .ACP,
		install_hint = "install OpenCode (opencode)",
		auth_guidance = "Run opencode auth login on the bridge host in the selected provider profile, or configure a local backend in OpenCode, then restart this instance.",
		// Not probed and no catalog blocked_patterns exist: no grounded
		// provider-specific text, so the generic default rules apply.
		fault_rules = {},
	},
}

// provider_descriptors lists every registered provider, in display order.
provider_descriptors :: proc() -> []Provider_Descriptor {
	return provider_descriptor_table[:]
}

// provider_descriptor finds a provider by id or alias (exact, case-sensitive).
provider_descriptor :: proc(name: string) -> (Provider_Descriptor, bool) {
	if name == "" do return {}, false
	for d in provider_descriptor_table {
		if d.provider == name do return d, true
		for alias in d.aliases do if alias == name do return d, true
	}
	return {}, false
}

// provider_launch_recipe is the compiled launch recipe for a provider: the
// registered one, else PROVIDER_GENERIC_LAUNCH (registered is false).
provider_launch_recipe :: proc(name: string) -> (recipe: Provider_Launch_Recipe, registered: bool) {
	if d, ok := provider_descriptor(name); ok do return d.launch, true
	return PROVIDER_GENERIC_LAUNCH, false
}

// provider_launch_recipe_matches reports whether launch fields received from
// elsewhere (the Hub catalog) equal the compiled recipe exactly.
provider_launch_recipe_matches :: proc(compiled, received: Provider_Launch_Recipe) -> bool {
	strings_equal :: proc(a, b: []string) -> bool {
		if len(a) != len(b) do return false
		for v, i in a do if v != b[i] do return false
		return true
	}
	return strings_equal(compiled.base_args, received.base_args) &&
		strings_equal(compiled.yolo_args, received.yolo_args) &&
		strings_equal(compiled.ask_args, received.ask_args) &&
		strings_equal(compiled.prompt_args, received.prompt_args) &&
		strings_equal(compiled.extension_detect_argv, received.extension_detect_argv) &&
		strings_equal(compiled.auto_enter_patterns, received.auto_enter_patterns) &&
		strings_equal(compiled.auto_enter_pre_keys, received.auto_enter_pre_keys) &&
		compiled.model_flag == received.model_flag &&
		compiled.prompt_delivery == received.prompt_delivery &&
		compiled.starter_prompt == received.starter_prompt &&
		compiled.bootstrap_file == received.bootstrap_file &&
		compiled.skill_dir == received.skill_dir
}

// provider_launch_recipe_shape_valid: a bare bootstrap file name, a relative
// skill directory without traversal and a known prompt delivery. An empty
// model flag marks an ACP-only provider (a PTY argv needs one).
provider_launch_recipe_shape_valid :: proc(r: Provider_Launch_Recipe) -> bool {
	if r.bootstrap_file == "" || r.skill_dir == "" do return false
	if r.prompt_delivery != "flag-injection" && r.prompt_delivery != "tmux" && r.prompt_delivery != "none" do return false
	if strings.contains_any(r.bootstrap_file, "/\\") || strings.contains(r.bootstrap_file, "..") do return false
	if strings.has_prefix(r.skill_dir, "/") || strings.contains(r.skill_dir, "..") do return false
	return true
}

// provider_descriptor_or_generic returns the registered descriptor, or for an
// unknown catalog slug a generic one: no extension, no model probe, telemetry
// symbol .other, raw version text and no ACP link (PTY only). Its binary is
// empty: the caller uses the catalog row's binary.
provider_descriptor_or_generic :: proc(name: string) -> Provider_Descriptor {
	if d, ok := provider_descriptor(name); ok do return d
	return Provider_Descriptor{provider = name, display_name = name, log_sym = .other}
}

// provider_profile_descriptor is the descriptor that decides which fields a
// provider profile accepts: the registered one, else the generic descriptor of
// a catalog-only provider, which launches over PTY with its catalog recipe and
// so accepts launch args and custom models. Bridge validation and the Hub's
// profile_fields both read it (G7).
provider_profile_descriptor :: proc(name: string) -> Provider_Descriptor {
	if d, ok := provider_descriptor(name); ok do return d
	d := provider_descriptor_or_generic(name)
	d.profile_launch_args = true
	d.profile_custom_models = true
	return d
}

// provider_for_program maps a process program (path, optionally followed by
// arguments) to its provider by lowercase basename.
provider_for_program :: proc(program: string) -> (Provider_Descriptor, bool) {
	p := program
	if i := strings.last_index_any(p, "/\\"); i >= 0 do p = p[i + 1:]
	if j := strings.index_byte(p, ' '); j >= 0 do p = p[:j]
	if p == "" do return {}, false
	for d in provider_descriptor_table {
		for name in d.program_names do if strings.equal_fold(name, p) do return d, true
	}
	return {}, false
}

// PROVIDER_TELEMETRY_LABEL_COUNT bounds the labels provider_telemetry_name
// returns: every catalog provider plus "other".
PROVIDER_TELEMETRY_LABEL_COUNT :: len(provider_descriptor_table) + 1

// provider_telemetry_name is the bounded provider label for metrics: the
// canonical id of a registered provider (aliases included), else "other".
provider_telemetry_name :: proc(name: string) -> string {
	if d, ok := provider_descriptor(name); ok do return d.provider
	return "other"
}

// provider_parse_cli_version extracts the exact numeric version (x.y.z) from
// `<binary> --version` output per the descriptor's format. ok is false when the
// format is Raw or the output does not carry a valid version; callers still
// report the raw text unchanged.
provider_parse_cli_version :: proc(d: Provider_Descriptor, output: string) -> (string, bool) {
	text := strings.trim_space(output)
	switch d.version_format {
	case .Raw:
		return "", false
	case .Leading_Numeric:
		// The rest is a product label: "2.1.3 (Claude Code)".
		for c, i in text {
			if (c < '0' || c > '9') && c != '.' { text = text[:i]; break }
		}
	case .Labelled:
		// "codex-cli 0.162.0", "kiro-cli 3.5.0", "GitHub Copilot CLI 1.0.114."
		// followed by an optional hint. Never accept a version found elsewhere.
		if d.version_label == "" || !strings.has_prefix(text, d.version_label) do return "", false
		text = text[len(d.version_label):]
		if end := strings.index_any(text, " \t\r\n"); end >= 0 do text = text[:end]
		text = strings.trim_suffix(text, ".")
	case .Bare:
	}
	if len(text) > 64 || !exact_adapter_version(text) do return "", false
	return text, true
}

// provider_min_version is the minimum CLI version Heimdall supports, "" when it
// sets none. Single source: the ACP recipe of a detect-only (System) runtime,
// whose pkg.version is that minimum (acp_provider.odin). Pinned npm
// adapters bring their own package and set no CLI minimum here.
provider_min_version :: proc(d: Provider_Descriptor) -> string {
	if acp, ok := acp_provider_descriptor(d.provider); ok && acp.launch == .System do return acp.pkg.version
	return ""
}

// How a detected CLI version compares with provider_min_version.
Provider_Version_Status :: enum u8 {
	Missing,  // no exact numeric version could be parsed
	Ok,       // at least the minimum, or no minimum applies
	Outdated, // below the minimum
}

// provider_version_status is THE minimum-version comparison; parsed is the
// output of provider_parse_cli_version ("" when unparsed).
provider_version_status :: proc(d: Provider_Descriptor, parsed: string) -> Provider_Version_Status {
	if !exact_adapter_version(parsed) do return .Missing
	minimum := provider_min_version(d)
	if minimum == "" || acp_semver_compare(parsed, minimum) >= 0 do return .Ok
	return .Outdated
}

// provider_config_dir_resolve picks the provider's config directory: the
// profile's field, else the CLI's env var value, else the home-relative
// default; "" when none applies. profile_dir is ignored for a provider whose
// profiles have no config field, env_dir for one without a config env var.
provider_config_dir_resolve :: proc(d: Provider_Descriptor, profile_dir, env_dir, home: string, allocator := context.temp_allocator) -> string {
	if d.config_field != .None && profile_dir != "" do return strings.clone(profile_dir, allocator)
	if d.config_dir_env != "" && env_dir != "" do return strings.clone(env_dir, allocator)
	if home == "" || d.config_dir_default == "" do return ""
	return strings.concatenate({strings.trim_right(home, "/\\"), "/", d.config_dir_default}, allocator)
}

// provider_descriptor_shape_valid checks one registry entry's internal
// consistency (registry membership is a separate question).
provider_descriptor_shape_valid :: proc(d: Provider_Descriptor) -> bool {
	if d.provider == "" || d.display_name == "" || d.binary == "" || strings.contains_any(d.binary, "/\\ ") ||
	   d.log_sym == .other || d.install_hint == "" || d.auth_guidance == "" { return false }
	if (d.version_format == .Labelled) != (d.version_label != "") do return false
	if d.config_field != .None && d.config_dir_env == "" do return false
	if len(d.config_dir_derived_env) > 0 && d.config_field == .None do return false
	for pair in d.config_dir_derived_env do if pair[0] == "" || pair[1] == "" do return false
	if d.config_file != "" {
		if d.config_dir_env == "" && d.config_dir_default == "" do return false
		if strings.has_prefix(d.config_file, "/") || strings.contains(d.config_file, "..") do return false
	}
	if d.history_dir != "" {
		if d.config_dir_env == "" && d.config_dir_default == "" do return false
		if strings.has_prefix(d.history_dir, "/") || strings.contains(d.history_dir, "..") do return false
	}
	if (d.extension == .None) != (d.extension_dir == "") do return false
	if d.extension == .None && d.extension_marketplace != "" do return false
	binary_listed := false
	for name in d.program_names {
		if name == "" || name != strings.to_lower(name, context.temp_allocator) do return false
		if name == d.binary do binary_listed = true
	}
	if !binary_listed do return false
	for f in d.profile_env_fields do if f.field == "" || f.env == "" || f.label == "" do return false
	if d.profile_shadow_home && d.config_field != .Home_Path do return false
	ph := d.private_home
	if (ph.generated || len(ph.shared) > 0 || len(ph.env) > 0 || len(ph.sign_in_env) > 0) && d.config_field == .None do return false
	for rel in ph.shared do if rel == "" || strings.has_prefix(rel, "/") || strings.contains(rel, "..") do return false
	for pair in ph.env do if pair[0] == "" do return false
	for pair in ph.sign_in_env do if pair[0] == "" do return false
	if (len(ph.sign_in_env) > 0) != (len(ph.sign_in_auth_methods) > 0) do return false
	if !pty_delivery_spec_valid(d.pty_delivery) do return false
	if !provider_launch_recipe_shape_valid(d.launch) do return false
	if d.extension == .None && len(d.launch.extension_detect_argv) > 0 do return false
	if !provider_fault_rules_valid(d.fault_rules) do return false
	return true
}
