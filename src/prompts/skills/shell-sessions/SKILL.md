---
name: shell-sessions
description: Run, background, check, serve, read logs of and stop commands on your bridges with `ham-ctl shell`. Load before running any command that could take more than a moment, before `--bg`, `--bridge`, `status`, `serve`, `log`, `kill` or `set-port`, after a `shell_run` notice, or when a run misbehaves.
---

# Shell sessions (`ham-ctl shell`)

Use `ham-ctl shell` for any command that could take more than a moment, or when in doubt. Direct shell execution (Bash tool, os.execute, subprocess) is reserved ONLY for trivially fast read-only one-liners (a single grep, `wc -l`).

## The three kinds
The verb decides which you get. The retired spellings `interactive`, `command` and `agent` are REJECTED, not aliased. `shell run` is the only way an agent runs a command.

- **`run`**: one-shot command, output captured. **AGENT ONLY**, and the kind you want almost every time. **FOREGROUND by default: it BLOCKS until the command exits and prints the output inline.** No notification is sent (you already hold the result). **A run is NEVER moved to the background on its own, however long it takes.** Capped at 30 minutes. A run belongs to the bridge that executes it: its id is `run_<bridge>_<rand>`, nothing is stored on the Hub, and a run on your own bridge makes no Hub call at all.
- **`server`**: long-running process with captured output and an OPTIONAL port. Started by an agent or a user. Returns as soon as it is up. NOT subject to the 30-minute cap: use `serve` for anything expected to outlive that. Its id is `sh_...` and it carries a `preview_url`. A server session is still temporary: for something the user wants to keep, start, stop and open remotely, offer an app; for a repeatable operation, use or offer a project script (`apps-and-scripts`).
- **`shell`**: interactive terminal. **USER ONLY**; not available to you; no output capture.

## Commands
```bash
# Run a command and WAIT for it. Output is printed inline when it finishes:
# {run_id, status, exit_code, output, truncated} (over 200 lines -> the last 100).
ham-ctl shell run --cmd 'odin build src/bridge' --cwd ~/heimdall-agent-manager [--label <lbl>]

# On another of your bridges (relayed through the Hub; nothing is stored there).
ham-ctl shell run --cmd 'nix build' --cwd ~/proj --bridge <bridge_id>

# Background it explicitly: returns {run_id, status: running} AT ONCE; a notice arrives when it ends.
ham-ctl shell run --cmd 'long-running-thing' --cwd ~/proj --bg

# Check a run without reading its output: status, pid, elapsed_ms / execution_time_ms, exit_code, output_size_bytes.
ham-ctl shell status <run_id>

# Read a run's output: the last N lines (default 100), or page from the head. Never poll this in a loop.
ham-ctl shell log <run_id> [--tail N]
ham-ctl shell log <run_id> [--offset N] [--limit N] [--grep <pattern>]

# The runs you started, on every bridge, newest first.
ham-ctl shell list [--limit N]

# Stop a run (SIGTERM, then SIGKILL after a grace period).
ham-ctl shell kill <run_id>

# Start a long-running process. --port is OPTIONAL; with one it becomes reachable.
ham-ctl shell serve --cmd 'npm run dev' --port 5173 [--cwd <dir>] [--label <lbl>] [--bridge <bridge_id>]
```
A `run_...` id names the bridge that owns the run, so `status`, `log` and `kill` never take `--bridge`; only `run` does.

