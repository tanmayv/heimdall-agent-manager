# Adding a coding-agent provider

This guide shows how to add a coding-agent CLI (a "provider", such as Claude Code, Codex or Kiro) to
Heimdall. It also gives the checklist reviewers apply to any provider or runtime change. Every path,
type and function named here exists on `main`. Where this guide and the code disagree, the code wins:
fix the guide in the same change.

Related references: [specs/acp-runtime-transport.md](specs/acp-runtime-transport.md) (the ACP runtime
specification: R1 registry, R2 install policy, R3 per-profile transport),
[provider-profiles.md](provider-profiles.md) (profiles and isolated homes),
[acp-send-now.md](acp-send-now.md), [context-rollover-recovery.md](context-rollover-recovery.md) and
[transient-extension-signals.md](transient-extension-signals.md).

## 1. How a provider plugs in

Each fact about a provider has exactly one owner, and the owners are linked by the provider id (for
example `"kiro"`):

| Piece | Owns | Where |
| --- | --- | --- |
| Provider registry, `Provider_Descriptor` | Identity and traits: display name, aliases, telemetry symbol, default binary, `--version` format, config dir, profile fields, bootstrap-read trait, extension kind, model probe, install/auth hints, PTY key data, launch traits (`pty_no_daemon`), PTY launch recipe (`launch`: args, model flag, prompt delivery, starter prompt, bootstrap file, skill dir, extension detect argv) | [`src/contracts/provider_descriptor.odin`](../src/contracts/provider_descriptor.odin) (compiled) |
| ACP recipe, `ACP_Provider_Descriptor` | ACP / app-server runtime: launch kind `System` or `Adapter`, protocol `ACP` or `Codex_App_Server`, package pin or minimum CLI version, argv/env, bootstrap file, permission binding | [`src/contracts/acp_provider.odin`](../src/contracts/acp_provider.odin) (compiled) |
| Hub catalog row | A copy of the binary and PTY launch recipe (must equal the registry), detection tuning, models, `transports`, `default_transport`, `acp_recipe`, extension descriptor, icon | SQLite `provider_catalog`, `provider_models`, `provider_icons` ([`src/hub/repository/sqlite/migrations/`](../src/hub/repository/sqlite/migrations)) |
| Context windows | Model id to window size, plus the 200K default | [`src/bridge/context_windows.json`](../src/bridge/context_windows.json), resolved by `bridge_context_window_resolve` ([`context_window.odin`](../src/bridge/context_window.odin)) |
| Transport capabilities | What Send now needs per transport (`Runtime_Send_Now`: `Notice` for PTY, `Members` for ACP) | [`src/contracts/runtime_transport.odin`](../src/contracts/runtime_transport.odin) |
| PTY delivery key data | Interrupt/submit keys, second submit, paste mode, sanitize, `can_steer`, delays | [`src/contracts/pty_delivery.odin`](../src/contracts/pty_delivery.odin) |
| Hook adapter | Maps a provider's native hook JSON to `ham.ext.v1` events and renders permission decisions | [`src/ctl/extension/hook.odin`](../src/ctl/extension/hook.odin) plus one `<provider>.odin` |
| Extension bundle | The provider's plugin manifest and `hooks.json` | `extensions/<provider>/` |

At run time the bridge drives an agent only through the turn-based `Agent_Runtime` interface:

```mermaid
flowchart LR
  subgraph Hub
    CAT[provider_catalog row\nmodels, transports, acp_recipe]
    RT[resolve_runtime_transport\noverride > profile > default]
  end
  subgraph Contracts["src/contracts (compiled into Hub, Bridge, ctl)"]
    PD[Provider_Descriptor]
    AD[ACP_Provider_Descriptor]
    PTYD[Pty_Delivery_Spec]
  end
  subgraph Bridge
    IF[Agent_Runtime\nruntime_iface.odin]
    PTY[pty_agent_runtime\nruntime_pty.odin]
    ACP[acp_agent_runtime\nruntime_acp.odin]
    DRV[ACP_Protocol_Driver\nacp_driver.odin]
    D1[acp_driver_acp.odin]
    D2[acp_codex_driver.odin]
  end
  CTL[ham-ctl extension hook\nHook_Adapter]
  CAT --> RT --> IF
  IF --> PTY
  IF --> ACP --> DRV
  DRV --> D1
  DRV --> D2
  PD --> PTY
  PTYD --> PTY
  AD --> ACP
  PD --> CTL
  CTL -- ham.ext.v1 --> Bridge
```

- **Transport per profile (R3, G6).** The Hub chooses `pty` or `acp` per provider profile per bridge.
  `resolve_runtime_transport` ([`runtime_transport.odin`](../src/hub/service/provider/runtime_transport.odin))
  is the only place that applies the precedence: instance override > the profile's setting > the catalog
  `default_transport`. The bridge records the transport for each instance, and `bridge_runtime_owner`
  routes every call to the matching runtime. There is no default transport: an instance with no
  recognised transport gets no input.
- **`Agent_Runtime`** ([`src/bridge/runtime_iface.odin`](../src/bridge/runtime_iface.odin)): `launch`,
  `submit`, `send_now`, `interrupt`, `stop`, `can_steer`, `usage`, plus `retry_launch`, `inputs_read`,
  `release`, `child_exited` and `raw_input`, each with a documented reason. It has two implementations,
  [`runtime_acp.odin`](../src/bridge/runtime_acp.odin) and [`runtime_pty.odin`](../src/bridge/runtime_pty.odin).
  `bridge_runtime_effective_mode` applies the shared policy: notifications always queue, and steer turns
  into send now when the runtime cannot steer.
