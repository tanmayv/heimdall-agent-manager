# Documentation index

Curated index of everything under `docs/`. Start with `../AGENTS.md` for the contributor guide, then use this page to find deeper material.

For local development, see [editor-setup.md](editor-setup.md) for native toolchains,
OLS collections, package test commands, and Neovim debugging.

Groups:

1. [Current reference](#current-reference): how things work today.
2. [Design plans](#design-plans): proposals, partly or fully implemented.
3. [Implementation records](#implementation-records): point-in-time implementation reports.
4. [Data and fixtures](#data-and-fixtures): `json` schemas and tokens.

> **Task engine:** the current engine is `src/hub/service/taskv2` (spec and status: [plans/task-system-v2.md](plans/task-system-v2.md)).

## Current reference

### Architecture and contributor deep-dives

- [README.md](README.md): this index of everything under `docs/`.
- [architecture.md](architecture.md): verified architecture walkthrough of the hub, bridge, CLI and UI.
- [ui-debug-ids.md](ui-debug-ids.md): the UI debug-id conventions, extracted from AGENTS.md.
- [socket-lifetime.md](socket-lifetime.md): socket lifetime rules, extracted from AGENTS.md.
- [dev-preview.md](dev-preview.md): running a local dev preview, extracted from AGENTS.md.
- [runtime-registry.md](runtime-registry.md): how the hub keeps connection-scoped runtime state (connection generations, mutexes, instance lifecycle) bounded.
- [context-rollover-recovery.md](context-rollover-recovery.md): unique handoff identities, safe-idle restart and bounded notification recovery.
- [reference/heimdall_memory_system_and_bootstrap.md](reference/heimdall_memory_system_and_bootstrap.md): the federated memory system and agent run-dir bootstrap across hub, bridge and `ham-ctl`.
- [reference/skills-catalog.md](reference/skills-catalog.md): the skill catalog, install scopes, sealing rule, delivery, id-only usage capture and the REST, `ham-ctl`, MCP and search surfaces.
- [recall.md](recall.md): Bridge-local evaluation, measured baselines, and the offline fixture runner.
- [reference/db-telemetry.md](reference/db-telemetry.md): hub DB latency and lock-contention telemetry (phase 1): configuration, metrics and call-site attribution.
- [retention.md](retention.md): the shared retention worker, the cards policy, its off switch and metrics, and the operator procedure for the first cleanup.
- [reference/scale-harness.md](reference/scale-harness.md): opt-in task engine load harness (Scale H) and the opt-in lock-wait profile.
- [reference/attention-refresh.md](reference/attention-refresh.md): changed-card events and reads, the changed-only recheck, the live card index and the load test (plan A6).
- [reference/task-placement-failures.md](reference/task-placement-failures.md): native placement-failure snapshots stored in `task_attempt_facets` (REQ-PLACE-1).
- [reference/recall-pending-requests.md](reference/recall-pending-requests.md): recall your own pending task submission, action card, or chat question controls.
- [reference/attention-card-delete.md](reference/attention-card-delete.md): deleting a card, its stale checks, when it returns, and the removal of Snooze.
- [reference/task-placement-recovery.md](reference/task-placement-recovery.md): the `task_placement` attention cards and recovery APIs built on placement-failure snapshots (REQ-PLACE-2/3).
- [plans/task-system-v2.md](plans/task-system-v2.md): Task System v2 specification and implementation status; the current task engine.
- [task-coordinator-controls.md](task-coordinator-controls.md): non-expiring task claims, cancellation and safe ownership transfer.
- [fleet-management.md](fleet-management.md): shared bridge runtime defaults/agent overrides, Apply/preview/status/retry, Home Fleet and chain staffing compatibility.
- [multi-question-messages.md](multi-question-messages.md): version 1 multi-question message form and the agent CLI JSON format.
- [app-grants.md](app-grants.md): standing app grants (Apps & Scripts): sending, storing, commits and limits.
- [app-runs.md](app-runs.md): app and script runs: intent and reconciler, health and restarts, script inputs, limits.
- [apps-api.md](apps-api.md): Apps & Scripts REST API and `ham-ctl app`: access, routes, versions and update detection, grants.
- [app-gateway.md](app-gateway.md): the app gateway: hosts and labels, sign-in, what reaches an app, isolation from the Hub.
- [app-links.md](app-links.md): secret links to apps: rules, limits, API, agent requests
- [app-data.md](app-data.md): app secrets (sealed, versioned, reused by reference) and volumes (pinned, one writer, deletion).
- [html-bundle-artifacts.md](html-bundle-artifacts.md): publishing multi-page static HTML bundles as artifacts and viewing them in an isolated iframe.
- [quoted-context.md](quoted-context.md): the Quote feature that attaches selected message text to a coordinator message.

### Transport and streaming

- [pane-transport.md](pane-transport.md): bounded pane transport, Phase 1 wire contract and recovery bounds.
- [plans/pty-streaming-binary-wire.md](plans/pty-streaming-binary-wire.md): PTY streaming binary wire format and network optimizations, as implemented (hub↔bridge protocol 2).
- [ephemeral-tool-activity.md](ephemeral-tool-activity.md): the summary-only, demand-driven tool activity stream.
- [transient-extension-signals.md](transient-extension-signals.md): how provider extension signals are reduced locally and never queue immediate status pushes.
- [bounded-action-recovery.md](bounded-action-recovery.md): bounded retry contract and startup recovery for action synchronization.

### Auth, accounts and billing

- [auth-oidc.md](auth-oidc.md): OIDC-only user authentication (session cookie for web, bearer token for native apps).
- [account-billing.md](account-billing.md): subscriptions, entitlements and Paddle integration, with configuration variables.
- [telemetry.md](telemetry.md): what Heimdall collects (product analytics and bridge telemetry), the Settings → Telemetry switches and their defaults (off).
- [analytics.md](analytics.md): PostHog funnel events for the marketing site and the app.

### MCP

- [mcp-capabilities.md](mcp-capabilities.md): the permission-filtered MCP capability catalog.
- [mcp-delegated-oauth.md](mcp-delegated-oauth.md): delegated MCP OAuth (U1): device-signed consent and sealed credentials.
- [mcp-hosted-vault.md](mcp-hosted-vault.md): hosted vault reads and epoch delivery (U2) for opted-in MCP grants.
- [task-prose-vault.md](task-prose-vault.md): sealed task briefs and handoffs, and the Bridge re-seal command for legacy rows.
- [mcp-remote-control.md](mcp-remote-control.md): the remote MCP chain-control tools.
- [mcp-acceptance.md](mcp-acceptance.md): the end-to-end MCP task offload acceptance harness.

### Bridge, install and providers

- [bridge-setup-progress.md](bridge-setup-progress.md): the `ham-bridge` `setup --json-progress`, `status --json` and `list --json` lifecycle CLI.
- [specs/bridge-supervisor-engine.md](specs/bridge-supervisor-engine.md): bridge update engine spec (launcher, supervisor, journal, pointers, agent gate, crash recovery); spec for Phase 1, not implemented.
- [specs/event-rules-v2.md](specs/event-rules-v2.md): Event rules v2 spec (envelope v2, filter operators, memory and webhook sources, per-target batched delivery); spec for review, not implemented.
- [bridge-multi-account.md](bridge-multi-account.md): several accounts on one machine, each with its own bridge profile.
- [bridge-retirement.md](bridge-retirement.md): how the bridge parks Hub traffic on sunset or credential revocation.
- [adding-a-provider.md](adding-a-provider.md): how to add a coding-agent provider (registry, ACP recipe, catalog migration, PTY key data, hook adapter) and the provider/runtime reviewer checklist.
- [provider-profiles.md](provider-profiles.md): provider profiles and isolated local homes.
- [release-targets.md](release-targets.md): release workflow targets and the optional Intel macOS build.
- [release-signing.md](release-signing.md): the minisign-signed release manifest, the protected signing key, and key rotation.

### Desktop app

- [desktop-auth.md](desktop-auth.md): Electron hosted-UI login and effective UI URL resolution.
- [desktop_auto_updates.md](desktop_auto_updates.md): desktop app updates, separate from bridge updates.
- [desktop-notifications.md](desktop-notifications.md): native desktop notifications and their privacy rules.
- [desktop-window-chrome.md](desktop-window-chrome.md): macOS and Windows window chrome behavior.

### Design system

- [design-system/README.md](design-system/README.md): overview of the Ninjy design system and where tokens, components and brand assets live.
- [design-system/migration.md](design-system/migration.md): mapping from old screen and token values to the system's tokens.
- Component guidelines (props and usage rules for each `@ui` component):
  - [Alert](design-system/components/Alert.md): inline banner tied to nearby content.
  - [Badge](design-system/components/Badge.md): inert metadata such as a count, tag or kind.
  - [Button](design-system/components/Button.md): the one labelled action, with variants and sizes.
  - [Checkbox](design-system/components/Checkbox.md): boolean form field.
  - [Combobox](design-system/components/Combobox.md): searchable single or multi picker for long lists.
  - [EmptyState](design-system/components/EmptyState.md): "nothing here yet" and "no matches" states.
  - [FormField](design-system/components/FormField.md): label, control, hint and error wiring.
  - [Icon](design-system/components/Icon.md): the app's monochrome glyph set.
  - [IconButton](design-system/components/IconButton.md): icon-only action.
  - [Input](design-system/components/Input.md): single-line text input.
  - [Kbd](design-system/components/Kbd.md): keyboard-key hint.
  - [Link](design-system/components/Link.md): navigation text.
  - [Menu](design-system/components/Menu.md): popover list of actions from a trigger.
  - [Modal](design-system/components/Modal.md): focus-managed centred dialog.
  - [PageShell](design-system/components/PageShell.md): the frame every route renders into.
  - [Panel](design-system/components/Panel.md): the content container and card.
  - [Radio](design-system/components/Radio.md): one choice of a few, all visible.
  - [Select](design-system/components/Select.md): one value from a short list.
  - [Spinner](design-system/components/Spinner.md): the indeterminate loading glyph.
  - [StatusDot](design-system/components/StatusDot.md): liveness dot.
  - [StatusPill](design-system/components/StatusPill.md): labelled state such as Running or Offline.
  - [Text](design-system/components/Text.md): all typography through one `role`.
  - [Textarea](design-system/components/Textarea.md): multi-line text input.
  - [Toast](design-system/components/Toast.md): transient notification card.
  - [Toggle](design-system/components/Toggle.md): switch for settings that apply immediately.

## Design plans

Proposals and implementation plans. Check each document's `Status:` line: some are implemented and some are proposed only. The code is authoritative.

- [plans/mcp-work-recording.md](plans/mcp-work-recording.md): how agents outside Ninjy record their work over MCP: audit, edge cases and the `work.start` and `work.finish` tools.
- [plans/passwordless-vault.md](plans/passwordless-vault.md): passwordless vault with per-device keys and one approval flow.

## Implementation records

Point-in-time implementation reports. File paths and commit ids reflect the snapshot they name.

- [bridges-settings-implementation.md](bridges-settings-implementation.md): Bridges settings implementation record.
- [provider-settings-implementation.md](provider-settings-implementation.md): bridge-first provider settings implementation record.

## Data and fixtures

Schemas and tokens referenced by the documents above (`json`):

- [tool-activity-live.schema.json](tool-activity-live.schema.json): JSON Schema for the tool activity stream messages in [ephemeral-tool-activity.md](ephemeral-tool-activity.md).
- [design-system/tokens.json](design-system/tokens.json): the machine-readable design token set.