## Rules
- A foreground `run` blocks and does NOT notify; a `--bg` run returns immediately and DOES notify on completion. Nothing in between happens automatically.
- Interrupting a foreground `run` (Ctrl-C, a tool timeout, you being stopped) does not stop it. The bridge sees its waiter leave and turns it into a background run: it keeps going and its end arrives as a notice, as for `--bg`. Reach it with `shell status|log|kill <run_id>`.
- Run status is one of `running`, `exited`, `killed`, `timed_out` (the 30-minute cap), `failed`, or `failed_bridge_restart` (the run's bridge restarted mid-run and nobody saw how it ended; the partial output is still readable).
- Run output is kept 5 days on the run's bridge; after that `shell log` answers `output_reclaimed`.
- Two live sessions cannot hold the same port on one bridge; the second is refused and names the holder. A portless server is valid and simply exposes nothing.
- **`--cwd`**: if omitted, the command inherits the bridge service's working directory (typically `$HOME`), **NOT** the project directory. For build and test commands pass `--cwd <project-dir>` or prefix `cd <project-dir> &&`. `--cwd` may start with `~`. A `--cwd` that does not exist or is not a directory is REJECTED before the command runs and the error names the path; it is never silently replaced.

## Recovering a background or interrupted run
Each `--bg` or interrupted run sends you exactly one notice (`shell_run`) when it ends. It is written to disk before it is sent and re-sent until delivered. For a run on another bridge the Hub routes it durably to **your** bridge and retries while that bridge is offline; if your user stopped you, the notice does not start you, it waits for your next start. The notice names the run id, status and exit code; the output stays on the run's bridge. On a notice, after a restart, or whenever you lost track:
```bash
ham-ctl shell list                       # your runs: run_id, target_bridge_id, cmd_preview, mode, last_status, exit_code
ham-ctl shell status <run_id>            # current state, asked of the run's bridge
ham-ctl shell log <run_id> --tail 100    # its output
```
`shell list` reads a ledger on your own bridge, so it answers while a target bridge is offline and survives your restarts. Entries are kept 5 days (at most 256). A run on another bridge that gave no word for 45 minutes is listed as `unreachable_expired`; if `shell status` cannot reach that bridge, re-run the command elsewhere or ask the user about the bridge.

## Other verbs
- `shell list` with no flag lists your runs (no flag is required). `shell list --sessions`, or any session filter, lists the **server and terminal sessions** you own instead: `shell list [--sessions] [--bridge <id>] [--project <id>] [--chain <id>] [--status <s>] [--limit N] [--cursor <c>]`. Filters are AND-ed; `--status` takes a concrete status or the groups `live` | `finished`. The CLI prints the hub's JSON as is: session objects with `session_id`, `kind`, `label`, `status`, `pid`, `server_port`, plus `preview_url` when a port is declared. `shell show <session_id>` (or `shell status <session_id>`) shows one session and its Preview URL.
- `shell log <session_id> [--offset N] [--limit N] [--grep <pattern>]`: a session's output, `{lines, truncated, total_lines}`. `--offset` skips lines from the HEAD and `--limit` caps how many come back; `--tail` is for runs only.
- `shell kill <session_id>`: terminate a session. Reliable while its bridge is offline: the reply's `outcome` is `delivered` (being killed now) or `queued` (applied on reconnect).
- `shell start --bridge <id> [--kind shell|server] [--cmd <cmd>] [--cwd <dir>] [--label <lbl>] [--port <n>] [--project <id>] [--chain <id>]`: launch a session explicitly; returns `{session_id, status, pid}`. Scope is per kind: `server` needs `--chain`, `shell` needs neither. `--port` declares the port the process binds and is what makes a session reachable over HTTP, whatever its kind. Prefer `shell run` / `shell serve`.
- `shell capture <session_id>`: snapshot of the current terminal screen.
- `shell signal <session_id> --signal <int>`: send a POSIX signal (2 = SIGINT).
- `shell restart <session_id>`: stop then start; returns `{session_id, pid, status}`.
- `shell set-port <session_id> --port <n> | --clear`: declare (or clear) the port of a session that is ALREADY running (for example you opened an interactive terminal, then started a server in it). Effective immediately on both access paths (the preview and the Bridge-local proxy), with no restart. `--port 0` and `--clear` are the same. Refused with 409 on a session that has exited, 404 on one you do not own. Returns the updated session.

## What the user sees
A `run` has no UI surface: the user does not see it, so report what matters from its output yourself. A server or terminal session shows two surfaces, both live: **stdout** (any session, no port needed; the user sees it in the session pane, you read the same stream with `shell log`) and, for a session with a declared port, a **preview** in the browser, tunnelled so no inbound port is opened. To hand the user a web UI, follow `heimdall-preview-setup`.

## Calling a server session from this host
A `server` session with a declared port is reachable through the Bridge's local endpoint, with no inbound port, no user token and no browser session. Send a loopback `Host` (curl does this for `127.0.0.1` and `--unix-socket`). On Linux/macOS use the unix socket in `$HEIMDALL_BRIDGE_ENDPOINT`: the Bridge identifies you from your process, with no token (TCP is refused there). On Windows send your agent token in `X-Heimdall-Agent-Token` (stripped before relaying):
```
http://127.0.0.1:<local_endpoint_port>/proxy/<session_id>/<path>
```
The Bridge relays over its Hub WebSocket to the Bridge that owns the session, which dials `127.0.0.1:<declared port>`; method, path, query string and body are forwarded. Find the local endpoint port (TCP fallback, default `49324`) with `bridge list --scope configured` → `{"local_endpoint_port": 49324}`; the unix socket path is in `$HEIMDALL_BRIDGE_ENDPOINT` (`unix:/path/to/bridge.sock`).

```bash
ham-ctl shell start --bridge brg_abc --kind server --port 8000 \
  --cwd /srv/site --cmd 'python3 -m http.server 8000 --bind 127.0.0.1'   # -> {"session_id":"sh_123",...}
curl --unix-socket "${HEIMDALL_BRIDGE_ENDPOINT#unix:}" http://localhost/proxy/sh_123/index.html   # Linux/macOS
ham-ctl shell set-port sh_456 --port 3000 && curl --unix-socket "${HEIMDALL_BRIDGE_ENDPOINT#unix:}" http://localhost/proxy/sh_456/   # port declared later
curl -H "X-Heimdall-Agent-Token: $HEIMDALL_AGENT_TOKEN" http://127.0.0.1:49324/proxy/sh_123/index.html   # Windows (TCP)
```
The target must be `status=running`, have a declared port and be owned by you; any session kind qualifies. Request bodies up to **64 MiB** (67,108,864 bytes) are streamed with bounded memory and must carry `Content-Length`; responses have no size limit. Throughput is far below a direct connection (tens of MB take tens of seconds), so compress large payloads. Refusals are JSON `{"error":"<reason>"}`:

| status | reason | meaning |
| --- | --- | --- |
| 401 | `unidentified_caller` | Linux/macOS: not a live agent's process, or not over the unix socket |
| 401 | `missing_agent_token` / `invalid_agent_token` | Windows: no `X-Heimdall-Agent-Token`, or not a live agent token on this Bridge |
| 403 | `forbidden_host` | `Host` is not `127.0.0.1`, `localhost` or `[::1]` (a browser page cannot use this path) |
| 404 | `session_not_found` | no such session, or it is not yours |
| 409 | `session_not_running` | session has exited |
| 409 | `no_server_port` | no port declared: use `shell set-port` |
| 403 | `cross_owner` | belongs to another user |
| 503 | `unavailable` | Bridge cannot reach the Hub |
| 413 | `request_body_too_large` | `Content-Length` over 64 MiB (refused at once, before anything reaches the Hub) |
| 411 | `request_body_chunked` | chunked request body (also refused before anything reaches the Hub); send `Content-Length` instead |
| 504 | `upload_stalled` | the Bridge lost its Hub connection mid-upload (nothing drained for 30 s) |

A caller with a live agent token acts with the Bridge owner's authority; the path is disabled by `--no-local-proxy` or `[bridge] local_proxy_enabled=false`.