- **`ACP_Protocol_Driver`** ([`src/bridge/acp_driver.odin`](../src/bridge/acp_driver.odin)) holds the
  immutable per-protocol policy under the ACP runtime. `acp_protocol_driver` selects it by
  `ACP_Protocol`: `acp_protocol_acp_driver` ([`acp_driver_acp.odin`](../src/bridge/acp_driver_acp.odin))
  or `acp_protocol_codex_driver` ([`acp_codex_driver.odin`](../src/bridge/acp_codex_driver.odin)). Its
  notable members:
  - `rpc: ACP_RPC_Policy` holds role and timeouts per method, plus `codec: ACP_RPC_Codec`
    (`jsonrpc_header`, `integer_ids`, `drop_malformed_notifications`). The shared JSON-RPC client reads
    these fields instead of branching on a protocol name.
  - `can_steer` returns `ACP_Steer_Readiness` (`Now`, `Later` or `Never`); nil means `Now` whenever the
    session advertised steering.
  - `state_key`, `state_load`, `state_save` and `state_delete` hold opaque driver-owned durable state in
    the runtime journal. Codex uses them for `ACP_Codex_Durable`.
  - `launch_args` appends protocol-specific flags to a launch or probe argv. Codex uses it to disable its
    native hooks and the Heimdall plugin for the ACP child.
  - `usage` turns a protocol notification into a `contracts.Ext_Usage` snapshot: ACP
    `session/update` / `usage_update` (`acp_driver_acp_usage`) and Codex `thread/tokenUsage/updated`
    (`acp_codex_usage`).
- **PTY key data** is layered: `pty_delivery_default()` < `Provider_Descriptor.pty_delivery` <
  `Provider_Profile_Config.pty_delivery` ([`provider_profiles.odin`](../src/bridge/provider_profiles.odin)).
  `pty_runtime_delivery` resolves the layers at every delivery, so a profile edit applies without a
  restart.
- **Hook adapter core** ([`src/ctl/extension/hook.odin`](../src/ctl/extension/hook.odin)): `HOOK_ADAPTERS`
  is keyed by `contracts.Provider_Extension_Kind`, so a provider reaches an adapter only through its
  descriptor (`hook_adapter_for`). All adapters share `hook_adapter_run`, which provides one delivery path,
  one self-approve rule (`hook_permission_self_approved`, `is_ham_ctl_command`), one relay-timeout clamp
  (`permission_timeout_clamp`, 1 s to 300 s), one bridge-reply parser
  (`permission_decision_from_response`) and one hello serializer (`ext_hello_event` in
  [`event_json.odin`](../src/ctl/extension/event_json.odin)).
- **Extensions** live in `extensions/<provider>/`. Every `hooks.json` command is exactly
  `hook_command(<provider>)`, the shared `HOOK_COMMAND_GUARD`:

  ```sh
  [ -x "${HEIMDALL_CTL_BIN:-}" ] || exit 0; exec "$HEIMDALL_CTL_BIN" extension hook <provider>
  ```

  Outside a Heimdall-launched agent the hook exits 0 at once, so it never blocks the provider.

## 2. Decide the kind

Pick the smallest kind that fits. Most providers need only data.

| Kind | When | What you write | Example |
| --- | --- | --- | --- |
| **Standard ACP CLI** (System) | The CLI speaks ACP v1 over stdio (`<cli> acp`) | Data only: registry entry, ACP descriptor, catalog migration, log symbol | Kiro (`kiro-cli acp --agent-engine v3`), OpenCode (`opencode acp`), Copilot (`copilot --acp --stdio`) |
| **ACP npm adapter** (Adapter) | ACP comes from a separate published npm package that wraps the CLI | Data only: as above, with an exact npm pin and SHA-512 integrity (G3) | Claude ACP (`@agentclientprotocol/claude-agent-acp@0.108.0`) |
| **PTY only** | The CLI is a terminal UI with no ACP mode and no hooks | Data only: registry entry, catalog migration (PTY recipe), log symbol, optional `pty_delivery` | Pi |
| **PTY + hooks** | A terminal UI whose plugin/hook system Heimdall can use | Data, plus one small `Hook_Adapter` and an `extensions/<provider>/` bundle | Antigravity (`agy`) |
| **New wire protocol** | The CLI has its own non-ACP JSON-RPC server | Data, plus one `ACP_Protocol_Driver` | Codex (`codex app-server`, `Codex_App_Server`) |

The kinds combine. Claude, Codex and Antigravity (`agy acp`, agy >= 1.5.0) are PTY + hooks providers
that also offer ACP, so their catalog `transports` is `["pty","acp"]`. Kiro and OpenCode are ACP-only
(`'["acp"]'`).

## 3. Step-by-step recipe

### 3.1 Every kind: the registry entry

Add one entry to `provider_descriptor_table` in
[`src/contracts/provider_descriptor.odin`](../src/contracts/provider_descriptor.odin). OpenCode's entry is
a minimal real example:

```odin
{
	provider = "opencode", display_name = "OpenCode",
	program_names = {"opencode"},
	log_sym = .opencode, binary = "opencode",
	version_format = .Bare,
	// The global config dir is $XDG_CONFIG_HOME/opencode (default below).
	// OPENCODE_CONFIG_DIR adds an extra directory, it does not replace this one.
	config_dir_default = ".config/opencode",
	profile_launch_args = true, profile_custom_models = true,
	model_probe = .ACP,
	install_hint = "install OpenCode (opencode)",
	auth_guidance = "Run opencode auth login on the bridge host in the selected provider profile, or configure a local backend in OpenCode, then restart this instance.",
},
```

The field meanings below come from the struct comments. `provider_descriptor_shape_valid` enforces the
rules in the right-hand column.

| Field | Meaning | Rule |
| --- | --- | --- |
| `provider`, `display_name` | Canonical id (the catalog slug) and UI name | non-empty |
| `aliases` | Accepted alternative ids, e.g. `"claude-code"` | |
| `program_names` | Lowercase process basenames for telemetry (`provider_for_program`) | lowercase; must include `binary` |
| `log_sym` | Telemetry symbol (`Bridge_Log_Sym`) | not `.other` (see 3.7) |
| `binary` | Default CLI command, a bare name resolved on PATH | no `/`, `\` or space |
| `version_format`, `version_label` | How `<binary> --version` prints: `Raw` (never validated), `Leading_Numeric` (`2.1.3 (Claude Code)`), `Labelled` (`<label><x.y.z>`), `Bare` (`1.19.6`) | label set if and only if `Labelled`; a System ACP runtime may not be `Raw` |
| `config_field`, `config_dir_env`, `config_dir_default`, `config_dir_derived_env` | The profile field that sets the config dir (`Config_Dir`, `Home_Path` or `None`), the env var the CLI reads, the home-relative default, and env vars derived from it as `{env, subdirectory}` | a config field needs an env var; derived vars need a config field |
| `config_file` | Primary config file relative to the config dir; `ham-ctl setup` checks it for a read-only managed symlink | relative, no `..` |
| `history_dir` | Session history dir relative to the config dir, scanned by session-project discovery | relative, no `..` |
| `profile_env_fields`, `profile_auth_methods`, `profile_launch_args`, `profile_custom_models`, `profile_shadow_home` | Provider-specific profile fields exported as env (each with the UI's `label` and `help`), auth choices, whether profiles accept launch args or custom models, and whether they may set a shadow home (a private overlay of the `Home_Path` dir; Codex). The Hub sends these to the UI as `profile_fields`, so the profile editor needs no provider branch | env field: `field`, `env`, `label` non-empty; a shadow home needs `config_field = Home_Path` |
| `keeps_bootstrap_read` | "The harness is not known to load its bootstrap file (CLAUDE.md / AGENTS.md) by itself, so the startup prompt keeps an explicit read step" | set it unless you have verified that the CLI loads the file |
| `extension`, `extension_dir`, `extension_marketplace` | Extension kind, variant directory under the bundle, marketplace name | kind `None` if and only if no dir; no marketplace without a kind |
| `model_probe` | How the bridge discovers models (`Provider_Model_Probe`) | must agree with the ACP recipe (test `provider_model_probe_agrees_with_acp_recipe`) |
| `turn_outcome` | How the bridge double-checks an ACP turn that ended normally (`Provider_Turn_Outcome`: `Antigravity_Session_Log`, `Copilot_Session_Events`), so a provider that reports an upstream failure as chat text still fails the runtime with a classified fault | |
| `usage_context_only` | ACP usage reports context occupancy only; prompt and cost usage is not counted as consumption (Antigravity, whose cached reads fall outside `inputTokens`) | |
| `install_hint`, `auth_guidance` | User-facing guidance. Heimdall never runs it (G2). No version number: `provider_min_version` is appended where the hint is shown | non-empty |
| `pty_delivery` | PTY key data over the defaults | `pty_delivery_spec_valid` |
| `pty_no_daemon` | PTY launches append `--no-daemon` when `<binary> --help` lists it, so closing the PTY ends the CLI instead of detaching from a shared daemon (Codex) | |

Shared code reads these facts through one resolver each and never compares provider names:
`bridge_provider_resolve_binary`, `bridge_provider_cli_version_check` (parsing with
`contracts.provider_parse_cli_version`), `contracts.provider_version_status`,
`contracts.provider_config_dir_resolve` / `bridge_provider_config_dir` and
`bridge_provider_keeps_bootstrap_read`. A catalog slug without a registry entry falls back to
`provider_descriptor_or_generic`, which gives it PTY only, no extension, no probe and log symbol `.other`.
`test_provider_catalog_matches_provider_registry` fails if an active catalog row has no registry entry, or
the other way round.

### 3.2 ACP kinds: the ACP descriptor

Add an `ACP_<NAME>_DESCRIPTOR` constant to [`src/contracts/acp_provider.odin`](../src/contracts/acp_provider.odin)
and append it to the `acp_provider_descriptors` array. Kiro is a System example:

```odin
ACP_KIRO_DESCRIPTOR :: ACP_Provider_Descriptor{
    protocol = .ACP, provider = "kiro", id = "kiro-acp", display_name = "Kiro", revision = 1, launch = .System,
    pkg = {"kiro-cli", "3.5.0", ""}, system_os = {"linux", "darwin"},
    discover_models_via_acp = true, command = "kiro-cli", args = {"acp", "--agent-engine", "v3"},
    protocol_version = 1,
    agent_default_model = "default", bootstrap_resource_link = true,
    bootstrap_filename = "AGENTS.md",
    permission_policy = .Once_Only, model_category = "model",
}
```

| Field | Meaning (from the code comments) |
| --- | --- |
| `launch` | `System`: a user-installed CLI, detected and checked against a minimum version. `Adapter`: an exact published npm package that Heimdall installs. |
| `protocol` | `ACP`, or `Codex_App_Server` for the Codex NDJSON driver. The wire name is `ACP_PROTOCOL_NAMES`. |
| `pkg` | Adapter: the exact npm package `{name, version, integrity}`. System: the package or product the user installs, with `version` as the **minimum** accepted version. That version is the only source of `provider_min_version`. |
| `system_os` | System only: the operating systems the CLI ships for. |
| `discover_models_via_acp` | ACP only. Opt in after a metadata-only session probe has been verified. |
| `agent_default_model` | System only: the catalog model id that keeps the agent's own default model (no `session/set_config_option`). |
| `model_family_aliases` | ACP only: family aliases the agent advertises as model values (Claude: `opus`, `sonnet`, `fable`, `haiku`). A catalog id the agent does not list falls back to the alias that is one of its `-`-separated segments, logged as `ACP_MODEL_ALIAS`. |
| `bootstrap_resource_link` | System only: an agent that does not advertise `embeddedContext` gets the bootstrap file as a baseline ACP `resource_link` instead. |
| `command`, `args`, `env` | The fixed argv and env. For System, `command` must equal the registry `binary`. |
| `protocol_version`, `node_min_major` | ACP version (must be 1). Minimum Node major for adapters (at least 22). |
| `executable_env` | Adapter only: the env var through which the adapter finds the underlying CLI, e.g. `CLAUDE_CODE_EXECUTABLE`. |
| `bootstrap_filename` | `CLAUDE.md` or `AGENTS.md`: a bare file name in the run dir. |
| `permission_policy` | `Session_Mode`: the agent has a permission config category, and `ask_mode` / `yolo_mode` name its values (Claude: `mode`, `default`, `bypassPermissions`). `Once_Only`: the bridge enforces ask/yolo for each inbound permission request, and the three mode fields stay empty. |
| `model_category` | The ACP config category that selects the model, usually `"model"`. |
| `legacy` | Adapter only: the tuple of a runtime installed before descriptors existed. Leave it zero. |

`acp_descriptor_shape_valid` encodes these rules. The user-facing permission names are always `ask` and
`yolo`; `acp_descriptor_permission_mode` maps them to the descriptor's values. For an **Adapter**, also
set `pkg.integrity` (the `sha512-…` string from `npm view <pkg>@<ver> dist.integrity`; 95 characters),
`node_min_major` and `executable_env`, and leave `system_os`, `agent_default_model` and
`bootstrap_resource_link` empty. Pin only published packages: never a git URL, tarball, tag or range (G3).

**Minimum version (G2).** Heimdall never installs a provider CLI. For a System runtime the bridge
resolves the binary and parses `--version` with `version_format`. `provider_version_status` then returns
`Missing`, `Ok` or `Outdated`, and the status reports the detected version together with the upgrade
guidance. Only Adapter runtimes are installed (`npm install --ignore-scripts`, verified against the
pinned SHA-512). When Node or npm is missing, `acp_host_install_command`
([`acp_prerequisites.odin`](../src/bridge/acp_prerequisites.odin)) produces the exact install command for
the host, and the status carries it as `install_command` (G4).

**Model discovery.** `model_probe = .ACP` together with `discover_models_via_acp = true` makes
`bridge_models_probe_command` ([`provider_model_discovery.odin`](../src/bridge/provider_model_discovery.odin))
open an ACP initialize/session probe and read the model config options. Other probes (`Claude_Control`,
`Codex_App_Server`, `Pi_Rpc`, `Copilot_Rpc`, `Agy_Models`) are fixed CLI recipes in the same function.
Until discovery is verified, list only an agent-default model in the catalog (Kiro and OpenCode list
`default`).

**Shared PTY/ACP models and env-backed auth.** When the CLI's own model list (used by PTY `--model`)
combines model and effort (`gemini-4-neon-high`) but its ACP session splits them into a `model` option and a
level option, set `model_level_category` (Antigravity: `thought_level`): a catalog id that is not an
advertised model value then selects `<model>` and `<level>`, and both must be current after the set. When a
profile can choose an auth method whose credentials come from the environment, list it in
`env_auth_methods` (Antigravity: `gemini-api-key`, `agent-platform`); the runtime sends ACP `authenticate`
with it before opening a session, only if the agent advertises it. Browser sign-in methods are never
requested; they rely on cached CLI credentials.

### 3.3 PTY kinds: the launch recipe and key data

The PTY launch recipe is compiled into the registry entry's `launch` field
(`Provider_Launch_Recipe`): `base_args`, `yolo_args`, `ask_args` (appended instead of `yolo_args` in ask
mode; empty means the CLI prompts by default), `model_flag`, `prompt_args`, `prompt_delivery`
(`flag-injection`), `starter_prompt`, `bootstrap_file`, `skill_dir` and `extension_detect_argv`. Bridges
launch only from it. The catalog row (section 3.6) carries the same fields and `binary`, and they must
equal the registry exactly: a bridge refuses a catalog whose registered rows differ and keeps its previous
one (`test_migrated_catalog_matches_compiled_launch_recipes` checks the migrations). Changing a recipe
therefore needs a bridge release plus a matching migration. A provider missing from the registry runs
only a binary the user set in a provider profile, with the generic recipe and the profile's launch args.
The catalog alone owns the `startup_detection` / `activity_detection` JSON (blocked and auto-enter
patterns, pane sampling). Pi's migration
[`082_pi_provider.sql`](../src/hub/repository/sqlite/migrations/082_pi_provider.sql) is a PTY-only example.

Set `pty_delivery` in the registry only where the CLI differs from the default. The default is Esc to
interrupt (300 ms settle), Enter to submit (pressed twice, 150 ms apart, after a 300 ms delay), a raw
sanitized paste, and steering on. Codex is the only provider that overrides it:

```odin
// Codex's composer takes a typed body only as a bracketed paste.
pty_delivery = {paste_mode = "bracketed"},
```

| `Pty_Delivery_Spec` field | Meaning |
| --- | --- |
| `interrupt_keys`, `submit_keys` | Key names from `PTY_DELIVERY_KEYS` (`esc`, `enter`, `ctrl_c`, `tab`, `ctrl_d`), at most 8 |
| `second_submit` | `"on"`/`"off"`: press submit again, for TUIs that take the first Enter of a paste as a newline |
| `paste_mode` | `"raw"` or `"bracketed"` |
| `sanitize` | Drop ESC (which would interrupt the turn) and fold CR/LF (which would submit early) in the typed body |
| `can_steer` | Explicit steer is available. Turn it off and steer becomes send now |
| `*_delay_ms` | Key, settle, submit and second-submit delays. 0 inherits, a negative value means none, the cap is 60 s |

Empty values inherit. An invalid layer is skipped as a whole, so a bad override never produces a
half-applied key sequence.

### 3.4 PTY + hooks: the extension and hook adapter

1. Add a `Provider_Extension_Kind` value in `provider_descriptor.odin` and set `extension`,
   `extension_dir` and (for a marketplace-based CLI) `extension_marketplace` on the registry entry.
2. Write `src/ctl/extension/<provider>.odin` with a `Map_Hook_Proc` (native JSON to `Hook_Mapped`: build
   events with `ext_event_begin`, emit `ext_hello_event` once per session, set `is_permission` and, for
   the shell tool, `shell_command` / `shell_cwd`, and end with `hook_mapped_bounded`) and a
   `Render_Decision_Proc`. Reuse `permission_request_output` if the CLI uses the Claude/Codex
   `PermissionRequest` shape. Add an optional `Usage_Reader`.
3. Register the adapter in `HOOK_ADAPTERS` in [`hook.odin`](../src/ctl/extension/hook.odin). Do not copy
   the self-approve, timeout, retry or hello logic: `hook_adapter_run` already does that for every
   adapter.
4. Create `extensions/<provider>/` with the CLI's plugin manifest and `hooks/hooks.json`. Every command
   must be exactly `hook_command(<provider>)`, and the permission hook's timeout must exceed
   `PERMISSION_RELAY_TIMEOUT_MS + PERMISSION_SOCKET_MARGIN_MS` (the shipped files use 330 s).
5. Handle the new kind wherever host-side install, detect and cleanup switch on it:
   `bridge_extension_cleanup_argvs` and the install path in
   [`provider_extension_reconcile.odin`](../src/bridge/provider_extension_reconcile.odin), the install argv and
   manifest path (`bridge_provider_extension_build_install_args`, `bridge_provider_extension_read_manifest_version`)
   in [`provider_extension_install.odin`](../src/bridge/provider_extension_install.odin),
   [`provider_extension_detect.odin`](../src/bridge/provider_extension_detect.odin), and the
   `extension install` command in [`src/ctl/extension_cmds.odin`](../src/ctl/extension_cmds.odin).
6. Add the catalog `extension` JSON (detect argv, plugin id, `min_version`, `install_hint`,
   `capabilities`) in a migration, as
   [`113_antigravity_extension.sql`](../src/hub/repository/sqlite/migrations/113_antigravity_extension.sql)
   does.
7. Release sync: `scripts/release/stamp-provider-versions.py` stamps the extension manifests and appends
   an `NNN_extension_version_sync_<ver>.sql` migration for the providers in its `PROVIDERS` and
   `MANIFESTS` tuples. Add the new provider to both lists (and to its `WHERE provider IN (...)` SQL);
   otherwise its catalog `min_version` stops tracking releases. The flake copies all of `extensions/`
   into the bridge package automatically.

In ask mode, list a tool as ungated only when a real capture shows it is read-only (Antigravity:
`ANTIGRAVITY_UNGATED_TOOLS` in [`antigravity.odin`](../src/ctl/extension/antigravity.odin)). An unknown
tool must fail safe to asking.

### 3.5 New wire protocol: one driver

1. Add a value to `ACP_Protocol` and to `ACP_PROTOCOL_NAMES`, accept it in `acp_descriptor_shape_valid`,
   and return the new driver from `acp_protocol_driver`.
2. Write `src/bridge/acp_<name>_driver.odin` with an `ACP_Protocol_Driver` value. Describe the wire
   dialect in `rpc.codec` instead of adding protocol checks to the shared client. Keep turn and steering
   state in `state_key` / `state_load` / `state_save` / `state_delete`. Implement `can_steer` if the
   protocol needs a native turn id before it can steer, `launch_args` for protocol-only flags, and `usage`
   for the token notification.
3. If the protocol has its own model list, add a `Provider_Model_Probe` value and a case in
   `bridge_models_probe_command`.

`acp_codex_driver.odin` is the reference implementation.

### 3.6 Every kind: the catalog migration

1. Add the next free number:
   `src/hub/repository/sqlite/migrations/NNN_<provider>_provider.sql`. Look at the highest numbered file
   and also at open branches, because release sync migrations take numbers too.
2. Insert the `provider_catalog` row (including `transports`, `default_transport` and, for ACP,
   `acp_recipe`), at least one `provider_models` row, and a `provider_icons` row. Use
   `ON CONFLICT ... DO NOTHING`. Then replace `provider_catalog_meta` with the new etag.
   [`251_opencode_acp_provider.sql`](../src/hub/repository/sqlite/migrations/251_opencode_acp_provider.sql)
   is the template for an ACP-only System provider:

   ```sql
     '["acp"]', 'acp',
     '{"command":"opencode","args":["acp"],"env":{},"protocol_version":1,"adapter_package":"opencode","adapter_version":"1.19.6"}'
   ```

   The `acp_recipe` must match the compiled descriptor exactly: `acp_provider_recipe_valid` rejects
   anything else on both Hub and Bridge. A trigger rejects `acp` in `transports` without a recipe, and a
   `default_transport` that is not listed.
3. Register the file in three places in
   [`migrations.odin`](../src/hub/repository/sqlite/migrations.odin): a
   `MIGRATION_NNN_… :: #load("migrations/NNN_….sql", string)` constant, an entry in `migration_order`,
   and an `if name == "NNN_….sql" do return strings.clone(MIGRATION_NNN_…)` line in `migration_sql`.
4. Compute the etag with the release script's own functions (the result must equal what
   `test_provider_catalog_meta_etag_matches_canonical_body` derives):

   ```bash
   python3 - <<'EOF'
   import importlib.util, re
   from pathlib import Path
   spec = importlib.util.spec_from_file_location("stamp", "scripts/release/stamp-provider-versions.py")
   m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
   d = Path("src/hub/repository/sqlite/migrations")
   names = re.findall(r'"([^"]+\.sql)"', m.ORDER.search((d.parent / "migrations.odin").read_text())[4])
   print(m.catalog_etag(m.catalog_database(d, names)))
   EOF
   ```

5. Older bridges reject a catalog that contains an ACP row they have no descriptor for, and keep their
   cached copy until they update. Say so in the migration header, as `232_kiro_acp_provider.sql` does.

### 3.7 Every kind: the log symbol and context windows

- **Log symbol.** Append a value to `Bridge_Log_Sym` under the `// provider (appended)` group in
  [`src/contracts/bridge_log.odin`](../src/contracts/bridge_log.odin), and add its name to
  `BRIDGE_LOG_SYM_NAMES`. Append only: the existing values keep their numbers.
- **Context windows.** Add `{provider, model_regex, context_window}` rows to
  [`context_windows.json`](../src/bridge/context_windows.json) for model ids you can verify (first match
  wins; the regex is anchored to the whole id). Without rows the provider uses `default_window` (200 000),
  which Copilot and Kiro do by decision. `bridge_context_window_resolve` is the one resolver: user
  override > shipped config > default. A window the provider reports itself (`Ext_Usage.context_window`)
  replaces the config result but never a user override. `BRIDGE_EXT_TOKEN_DEFAULT_WINDOW` mirrors the
  default, and a test keeps the two in step.

### 3.8 Bootstrap files

The bridge writes `AGENTS.md` / `CLAUDE.md` into the run dir.

- **PTY:** the catalog `starter_prompt` and `bootstrap_file` decide what the agent reads. Keep the
  explicit read step (`keeps_bootstrap_read`) unless you have verified that the CLI loads the file itself.
- **ACP:** the first prompt carries `bootstrap_filename`, embedded as a `resource` when the agent
  advertises `embeddedContext`. Otherwise it is sent as a `resource_link`, but only when
  `bootstrap_resource_link` is set. If neither applies, the launch fails with `acp_bootstrap_unsupported`.
  Codex sends the file as `developerInstructions`.

## 4. What a provider gets for free

| Behaviour | Where |
| --- | --- |
| Detection without a bridge restart (G5): Node, npm, CLI version, package tree and probe receipt are computed live on every scan, Re-check, install and launch. Missing prerequisites come with the exact install command (R2). | [spec R2](specs/acp-runtime-transport.md#install-and-detect-policy-r2-2026-11-27), `acp_prerequisites.odin` |
| Per-profile transport with one resolver, a per-profile Runtime selector in Settings → Providers, and an instance override (R3) | `resolve_runtime_transport`, `classify_acp_profile_availability` |
| Queue by default. Notifications never interrupt and are delivered at a trusted idle (FIFO). | `bridge_runtime_effective_mode` |
| ACP message delivery: the runtime reads hub messages itself and sends the bodies inline in its prompt. Send now freezes the held messages as batch members (`Runtime_Send_Now.Members`). | `runtime_acp.odin`, `acp_delivery.odin`, [acp-send-now.md](acp-send-now.md) |
| PTY message delivery: never the body. One coalesced notice (`New messages — run './bin/ham-ctl chat read' to view them.`), and the agent's own `chat read` is the read evidence. | `pty_runtime_enqueue`, `bridge_pty_host_unread_notice` |
| PTY Send now = interrupt keys (Esc), notice, submit (Enter), idempotent per request id. PTY steer presses the interrupt keys only while the agent is busy, never at a trusted idle. | `pty_agent_send_now`, `pty_runtime_execute` (`Interrupt_If_Busy`) |
| Durable inbox: every queued input survives bridge and agent restarts | [`bridge_inbox.odin`](../src/bridge/bridge_inbox.odin), [`task_notice_queue.odin`](../src/bridge/task_notice_queue.odin) |
| Streamed output (G12): ACP assistant text, thoughts and plans stream to the UI live. The live segments are never stored as messages. Ordinary replies use `ham-ctl chat send`; voice turns automatically send their final assistant text through the same chat path. | [spec §9](specs/acp-runtime-transport.md#9-direct-input-and-streamed-assistant-chat) |
| Usage: ACP `usage_update` (`ACP_USAGE_SOURCE`), Codex token notifications, hook transcripts, or a tool-traffic estimate (`BRIDGE_EXT_ESTIMATE_SOURCE`) | `acp_driver_acp_usage`, [`extension_token_usage.odin`](../src/bridge/extension_token_usage.odin) |
| Permission relay to the UI as an agent blocker, with the native prompt kept as the fallback when no decision arrives | `relay_permission`, `extension_permission.odin` |

Voice clients send the transcript or typed body to `POST /api/v1/chats/{cid}/messages` as ordinary chat with
`metadata.voice.source` set to `call`, `typed`, or `voice_note`. The client seals any playback excerpt
in `metadata.voice.heard_until` like the body, or supplies a nonnegative character offset. This field
and `interrupted_reply_id` travel on the next user message only. The existing reply is never patched.
A client can stop generation with `POST /api/v1/agent-instances/{id}/turn/cancel` and a short `reason`.
If generation was still active, the stored ordinary text reply marks `metadata.voice.interrupted`.
The reply ID matches the first live segment's message ID.
If a Send now selection includes voice, each selected input gets its own turn in queue order.
Text-only selections still combine into one prompt.

## 5. Tests to add

Extend the existing files; do not start parallel test suites.

| Kind | Files |
| --- | --- |
| All | [`src/contracts/provider_descriptor_test.odin`](../src/contracts/provider_descriptor_test.odin) (shape, aliases, log symbol, version parse, config dir, traits); [`src/hub/repository/sqlite/provider_catalog_migration_test.odin`](../src/hub/repository/sqlite/provider_catalog_migration_test.odin) (registry/catalog agreement, etag); [`src/bridge/context_window_test.odin`](../src/bridge/context_window_test.odin) if you add windows |
| ACP | [`src/contracts/acp_provider_test.odin`](../src/contracts/acp_provider_test.odin) (shape, recipe binding, minimum version); [`src/bridge/acp_provider_test.odin`](../src/bridge/acp_provider_test.odin) (version detection, argv); [`src/hub/repository/sqlite/provider_transport_test.odin`](../src/hub/repository/sqlite/provider_transport_test.odin) (migrated row, transports, recipe); [`src/bridge/acp_adapter_test.odin`](../src/bridge/acp_adapter_test.odin) (fake probe runners such as `kiro_fake_runner`); [`src/bridge/provider_model_discovery_test.odin`](../src/bridge/provider_model_discovery_test.odin); [`tests/ui_provider_runtime_test.ts`](../tests/ui_provider_runtime_test.ts) |
| New protocol | [`src/bridge/acp_driver_test.odin`](../src/bridge/acp_driver_test.odin), [`src/bridge/acp_codex_driver_test.odin`](../src/bridge/acp_codex_driver_test.odin) as the model, [`src/bridge/acp_usage_test.odin`](../src/bridge/acp_usage_test.odin), [`src/bridge/acp_send_now_test.odin`](../src/bridge/acp_send_now_test.odin) |
| PTY | [`src/bridge/runtime_pty_test.odin`](../src/bridge/runtime_pty_test.odin) (key plans, `pty_delivery_resolve` layering) |
| Hooks | `src/ctl/extension/<provider>_adapter_test.odin` (see `antigravity_adapter_test.odin`) with real captured payloads under [`src/ctl/extension/testdata/`](../src/ctl/extension/testdata); add the provider's `hooks.json` to `test_hooks_json_commands_use_the_shared_env_guard` in [`hook_manifest_test.odin`](../src/ctl/extension/hook_manifest_test.odin); [`src/bridge/provider_extension_detect_test.odin`](../src/bridge/provider_extension_detect_test.odin) / `provider_extension_install_test.odin`; [`tests/ui_extension_badge_test.ts`](../tests/ui_extension_badge_test.ts) |

How to run them (inside `nix develop`):

```bash
scripts/dev-odin.sh test src/contracts           # binaries go under $HOME/.cache/heimdall-tests
scripts/dev-odin.sh test src/ctl/extension
scripts/dev-odin.sh test src/hub/repository/sqlite
scripts/dev-odin.sh test src/bridge -define:ODIN_TEST_THREADS=1 \
  -define:ODIN_TEST_NAMES=main.test_model_discovery_agy_ids_and_output_limits   # one test
node --test tests/ui_extension_badge_test.ts
scripts/check-provider-branches.sh               # G9: no provider/transport name branches
```

Never build test binaries under `/tmp` (see [AGENTS.md](../AGENTS.md#7-gotchas)). Bridge tests spawn real
children, so clean them up with the helpers.

## 6. Lifecycle and context (R7) and what is next

R7 is on `main`. A new provider gets this without extra code:

- **One start and one stop path.** `ensure_running` in
  [lifecycle.odin](../src/hub/service/agent/lifecycle.odin) takes a typed `Start_Reason`
  (`Unspecified` is refused). A restart keeps the instance's provider, profile, model and transport.
- **Context policy is a runtime method.** `Agent_Runtime` in
  [runtime_iface.odin](../src/bridge/runtime_iface.odin) declares `context_sources`, `compact` and
  `handoff_request`. A runtime that can compact (ACP: Claude `/compact`, Codex `thread/compact/start`)
  compacts at idle past `rollover_pct`; one that cannot (PTY) rolls over: it restarts a fresh session and
  the handoff arrives unread for the new run only. Each instance takes usage from exactly one source.
- **Reply origin.** Each agent reply records the user messages it answers; `ham-ctl chat send
  --reply-to <id>` overrides it.

R8 adds the G9 lint, `scripts/check-provider-branches.sh` (see the checklist below).

## 7. Reviewer checklist (any provider or runtime change)

- [ ] **G1 Intent over current behaviour.** The change follows the docs and plan, not an accident of
      today's code; obvious bugs nearby are fixed.
- [ ] **G2 We never install providers.** Only the minimum version is checked (System `pkg.version`), and
      the status reports it clearly. No install scripts, curl pipes or source builds.
- [ ] **G3 Only adapters are installed, and only published packages:** exact version plus SHA-512
      integrity, never a range, tag, git URL or tarball.
- [ ] **G4 Missing prerequisites print the exact install command**, and real diagnostics (redacted npm
      stderr, probe errors) reach the user.
- [ ] **G5 Detection never needs a bridge restart.** New state is computed on scan, Re-check or launch.
- [ ] **G6 Transport is per provider profile.** Nothing reintroduces a provider-wide transport.
- [ ] **G7 One path per piece of information** (provider list, binary path, version, transport,
      readiness, context window, config dir). No parallel resolver and no duplicated provider list (in
      Odin, TypeScript or SQL).
- [ ] **G8 One turn-based runtime interface.** Queue is the default, steer and send now are explicit, and
      notifications never interrupt.
- [ ] **G9 No provider or transport branching in shared code.** Differences are descriptor data or
      adapter/driver methods (`Agent_Runtime`, `ACP_Protocol_Driver`, `Hook_Adapter`,
      `Runtime_Transport_Capabilities`; in the UI, Hub-sent descriptor fields and the transport traits in
      [`runtimeTransport.ts`](../src/ui/api/runtimeTransport.ts)). `scripts/check-provider-branches.sh` (also
      `nix flake check`) enforces it: it fails on a provider id, alias, binary or ACP id, or `acp`/`pty`, compared as
      a string in shared Odin or UI code, reading the names from the registry. A file that exists for one provider
      or transport (an adapter, driver or descriptor table) and must compare its names goes in
      `scripts/provider-branches.allow` as an exact path with a reason (an entry that exempts nothing fails); never add to `scripts/provider-branches.exceptions`, which only shrinks. The lint is line-based, so it cannot see a name
      behind a named constant, a compare split across lines, map/Set lookups, regex literals, a case-insensitive
      compare (`equal_fold`) with a differently cased literal, or a branch swapped for another inside an exception
      file at the same count; reviewers still check those.
- [ ] **G10 Bots are agent instances.** No bot-specific branches in shared agent code (the bot migration is
      planned separately).
- [ ] **G11 Boy Scout, not scope creep.** Every behaviour change has a test.
- [ ] **G12 Agent output is streamed to the UI, never stored.** Replies go only through `chat send`.

Security (from R6):

- [ ] The hook self-approve rule is a **permission boundary**. Changes to `is_ham_ctl_command`,
      `HAM_CTL_AUTO_APPROVE_VERBS` or `HAM_CTL_CONNECTION_FLAGS` need a security review and tests.
- [ ] Never allowlist verbs that install or redirect: no `extension install` (it adds a marketplace whose
      hooks run arbitrary code), no `shell run|serve`, no `review post`, and no connection flags
      (`--bridge-endpoint`, `--agent-token`, `--as`, ...).
- [ ] Unquoted globs (`*`, `?`, `[`) are rejected (`ham_ctl_has_unquoted_glob`), and so are chaining,
      pipes, redirects, substitution and any `$` after the program.
- [ ] A new adapter sets `shell_command` / `shell_cwd` only for the provider's real shell tool and goes
      through `hook_adapter_run`, never its own approve path.

## 8. Known gaps

- Each provider needs its own `Bridge_Log_Sym` value (an enum change in contracts). A catalog-only slug
  logs as `other`.
- An ACP agent that sends no `usage_update` has no usage estimate.
- A PTY provider without hooks (Pi) has estimated usage only: the tool-traffic estimate scaled by
  `BRIDGE_EXT_ESTIMATE_MULTIPLIER`. Antigravity reports metrics but no context size, so it is estimated
  too.
- The Antigravity ask-mode allowlist is `view_file` only until real captures show other read-only tools.
- The profile editor stores one bridge secret, `api_key`: a second `secret` profile env field needs a new
  bridge config field (`profile_config_env_field`) as well as descriptor data.
