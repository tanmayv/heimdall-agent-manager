# Shared browser sessions

A **browser session** is one tab in the bridge's shared Chromium (headless
unless `[bridge] browser_headless = false`; the
browser on the bridge profile, see [browser-profile.md](browser-profile.md)).
The bridge owns the tab and drives it over CDP. People watch and use it from
the Heimdall UI. Agents read it at any time and take control when nobody else
holds it. The Hub relays between viewers and the bridge.

The contracts live in `src/contracts/browser_session.odin`; the bridge side in
`src/bridge/browser_session.odin`, with control in
`src/bridge/browser_control.odin` and the agent CDP proxy in
`src/bridge/browser_cdp_proxy.odin`. `ham-ctl stream share` shares an agent's
existing tab as a browser session (see Shared agent tabs), and `ham-ctl
browser` gives agents commands for sessions without raw CDP (see Agent
browser commands, `src/bridge/browser_agent.odin`); the frame and input wire
formats come from `src/contracts/stream.odin`.

## Lifecycle

```mermaid
sequenceDiagram
  participant V as Viewer (UI)
  participant H as Hub
  participant B as Bridge
  participant C as Chromium
  V->>H: open url
  H->>B: browser_open
  B->>C: attach (identity check) or launch
  B->>C: Target.createTarget + attach + Page.enable
  B-->>H: browser_command_result ok
  B-->>H: browser_session_announce, browser_tab_state
  V->>H: navigate / back / forward / reload
  H->>B: browser_navigate / browser_history
  B-->>H: browser_command_result, browser_tab_state
  H->>B: browser_close
  B->>C: Target.closeTarget
  B-->>H: browser_command_result ok, browser_session_ended (closed)
```

- The Hub allocates `session_id` (32 lowercase hex) and a `command_id` per
  command. Every command gets exactly one `browser_command_result`.
- The bridge accepts `browser_open` only for its enrolled owner and at most
  `BROWSER_MAX_SESSIONS_PER_BRIDGE` (8) sessions.
- Each session tab opens in its own window, and its page is 1280x800
  (`BROWSER_DEFAULT_WIDTH`/`_HEIGHT`). `Target.createTarget` sizes the window's
  outer bounds, which left the page 1280x600, so the bridge then sizes the
  content area with `Browser.getWindowForTarget` and `Browser.setContentsSize`.
  A browser without `Browser.setContentsSize` keeps the smaller page (logged);
  input and the agent cursor follow the actual layout metrics either way.
- Sessions survive a Hub reconnect. After each connect the bridge sends
  `browser_session_announce`, the current `browser_tab_state` and the current
  `browser_control_state` for every live session, so the Hub can rebuild its
  registry. A viewer holder of control does not survive the disconnect (see
  Control).
- Sessions survive a bridge restart (see Bridge restart below): the
  restarted bridge takes their tabs back and announces them again; until it
  has, agents cannot drive those tabs.
- A session ends with `browser_session_ended` when it is closed, its tab is
  closed outside Heimdall (`tab_closed`), the browser goes away
  (`browser_exited`) or CDP fails (`source_error`). `instance_ended` ends an
  agent's session (a shared tab or one opened with `ham-ctl browser open`)
  when the agent instance stops. A failed open ends with its failed result
  only.
- When a session ends for any reason other than its tab closing, the bridge
  closes the tab, over a fresh verified connection if the session's own
  connection broke, so no unowned tabs pile up in the shared browser.

## Bridge restart

The shared browser runs under `ham-pty-host` (docs/hosted-processes.md,
"Shared browser"), so it outlives a bridge restart. Its sessions do too,
through the **session ledger** (`browser_session_ledger.odin`,
`<data_dir>/hosted/browser-sessions.json`): session id, tab target, owner,
agent instance and run, holder, and whether the tab is an agent's own shared
tab. Desktop sessions are not recorded (their pages are the desktop app's).

- **Written** when a session's tab exists (right after `Target.createTarget`,
  before the session opens), and after the next hub drain on a holder change
  or the session's end.
- **Loaded** at bridge start, before the Hub runtime dials and before the CDP
  proxy serves. Every recorded tab is **pending** from then on.
- **Fail closed.** `browser_agent_command_check` refuses gated agent input
  (`Input.*`, navigation, closing) to a pending tab, whoever held it before the
  restart. Reads still pass.
- **Taken back** on Hub connect. `Target.getTargets` on the session's browser
  decides each pending tab:

  | Tab | Outcome |
  |---|---|
  | still there, same owner | re-adopted: a session attached to that tab (not a new one), owner, instance and holder restored, announced again. It stays pending until the session opened. |
  | still there, can't be owned here (the bridge has another owner now, no free slot) | closed if Heimdall opened it; let go if it is an agent's own shared tab (never closed) |
  | gone | dropped |
  | the bridge's enrolled owner cannot be read (keystore not readable yet, enrollment not committed) | stays pending; an unknown owner never closes a tab |
  | browser slow, foreign, or absent while its daemon entry lives | stays pending; tried again with backoff (and on the next Hub connect) |

- **Holder changes** are written right after the Hub message that made them
  (a person taking control is on disk before the next message is handled).
- **An unreadable ledger** (it exists but does not parse) is renamed to
  `browser-sessions.json.unreadable-<unix time>` and logged as an ERROR; the
  bridge starts without it, so that run's tabs are not protected from agents.
  Refusing every tab instead would block agents' own tabs with nothing that
  could ever tell them apart again. Writes are atomic, so this needs a damaged
  disk or a hand edit.

- **A restored viewer holder** means a person had the tab. Control stays theirs
  until a viewer attaches again, after which the usual rule applies (the last
  viewer leaving hands control back). If nobody comes back within 2 minutes
  (`BROWSER_RESTORED_VIEWER_GRACE`), control is released.
- Agent sessions (`ham-ctl browser open`) and shared agent tabs are restored
  with their instance and run; `stream_share_sweep` ends them as usual once
  that run is gone. The sweep judges nothing before the first hosted pass
  completed (`hosted_gate_open()`, REQ-HP-9): only the hosted agent pass gives
  a surviving agent its runtime state back, and the take-back above can
  restore that agent's session first. Sessions of agents that did not survive
  end on the first hub-loop turn after the pass.
- While tabs are pending or being restored, `browser_shared_users` counts them,
  so mode settling never closes the browser they live in.

## Starting the shared browser

The browser listens on a **private** loopback debugging port derived from the
profile (`browser_private_port`), distinct from the agent port
`HEIMDALL_BROWSER_CDP_PORT`. The agent port belongs to the bridge's CDP proxy
(see Agents and the CDP proxy). Agents are not given the private port, but
that is a convention, not isolation (see the limits there).

On the first `browser_open` (or the first agent connection to the proxy), the
bridge connects to the private port. If something listens there, it
attaches only after the browser's command line shows exactly the bridge
profile as `--user-data-dir`; a listener for any other profile is refused
(`browser_unavailable`). The command line comes from
`Browser.getBrowserCommandLine` when the browser answers it (only browsers
started with `--enable-automation` do, such as one launched by an older
bridge) and otherwise from `SystemInfo.getInfo`'s `commandLine` string, where
the profile must be followed by a space or the end (Windows may quote it);
see `stream_cdp_verified` in `src/bridge/stream_source_cdp.odin`. If nothing
listens, it launches Chromium with the documented flags (`--headless=new`
unless headed, `--no-first-run`, `--no-default-browser-check`, loopback
debugging address, the private port and the profile directory) and waits up
to 15 seconds for the verified endpoint.

The launch has no `--enable-automation`: that flag sets `navigator.webdriver`
to `true` and shows the automation infobar, and sign-in pages such as
Google's refuse such a browser. Nothing overrides the user agent or client
hints. Agents, viewers and the bridge drive the browser over the debugging
port alone (the CDP proxy, screencast frames, input and control gating need
nothing more).

`[bridge] browser_headless` (default `true`) chooses the launch mode. With
`false` the browser opens a window, and its user agent says `Chrome/<major>`
rather than `HeadlessChrome/<major>`. That needs a display in the bridge's
environment. New tabs still get a 1280x800 content area
(`Browser.setContentsSize`). The setting is read when the bridge starts.
A verified shared browser already running in the configured mode is reused
as it is. One in the other mode (launched before the setting changed) is
detected from its user agent (`Browser.getVersion`: `HeadlessChrome` means
headless; the command line is withheld without `--enable-automation`). When
nothing uses it, the next session open or agent connection closes it with
`Browser.close`, waits for its port and profile lock to be released, and
relaunches it in the configured mode, logging why. While a shared session is
attached to it or an agent holds a CDP WebSocket through the proxy, it is
kept and reused, and the bridge logs once that the mode changes after they
end; one-shot agent HTTP requests (`/json/*`) do not count as use. See
`browser_ensure` and `browser_settle_mode` in `src/bridge/browser_session.odin`.

```toml
[bridge]
browser_headless = false
```

Shared sessions never run in a browser listening on the agent port, which
agents would reach without the proxy's control checks. If a verified browser
of the bridge profile listens there (one an agent launched before the proxy
existed), the next session open closes it with `Browser.close`, waits up to
10 seconds for the port to be released and relaunches the browser on the
private port; the proxy, which retries binding every second, then takes the
agent port. Agents connected to the old browser lose that connection once and
reconnect on the same port, now through the proxy; the profile (cookies,
logins) is unchanged. If that browser cannot be closed, the open fails with
`browser_unavailable`. A foreign browser on the agent port is never touched;
the proxy logs that it cannot bind. A browser of the bridge profile on any
other port (its `DevToolsActivePort`) is verified and used where it is.

Binary order:

1. `[bridge] browser_binary` in the bridge config. If set but missing, the
   open fails; the bridge does not fall back to another browser.
2. `chromium`, `chromium-browser`, `google-chrome`, `google-chrome-stable` or
   `chrome` on `PATH`.
3. On Linux, the newest `~/.cache/ms-playwright/chromium-<rev>/chrome-linux*/chrome`.

With no binary the open fails with `browser_unavailable` and the bridge log
says what to set. The launched browser keeps running after the session ends
and, outside a service manager that stops the bridge's whole process group,
after the bridge stops; agents share it. Launches are serialized, so two
first opens do not start two browsers.

### Enabling the shared browser (Linux, macOS, Windows)

The person's whole job is to install a Chromium-based browser (if none is
installed) and tell the bridge where it is. The path is saved live from the
UI; nobody edits `config.toml` or restarts the bridge.

Where to set it:

- **Settings -> Bridges, on the bridge's page: Shared browser.** A status pill says
  `Ready` (the bridge has a browser; the resolved path and whether it is
  `Configured` or `Auto-detected` are shown), `Not found` (with the bridge's
  reason), `Offline` or `Unavailable` (the bridge did not answer, or is too
  old for this setting). The **Browser executable path** field saves the path
  (**Save path**); **Use auto-detect** clears a saved path. A collapsible
  **Install and find the path** section shows the steps for the bridge's OS
  and opens by itself while the browser is `Not found`.
- **The Browser tab's setup card.** When opening a page, or switching a
  desktop view back to the stream, fails with `browser_unavailable` ("The
  shared browser is not available on this bridge."), the tab shows the steps
  inline. Segmented tabs (Linux, macOS, Windows) start on the bridge's own OS
  (`machine_os` from `GET /api/v1/browser/bridges`; Linux when the Hub does
  not report one), each with **Install a browser** and **Find the executable
  path** (every command and path has a copy button). Below them the same
  **Browser executable path** field saves the path on that bridge, so the
  person can press Open again without leaving the tab. The card links to the
  bridge's page in Settings.

The steps come from `src/ui/components/browser/browserSetupGuide.ts`
(shared pieces in `BrowserSetupSteps.tsx`; the Settings section is
`src/ui/components/settings/BridgeBrowserSettings.tsx`); keep them and this
section in step.

| | Linux | macOS | Windows |
| --- | --- | --- | --- |
| Install | `sudo apt install chromium` (Debian, Ubuntu), `sudo dnf install chromium` (Fedora), `nix profile install nixpkgs#chromium` (NixOS), or `npx playwright install chromium` (to `~/.cache/ms-playwright`) | `brew install --cask google-chrome` or `brew install --cask chromium` | `winget install Google.Chrome` or `winget install Microsoft.Edge` |
| Find the path | `which chromium \|\| which chromium-browser \|\| which google-chrome`, or `ls ~/.cache/ms-playwright/chromium-*/chrome-linux*/chrome` | `/Applications/Google Chrome.app/Contents/MacOS/Google Chrome` or `/Applications/Chromium.app/Contents/MacOS/Chromium` (Finder: Show Package Contents, Contents/MacOS) | `C:\Program Files\Google\Chrome\Application\chrome.exe`, `C:\Program Files (x86)\Microsoft\Edge\Application\msedge.exe`, `where chrome`, or a shortcut's Properties -> Target |

The field trims the value and drops the double quotes Windows' "Copy as path"
and a shortcut's Target add, so a pasted path works as is.

How a save works: the UI calls `PUT /api/v1/bridges/{id}/browser` with
`{"browser_binary": "<path>"}` (`""` returns to auto-detection);
`GET /api/v1/bridges/{id}/browser` reads the current state. The Hub relays
`browser_config` to the bridge over its WebSocket. Both reply
`{ok, error?, configured_binary, resolved_binary, available, source, problem}`
with `source` one of `configured`, `auto` or `none`. The bridge checks the
path before saving and answers HTTP 400 with its reason when it is missing or
not usable; the field shows that reason. HTTP 409, 503 or 504 mean the bridge
is offline or older than this setting; the UI says so instead of failing.
An older bridge answers `browser_config` with an `unknown_command` error that
carries no command id, so the Hub waits its full 10 s timeout and returns 504:
on such a bridge the Save spinner runs about 10 s before that message shows.
A save applies the next time the bridge starts the shared browser; a browser
that is already running is left alone.

Persisted backing config: the bridge stores the path as `browser_binary`
under `[bridge]` in its `config.toml` (rewriting only that key), so it
survives restarts. Setting it there by hand still works, and needs a bridge
restart to take effect:

```toml
# Windows paths are written with forward slashes, which every bridge build reads
[bridge]
browser_binary = "C:/Program Files/Google/Chrome/Application/chrome.exe"
```

If a browser is installed and the open still fails:

- Check the bridge log (its standard error) for lines starting with
  `bridge browser:`. They name the problem: a `browser_binary` path that does
  not exist, no Chromium found, or a profile directory that cannot be used.
- "the browser port belongs to another browser profile" means another
  Chromium holds the port. Set a free port with `browser_cdp_port` under
  `[bridge]` in the bridge's `config.toml`, then restart the bridge.
- A desktop view page (backing `desktop`) is shown by the Heimdall desktop
  app, so the app must be running on the bridge's computer.

## Messages

All JSON messages use
`{"type": "browser_*", "protocol_version": 1, "payload": {...}}` with exactly
the listed payload members. Decoders reject unknown, missing or duplicate
members, other versions and out-of-range numbers. Text messages are capped
at 8 KiB (`browser_input` at 200 KiB).

### Hub to bridge

| Type | Payload | Notes |
|---|---|---|
| `browser_open` | `session_id, command_id, owner, instance, url` | `instance` is empty for a person's session and names the agent instance for an agent's |
| `browser_navigate` | `session_id, command_id, url` | |
| `browser_history` | `session_id, command_id, action` | `back`, `forward` or `reload` |
| `browser_close` | `session_id, command_id` | closes the tab |
| `browser_attach` | `session_id, max_width, max_height` | a viewer joined or the viewers changed; the size is the largest viewer viewport in device pixels (0 for the default 1280x800, clamped to 1920x1200); frames flow only while attached |
| `browser_detach` | `session_id` | last viewer left or every viewer is hidden; frames stop |
| `browser_frame_ack` | `session_id, frame_seq` | viewer has drawn that frame |
| `browser_control` | `session_id, holder {kind, id}, action` | `kind` is `viewer` or `agent`; `action` is `take` or `release` |
| `browser_input` | `session_id, viewer, events[]` | events are the stream input events (pointer, wheel, key, text) with normalized coordinates |

Commands accept only `http://` and `https://` URLs with a host, or
`about:blank`. `file:`, `chrome:`, `data:`, `javascript:` and other schemes
are refused so a session cannot read the bridge's files or browser internals.

### Bridge to hub

| Type | Payload | Notes |
|---|---|---|
| `browser_command_result` | `session_id, command_id, ok, code` | `code` is empty when ok |
| `browser_session_announce` | `session_id, owner, instance` | after open and after each reconnect |
| `browser_tab_state` | `session_id, url, title, loading, can_go_back, can_go_forward` | sent when any field changes |
| `browser_control_state` | `session_id, holder {kind, id}` | `kind` is `none` (empty id), `viewer` or `agent` |
| `browser_cursor` | `session_id, x, y, kind` | agent pointer, normalized 0..1; `kind` is `move` or `click` |
| `browser_session_ended` | `session_id, reason` | see Lifecycle |

Result codes: `invalid`, `unauthorized`, `not_found`, `duplicate`, `limit`,
`browser_unavailable`, `navigation_failed`, `no_history`, `source_error`.

Tab state URLs are printable ASCII and at most 2,048 bytes; anything else (a
large `data:` URL, for example) is reported as its scheme only. Titles are
trimmed, cut at the first control character and capped at 200 bytes. The
title comes from the current history entry, refreshed after each load and
every two seconds, because Chromium does not report later title changes.

## Frames

Frames are binary messages in the stream piece layout (`Stream_Piece`) under
wire kind `BROWSER_WIRE_KIND_FRAME` (`0x06`), with the session ID in the ID
slot. A JPEG frame is split into pieces of at most 12 KiB. `frame_seq` starts
at 1 and increases by one per frame, up to 2^53 - 1 so it stays exact in
JavaScript.

The screencast is ack-paced. The bridge sends a frame only when the previous
one is acknowledged (`BROWSER_MAX_FRAMES_IN_FLIGHT` is 1) and at least 33 ms
after the last one, so a viewer that keeps up sees up to 30 fps and a slow one
gets fewer frames. Only the newest captured frame waits to be sent; older ones
are replaced. There is no bytes-per-second cap; one frame is at most
`BROWSER_MAX_FRAME_BYTES` and larger frames are dropped. A frame whose CDP
message exceeds `STREAM_MAX_CDP_MESSAGE_BYTES` (a JPEG over about 1.45 MB)
still ends the session with `source_error`, because the CDP reader cannot yet
skip an oversize message. An ack missing for a second counts the frame as
lost, so a dropped ack never stalls the session.

While the page scrolls or moves, frames use reduced size and JPEG quality.
When no new frame has arrived for 300 ms, the bridge restarts the screencast
at full size and quality; its first frame is the still. The screencast scales
frames itself, so taking the still does not repaint the page (a downscaled
screenshot would, and its repaint looked like new motion), and a settled page
stays quiet. Any later frame, even one that keeps the scroll position (a
checkbox, a menu), is a real change: it is sent at once and the screencast
returns to motion settings, so a new still follows once the page settles. Frame size follows the viewport in `browser_attach`.

The Hub reassembles frames and gives each viewer a queue of at most two
frames, dropping the oldest, so a slow viewer never builds a backlog. A frame
the Hub discards (broken pieces, oversize, no viewers) is acknowledged on the
viewers' behalf. When a bridge re-announces a session that still has viewers,
the Hub sends `browser_attach` again, because the bridge forgets its viewers
with the Hub connection.

Acknowledgements are cumulative: `browser_frame_ack` with `frame_seq` N
acknowledges every frame up to N. The Hub aggregates its viewers and forwards
an ack only when the newest `frame_seq` acknowledged by any attached viewer
advances, so a slow viewer never stalls the others and lost or duplicate acks
cannot wedge pacing (a slow viewer simply skips frames). `browser_attach`
resets the in-flight window to zero outstanding frames, so a reconnecting
viewer always restarts the flow. Frames for a detached session are dropped.

## Hub session API

People reach their sessions through the Hub
(`src/hub/transport/http/browser_sessions.odin`, state in
`src/hub/service/browser`). Every route needs an interactive owner login,
answers with `Cache-Control: no-store`, and only ever shows the caller's own
bridges and sessions; another owner's session reads as `404`.

| Route | Does |
|---|---|
| `GET /api/v1/browser/bridges` | the caller's bridges: `bridge_id, label, online, supported, sessions` (`supported` means the bridge advertises `browser_session_v1`) |
| `GET /api/v1/browser/sessions` | the caller's live sessions, people's and agents' |
| `POST /api/v1/browser/sessions` | body `{bridge_id, url}`; sends `browser_open`, waits for the result and answers `201` with the session |
| `GET /api/v1/browser/sessions/{id}` | one session: `session_id, bridge_id, instance, url, title, loading, can_go_back, can_go_forward, control, viewers` |
| `DELETE /api/v1/browser/sessions/{id}` | sends `browser_close` and answers `{"closed":true}` once the tab is closed |
| `GET /api/v1/browser/sessions/{id}/view` | the viewer WebSocket (below) |
| `GET /api/v1/browser/sessions/{id}/secure-forms` | the pending secure forms of the agent instance that shares the tab, on that bridge (`instance, bridge, forms`); none for a person's own session |

A command the bridge refuses maps its code to an HTTP error whose message
starts with the code: `invalid` 400, `unauthorized` 403, `not_found` 404,
`duplicate`, `limit` and `no_history` 409, `navigation_failed` 422,
`browser_unavailable` and `source_error` 503. A bridge that is offline (or
not the caller's) gives `bridge_offline` 409, no answer within 30 seconds
gives `timeout` 504 (and the Hub closes the tab if it shows up later), and
too many outstanding commands give `busy` 429.

Limits, counted on the Hub:

- 8 sessions per bridge (`BROWSER_MAX_SESSIONS_PER_BRIDGE`) and 16 per user
  across bridges; an open still waiting for its result counts.
- 8 viewers per session and 16 viewer sockets per user (hidden ones
  included), on top of the Hub's per-user WebSocket budget.
- 32 commands per user waiting for a bridge result.
- 120 input messages per viewer per second; more are dropped.

### Viewer WebSocket

The viewer connects to `/api/v1/browser/sessions/{id}/view` with the
session cookie (and `?expected_user=<user id>`), or with a single-use
`?ticket=` from `POST /api/v1/me/ws-ticket`, like every user WebSocket
(`user_ws_authenticate_with`). Only browser-session principals are
admitted, and a request with an `Origin` other than the UI origin is
refused. Messages use the
`browser_*` envelope and are defined in `src/contracts/browser_viewer.odin`.

Hub to viewer:

| Type | Payload | Notes |
|---|---|---|
| `browser_viewer_hello` | `session_id, viewer, bridge_id, instance` | first message; `viewer` is this socket's ID |
| `browser_tab_state` | as from the bridge | on connect and on every change |
| `browser_viewer_control_state` | `control` | `you`, `another-viewer`, `agent` or `unclaimed`; on connect and on every change |
| `browser_cursor` | as from the bridge | the agent's pointer |
| `browser_viewer_result` | `ref, command, ok, code` | outcome of this viewer's `navigate` or `history` request |
| `browser_viewer_ended` | `reason` | last message: a bridge end reason, `bridge_offline` or `not_found` |
| frames | binary | `BROWSER_WIRE_KIND_FRAME` pieces, as the bridge sends them |

Viewer to Hub:

| Type | Payload | Notes |
|---|---|---|
| `browser_viewer_ack` | `frame_seq` | cumulative, after drawing a frame |
| `browser_viewer_input` | `events[]` | stream input events; relayed only while this viewer holds control (or within two seconds of asking for it) |
| `browser_viewer_control` | `action` | `take` or `release` |
| `browser_viewer_navigate` | `ref, url` | `ref` is optional (empty), echoed in the result |
| `browser_viewer_history` | `ref, action` | `back`, `forward` or `reload` |
| `browser_viewer_viewport` | `max_width, max_height, visible` | device pixels; a hidden viewer gets no frames, and when every viewer is hidden the bridge stops capturing |

A new viewer joins at the default frame size and should send its viewport
straight away. When a viewer that holds control disconnects, the Hub sends
`release` for it before leaving. When the bridge disconnects, its sessions
end on the Hub, their viewers get `browser_viewer_ended` with
`bridge_offline` and the sockets close; the sessions reappear in the list
when the bridge reconnects and re-announces them.

## Browser tab in the side panel

People use sessions from the **Browser** tab of the aux pane
(`src/ui/components/browser/`). The `+` launcher's Browser entry opens a new
tab (aux kind `browser`, id `browser__<session_id>`; a fresh tab has a
provisional id and shows a picker until it is bound). Several Browser tabs can
be open at once, each bound to its own session.

- **Picker:** the caller's online bridges that advertise `browser_session_v1`
  and an address bar (`POST /api/v1/browser/sessions`; an empty address opens
  `about:blank`). It also lists open pages, people's and agents', to join
  or close.
- **Toolbar:** back, forward, reload (spins while the page loads), the address
  bar (Enter navigates; a bare host gets `https://`; other schemes are refused
  before they reach the Hub) with a Copy link icon button beside it, and
  the control indicator. The tab title follows the page title.
- **Control indicator:** an icon button at the end of the toolbar. It is
  pressed (accent) while you have control and shows the bot glyph while the
  agent has it; its tooltip and accessible name say who has control and what
  a click does ("Agent has control. Take control", "You have control.
  Release"). Clicking it takes or releases by hand.
- **Control follows focus** (`useFocusControl.ts`): focusing the page area
  (clicking, tapping or tabbing into it) sends a take, the same as the
  indicator, so it preempts the agent as any person's take does. Hovering
  never takes. When focus leaves the tab (another pane, another app tab, the
  window losing focus), the tab releases control if it holds it, after
  300 ms, unless focus has come back by then; focus moving to the tab's own
  toolbar or address bar keeps control, and so does a click anywhere else in
  the tab (the status row, a toolbar gap, the frame around a desktop view):
  the tab root has `tabIndex=-1`, so such a click focuses the tab, not the
  document body. A take the Hub does not grant (it reports someone else, or
  the viewer socket reconnects) does not swallow the next focus. Closing or switching away from the
  tab releases at once. A Release by hand (the indicator or Esc) stays in
  effect until the page is focused again. A tap takes control without
  opening the on-screen keyboard.
- **Copy link** copies `<origin>/#/streams/<session_id>` for any bound
  session, a person's or an agent's, stream or desktop; its icon and tooltip
  read Copied for two seconds. Paste it to an agent to hand over that exact tab.
- **Page:** frames are decoded with `createImageBitmap`, drawn on a canvas
  letterboxed into the panel and acknowledged after drawing. The viewer sends
  its size in device pixels after `browser_viewer_hello` and on resize, and
  `visible: false` while the window is hidden.
- **Input** (pointer, wheel, keys, text, IME) is sent only after the Hub
  reports `you`; the click that takes control is not sent to the page. Esc
  or Release gives control back. Input is paced below the Hub's 120 messages
  per second.
- **Agent cursor:** `browser_cursor` draws a pointer glyph labelled Agent at the
  reported position, with a pulse on each click; it hides after 5 seconds
  without updates.
- **Secure forms:** for an agent's session the tab shows that agent's pending
  secure forms over the page (`GET /api/v1/browser/sessions/{id}/secure-forms`,
  refreshed on reconnect and on form changes), so the owner can answer them
  while watching.
- **Shared-tab links:** `#/streams/<session_id>` (printed by
  `ham-ctl stream share` and `ham-ctl browser open`, or copied with Copy link)
  is resolved by `src/ui/components/browser/SharedTabLink.tsx`. An agent's
  session opens the agent's conversation with this tab. A person's own session
  opens in a Browser tab of the current workspace's side panel (the focused
  conversation); in a window with no conversation open it opens in the
  conversation whose stored side panel already holds that tab, and otherwise
  asks the person to open a conversation first. An ended or foreign session
  reads "no longer open" either way, so a link reveals nothing.
- Only the active aux tab is mounted, so switching away closes that tab's
  viewer socket (the session keeps running) and switching back reconnects.
  Closing the tab leaves the session open; the tab's menu has **Close browser
  session**, and the picker's open pages can be closed too. A dropped socket reconnects with backoff; a
  bridge that goes offline is retried every 5 seconds until it re-announces.

## Shared agent tabs

`ham-ctl stream share --tab <cdp-target-id>` (the bridge's local
`agent.stream.share`, `src/bridge/stream.odin`) shares one of the agent's tabs
in the shared browser:

- The bridge **adopts** the tab: it creates a browser session with a new
  `session_id`, the agent's instance and the tab as its target, attaches to
  the tab instead of creating one (`browser_share_open`) and announces it with
  `browser_session_announce`. No `browser_open` or command result is involved.
  The share needs a Hub connection and a free session slot; otherwise it
  fails with `unavailable`. If the tab cannot be attached within 10 seconds,
  the share fails with `source_error`.
- It prints `<ui origin>/#/streams/<session_id>`. The UI resolves that link
  with `GET /api/v1/browser/sessions/{id}` and opens the sharing agent's
  conversation with the session in a Browser tab of the side panel; an ended
  or foreign session shows that the tab is no longer open.
- Sharing a tab that already has a live share returns the same session,
  whichever of the owner's agents asks.
- `ham-ctl stream stop <session_id>` (only the sharing instance, in the run
  that shared it), the agent instance stopping (`instance_ended`, checked by
  the hub loop) or the tab closing (`tab_closed`) end the session. Ending an
  adopted session, also through `DELETE /api/v1/browser/sessions/{id}`,
  detaches from the tab and **never closes it**: the tab belongs to the agent.
- `ham-ctl stream list --sources tabs` still lists the browser's page targets.

Control, frames, the agent cursor and the CDP proxy's gating work as for any
other session.

## Control

One controller at a time (`browser_control_apply`):

- A person taking control always succeeds and preempts the agent or another
  person: the latest person to take holds control.
- An agent takes control only when nobody holds it (or it already does), so
  it never preempts a person.
- Only the holder can release.
- Reading (frames, tab state) never needs control.
- Control never outlives its holder's presence:
  - when the viewer holding control disconnects, the Hub sends `release` on
    its behalf;
  - when the last viewer detaches (`browser_detach`) or the Hub connection
    drops, the bridge resets a viewer holder to `none` itself (an agent
    holder keeps control);
  - every change is reported with `browser_control_state`, including after a
    reconnect.

In the Browser tab control follows focus: focusing the page takes, focus
leaving the tab releases (see "Browser tab in the side panel"). Both are
ordinary `take` and `release` requests, so the rules above still decide.

The bridge dispatches viewer input only from the viewer that holds control
(`browser_input_allowed`). Each viewer sees control as `you`,
`another-viewer`, `agent` or `unclaimed` (`browser_control_view`).

On the bridge (`browser_control.odin`):

- A viewer that sends `browser_input` to an **unclaimed** tab takes control
  with that input. It never takes control from an agent or another viewer
  this way; that needs an explicit `take`.
- Every holder change bumps the session's control generation and drops viewer
  input queued under the previous holder, so nothing queued before a take is
  dispatched after it. Agent commands are checked as the proxy forwards each
  one, so an agent command that arrives after a person takes control is
  refused.
- A `browser_control` request is always answered with `browser_control_state`,
  even when it changes nothing (a refused agent take, a repeated take), so the
  requester learns the current holder.
- Viewer input is dispatched one CDP command at a time (a press cannot be
  overtaken by a move) in CSS pixels of the tab's layout viewport
  (`Page.getLayoutMetrics`, refreshed with the title).

## Agents and the CDP proxy

Agents get `HEIMDALL_BROWSER_CDP_PORT` and use it as before, for example
`npx -y @playwright/mcp@0.0.86 --cdp-endpoint http://127.0.0.1:$HEIMDALL_BROWSER_CDP_PORT`.
The bridge listens there on `127.0.0.1` and forwards to the browser's private
port, starting the browser on demand:

- **HTTP** (`/json/version`, `/json/list`, ...): relayed one request per
  connection, with every `host:port` of the browser in the body rewritten to
  the proxy port, so `webSocketDebuggerUrl` values point back at the proxy.
- **WebSockets** (`/devtools/browser/<id>`, `/devtools/page/<id>`): the
  handshake and frames are relayed unchanged; compression extensions are
  stripped from the request so frames stay readable.
- Requests whose `Host` is not `127.0.0.1`, `localhost` or `[::1]` are refused
  with 403 (as the browser itself does), so a web page cannot reach the proxy
  through DNS rebinding. At most 32 proxy connections run at once.

The proxy reads every agent command before forwarding it. It maps the command
to a tab: the CDP `sessionId` (learned from `Target.attachedToTarget` /
`Target.detachedFromTarget` events before the agent sees them), the page of a
`/devtools/page/<id>` socket, or the target of a `Target.sendMessageToTarget`
wrapper, whose inner command is the one decided. For a tab that is a browser
session (`browser_agent_command_check`):

- While a **person holds control**, `Input.*` commands (except
  `Input.setInterceptDrags`), `Page.navigate`, `Page.reload`,
  `Page.navigateToHistoryEntry`, `Page.close` and `Target.closeTarget` (and
  HTTP `/json/close/<id>`, answered 409) are refused. The agent gets a CDP
  error reply with code `-32000` and a message containing
  `human has control, wait`; the command never reaches the browser.
  Playwright reports it as `Protocol error (Input.dispatchMouseEvent): ...`.
- Everything else passes, whoever holds control: reads (`DOM.*`,
  screenshots, `Target.getTargets`) and also script (`Runtime.evaluate`),
  which the proxy cannot tell apart from reads even when it changes the page.
- Allowed `Input.dispatchMouseEvent` commands become `browser_cursor` events:
  `mouseMoved` and `mouseWheel` as `move`, `mousePressed` as `click`, at the
  command's CSS pixel position normalized to the tab's viewport. Consecutive
  moves collapse into the newest; at most 16 are queued per session.

Tabs that are not browser sessions (an agent's own tabs) are not shared and
are never gated. The proxy fails closed where it cannot tell which tab a
command acts on:

- A gated command on a CDP session the proxy never saw attached (or saw
  detached) is refused with its own error (`not seen attaching through the
  proxy`); reads on it pass.
- A connection that would hold more than 4,096 tracked sessions is closed.
- A `/devtools/page/<id>` or `/json/close/<id>` request whose ID is not a
  valid target ID is answered 404.
- A message the proxy cannot read reliably (malformed JSON, duplicate keys in
  the top two object levels) is not forwarded; the proxy closes that agent
  connection.

Limits:

- The check and the forward are not atomic: a command checked just before a
  person's take lands may still reach the browser after it (a window of
  microseconds). Commands checked after the take are refused.
- The proxy is the advertised path, not an isolation boundary. Agents run as
  the same OS user as the bridge and Chromium, and Chromium writes its private
  port to `DevToolsActivePort` inside `HEIMDALL_BROWSER_PROFILE_DIR`, which
  agents are given. An agent that dials that port directly bypasses control.
  Enforcing control against such an agent needs OS-level isolation.

## Agent browser commands

`ham-ctl browser` (`src/ctl/browser.odin`) calls the local bridge's
`agent.browser.*` methods (`src/bridge/browser_agent.odin`), so agents list,
open, read and drive sessions without a CDP client. The calling agent
instance must be running (in the run that holds the token).

| Command | Bridge method | Does |
|---|---|---|
| `tabs [--json]` | `agent.browser.tabs` | the sessions the agent may use: `id, url, title, controller, backing, opened_by, loading` |
| `open <url>` | `agent.browser.open` | a new session for the agent (http(s) with a host, or `about:blank`); prints the session ID and `<ui origin>/#/streams/<id>` |
| `navigate <id> <url>`, `back`, `forward`, `reload <id>` | `agent.browser.navigate` ... | waits up to 15 s for the load, then gives `url, title, loading` |
| `close <id>` | `agent.browser.close` | ends the session with `closed`; an adopted (shared) tab is only detached |
| `snapshot <id> [--format text\|json]` | `agent.browser.snapshot` | a compact accessibility tree with element refs |
| `screenshot <id> [--full-page] [--out f.png] [--artifact]` | `agent.browser.screenshot` | a full-scale PNG; `--artifact` uploads it with `artifact create --kind image` |
| `click`, `hover <id> (--ref r \| --x --y)` | `agent.browser.click`, `.hover` | mouse at the element's centre or at viewport CSS pixels |
| `type <id> --text t [--ref r \| --x --y] [--clear] [--submit]` | `agent.browser.type` | clicks the target, then `Input.insertText`; `--clear` is select all (Control+A, Meta+A on macOS) and Backspace, `--submit` is Enter |
| `press <id> <key>` | `agent.browser.press` | one key with optional `Alt+`, `Control+`, `Meta+`, `Shift+` |
| `scroll <id> --dy px [--dx px] [--ref r \| --x --y]` | `agent.browser.scroll` | a wheel event at the target or the viewport centre |

**Tab links.** Every `<id>` also accepts a Browser tab link: the full link from
Copy link or `browser open` (any origin, such as
`https://heimdall.example/#/streams/<id>`) or just `#/streams/<id>`. ham-ctl
extracts the session ID and checks it is 32 lowercase hex characters before
calling the bridge. A well-formed ID that the bridge does not know
(`not_found`) adds a hint: the tab may be open on another bridge (sessions live
on the bridge of the machine that opened them), or it was closed.

**Visibility.** An agent sees the live sessions of the bridge's enrolled owner
that a person opened (empty `instance`) and its own (opened with `browser
open` or shared with `stream share`) from its current run; a restarted
instance does not inherit its previous run's sessions, which end with
`instance_ended`. Other agents' sessions are not listed
and answer `not_found`. `controller` is `none`, `person` (a viewer holds
control) or `agent`; `backing` is `stream`, or `desktop` for a tab in the
desktop app's webview (see Desktop-backed sessions).

**Agent-opened sessions.** `open` creates the session on the bridge (like a
share, without a Hub `browser_open`): the worker creates the tab, and the
session announces itself to the Hub, so people see it in their Browser tab
and the link opens the agent's conversation with it. It needs the Hub
connection and a free session slot (`unavailable` otherwise) and waits up to
30 seconds for the tab. The session ends with `instance_ended` when the run
that opened it stops, and its tab is closed.

**Connection.** Each call opens its own connection to the browser's private
port (recorded on the session by its worker, after the identity check),
attaches to the session's tab with a flattened CDP session, and detaches when
done; the connection is closed on every path, also when the attach fails.
The session worker keeps owning the tab and reporting its state.

**Control.** Every command that acts on the page is checked with
`browser_agent_command_check` right before it is sent, exactly as the proxy
checks forwarded commands: `Input.dispatchMouseEvent`,
`Input.dispatchKeyEvent`, `Input.insertText`, `Page.navigate`, `Page.reload`
and `Page.navigateToHistoryEntry` are refused while a person holds control,
and `close` is refused too. A refusal answers `human_control` with the
proxy's `human has control, wait` message; `ham-ctl browser` exits with code
3 (other failures exit 1, usage errors 2). Pointer commands check before they
scroll a ref into view. Reads (`tabs`, `snapshot`, `screenshot`, history
lookups, `Runtime.evaluate` of the page's URL and title) always work. Allowed
mouse input becomes `browser_cursor` events through the same check, so people
see the agent cursor at each move and click.

**Snapshot.** The tree comes from `Accessibility.getFullAXTree` (main frame).
Ignored nodes, inline text boxes and unnamed grouping roles (`generic`,
`paragraph`, `group`, ...) are left out and their children move up; text that
only repeats its parent's name is dropped. Each line is
`- role "name" value="..." [state] [ref=e<backendDOMNodeId>]`; states are
`level`, `checked`, `pressed`, `expanded`, `selected` and the flags
`focused`, `disabled`, `required`, `readonly`, `multiselectable`, `modal`.
Names are whitespace-collapsed and cut at 160 bytes; at most 2,000 nodes are
returned (`truncated`). `--format json` nests the same nodes under
`children`. A ref is the element's backend node ID, so it stays valid while
the element exists, across snapshots; click, type, scroll and hover resolve
it with `DOM.scrollIntoViewIfNeeded` and `DOM.getContentQuads`, and a ref
whose element is gone answers `stale_ref`.

**Screenshot.** `Page.captureScreenshot` as PNG at full scale. A downscaled
capture (clip `scale` below 1) repaints the page and disturbs the screencast,
so there is none. `--full-page` captures `cssContentSize` (capped at 16,384
CSS pixels per side) with `captureBeyondViewport`. Chromium lays the page out
at that full size for the capture, and the screencast would show viewers the
tall layout, so the session holds its screencast while the capture runs
(`capture_holds`: the worker acks frames without passing them on). A quarter
of a second after the capture it releases the hold and restarts the
screencast, so viewers get one current still. A viewport screenshot needs no
hold; it costs viewers at most one motion frame and a new still. The reply carries the
base64 PNG and its pixel size from the PNG header; replies up to 48 MiB are
read. `ham-ctl` writes the PNG to `--out` or `$TMPDIR/ham-browser-<id>-<ms>.png`
and prints the path.

### Recording a tab

```sh
ham-ctl browser record start <id> [--max-seconds N]
ham-ctl browser record stop <id> [--out f.mp4] [--artifact [--name n]]
```

`agent.browser.record_start` and `record_stop`
(`src/bridge/browser_record.odin`) record a session's tab to an H.264 MP4.
Recording only reads frames, so it works while a person holds control.

- **Frames.** A recording tees the session's own screencast; it never opens
  a second one. While it captures, the session worker runs the screencast in
  a record mode: still quality (85) at the tab's viewport size (1280x800 by
  default), with no motion/still switching, and keeps it running when no
  viewer is attached. Each frame goes to the recording and, as before, to
  the pacer, so attached viewers keep their ack-paced flow (they get the
  full-quality frames meanwhile). When the capture ends the worker returns
  to the viewers' screencast (or none). Frames taken during a full-page
  screenshot's hold are not recorded. A desktop-backed tab is recorded the
  same way: its worker runs the record screencast on the webview through the
  desktop app's relay (viewers see the webview itself, so this is its only
  screencast), at the webview's size. Like screenshots, that needs the
  desktop window on screen.
- **Storage.** Each frame is written as `f<n>.jpg` with its arrival time in
  milliseconds under `<profile parent>/recordings/<session id>/` in the
  bridge's state (`<data_dir>/browser-profiles/<bridge id>/recordings/`).
  A desktop tab has no profile of its own; its frames go to the same
  `recordings/` beside the bridge's profile. Two frames in one millisecond
  keep the newer.
- **Encoding.** Stop encodes with ffmpeg: a concat list gives each frame the
  time until the next one (the last lasts until stop), each read at a 1000
  fps time base, then `libx264` (`-preset veryfast -crf 28`, no B-frames,
  `-fps_mode vfr`, `+faststart`; `libopenh264` when ffmpeg has no libx264),
  with a bitrate cap of three quarters of 40 MiB spread over the capture
  (`-maxrate`, at most 8 Mbit/s; about 420 kbit/s for ten minutes), so every
  capture the limits allow fits the reply,
  scaled and padded to the first frame's size in `yuv420p`. The video starts
  with the first frame and lasts exactly as long as the capture, to the
  millisecond. Chromium sends frames only when the page changes, so a still
  page costs one frame. The reply carries the base64 MP4, its size, frames,
  duration and whether a limit ended the capture early.
- **Encoder.** `[bridge] video_encoder` in the bridge config, else `ffmpeg`
  on `PATH`; the Nix bridge package puts `ffmpeg-headless` on its `PATH`. A
  configured path that does not exist, or no ffmpeg at all, fails
  `record start` with `encoder_missing` before anything is captured.
- **Limits.** One recording per session (`busy`), two per bridge (`limit`).
  `--max-seconds` defaults to 120 and is at most 600; at the limit the
  capture stops (even with no new frames) and `stop` still returns the video
  of exactly that length, reporting `stopped_early: max_seconds`. Frames are
  capped at 512 MiB on disk (`disk`); a failed frame write ends the capture
  (`write_failed`). Encoding is killed after five minutes. An MP4 that still
  comes out over 40 MiB is not sent back: the bridge moves it to
  `recordings/kept/<session id>-<ms>.mp4` and replies with its `path`;
  `ham-ctl` copies it to `--out` (removing the kept copy) or, without
  `--out`, prints that path and says the bridge removes it when it restarts.
- **Cleanup.** Stop removes the frames directory whatever the outcome. A
  session that ends while recording discards its recording, and the bridge
  removes the whole `recordings/` directory, kept videos included, when it
  starts. A tab the bridge lists but has not attached to yet answers
  `not_ready`, and so does a desktop tab the app has not bound yet.
- **ham-ctl.** `record stop` writes the MP4 to `--out` or
  `$TMPDIR/ham-browser-<id>-<ms>.mp4` and prints path, size, duration and
  frames. `--artifact` uploads it as an artifact of kind `video`
  (`video/mp4`), which the Artifact Viewer plays inline. A video over the
  15 MiB artifact limit is not uploaded: the file stays at the printed path,
  stderr says so and the command exits 1.

## Desktop webview tabs (Electron host)

In the desktop app a shared-browser session can be shown as a native view
instead of streamed frames. This section covers the Electron side only
(`src/ui/electron/browserViews.cts`, `browserRelay.cts`); the bridge link and
the Browser tab are in "Desktop webview Browser tabs" below.

- **Views.** `window.odinApi.browserViews` (`desktopCapabilities().browserViews`)
  has `create(sessionId, url?)`, `setBounds(sessionId, {x, y, width, height},
  visible?)`, `destroy(sessionId)` and `relay()`. Each session gets one
  `WebContentsView` in the main window, in partition
  `persist:heimdall-browser`, sandboxed, with context isolation, no preload,
  no Node integration and no `<webview>`. Bounds are CSS pixels of the app page;
  the main process scales them by the page zoom. A view starts hidden until it
  is positioned; bounds set while it is still being created apply once it
  exists. A session's entry is registered before any await, so a second
  `create` for the same id returns the first one's result, a `destroy` during
  `create` makes that create close its view and fail, and pending creates
  count toward the limit of 8 views. A reload or new document in the app
  window closes them all. URLs must be http(s) or `about:blank`; the partition
  cancels `file:`, `chrome:` and other schemes, grants no permissions, cancels
  page-started downloads (no save dialog). These partition rules cover a
  view's popups too.
- **User agent.** The partition keeps Electron's native user agent and
  sends no extra request headers. Sign-in pages such as Google's accept it;
  they refused a tab that rewrote it (Electron and app tokens removed, version
  reduced) even with `Sec-CH-UA*` client hints added. The relay's
  `json/version` and `Browser.getVersion` report the partition's user agent.
- **Popups.** `window.open` (disposition `new-window`) of an http(s) URL opens
  a real child window of the app window, in the same partition, sandboxed,
  with context isolation, no preload, no Node integration and no `<webview>`.
  `window.opener` is kept, so popup sign-in (OAuth) can report back to the
  page. A view has at most 2 live popups, nested ones included; further opens
  are refused. A popup that closes itself frees its slot, and a view's popups
  close with it (tab closed, app window closed or reloaded). Popups follow the
  same rules for their own opens. Target links (`foreground-tab`,
  `background-tab`) and other http(s) opens load in the same view or popup;
  other schemes (including `about:blank`) are refused. Popups are never
  registered with the relay: agents see one page per tab.
- **IPC.** The channels (`heimdall-browser-view:create|set-bounds|destroy|relay|local-bridges|connect-bridge|attach|update`)
  are registered through `bridgeHandler`, so only the main window's own
  document on the trusted UI origin can call them. The one main-to-renderer
  channel, `heimdall-browser-view:focus` (`{ sessionId, focused }`, read by
  the preload's `browserViews.onFocus`), is sent by `notifyTrustedUi` in
  `main.cts` only while the main window shows a document on the trusted UI
  origin.
- **Relay.** The main process attaches `webContents.debugger` to each view and
  serves those debuggers, and nothing else, on `127.0.0.1` with an OS-chosen
  port and a random per-launch token: `relay()` returns
  `http://127.0.0.1:<port>/<token>/`. `json/version`, `json/list` and the
  `devtools/browser/<id>` and `devtools/page/<targetId>` WebSockets all sit
  under the token; a wrong token is a 404, and a request with an `Origin`
  header or a host other than `127.0.0.1`/`localhost` on that port is a 403.
  The relay synthesizes the browser-level Target domain (`Browser.getVersion`,
  `Target.setAutoAttach` in flatten mode, `setDiscoverTargets`, `getTargets`,
  `getTargetInfo`, `attachToTarget`, `detachFromTarget`), so Playwright
  `connectOverCDP(relay)` sees exactly the views as pages; iframes and workers
  arrive through the view's own auto-attach. It refuses `Target.createTarget`
  and `closeTarget` (tabs are opened and closed from Heimdall),
  `attachToBrowserTarget`, and in page sessions every other `Target`
  command, the `Browser`, `SystemInfo`, `Tethering` and `Tracing` domains,
  `Page.setDownloadBehavior`, and `Page.navigate` to anything but http(s) or
  `about:blank`. `DOM.setFileInputFiles` (Playwright `setInputFiles`) stays
  available: the token holder is a local process that can already read those
  files. When the last
  client leaves a view, its debugger is detached and re-attached so no
  interception or emulation is left behind.
- **Never the UI.** The app never opens `--remote-debugging-port` or a debugging
  pipe, and the UI renderer is never registered with the relay: it is not
  listed, and attaching to its target id fails.
- **Screenshots need a shown window.** `Page.captureScreenshot` (and so
  screencast frames and Playwright screenshots) waits for a compositor frame:
  it times out while the app window is minimized or hidden, and under
  `--ozone-platform=headless`. A view hidden with `setBounds(..., false)` in a
  shown window still captures.

## Desktop-backed sessions (bridge and Hub)

A session has a **backing**: `stream` (the default; the bridge's shared
browser renders the page and streams frames) or `desktop` (the page is a
desktop app webview, above). Everything else (tab state, navigation, control,
agent access, cursor events, end reasons) works the same for both.

- **Contracts.** `browser_open` and `browser_session_announce` carry an
  optional `backing` member, present only as `"desktop"`; absent means stream,
  so stream messages are byte-for-byte unchanged and any other value is
  rejected. `browser_viewer_hello` carries `backing` (`stream`|`desktop`).
  Bridges that host desktop sessions advertise the `browser_desktop_v1`
  runtime feature.
- **Hub.** `POST /api/v1/browser/sessions` takes an optional
  `"backing":"desktop"` (409 `bridge_too_old` when the bridge lacks the
  feature; 400 for other values). Session views and `GET .../bridges` entries
  report `backing` and `desktop` respectively. The Hub never relays frames for
  a desktop session: pieces are dropped and acked.
- **Registration.** The bridge writes `desktop-browser.json` (mode 0600) next
  to its config: `{v, endpoint, token, pid, bridge_id}`, a per-start desktop
  control token separate from agent tokens and the supervisor token. The desktop
  app sends JSONL requests on that local endpoint (unix socket or loopback TCP)
  with that token. On macOS and Linux the endpoint is the same one the
  supervisor and agents get (the unix socket, loopback TCP only when the
  socket did not start). On Windows it is always the loopback
  `tcp:127.0.0.1:<port>` endpoint: Node and Electron dial a `{path}` there as a
  named pipe, never a Winsock AF_UNIX socket (the connect fails with
  `EACCES`), while the supervisor and agents keep the unix socket. A Windows
  bridge whose loopback listener did not start writes no file (and removes an
  earlier run's), so its tabs stay streamed
  (`bridge_desktop_control_endpoint_select` in
  `src/bridge/hub_runtime_client.odin`). The methods:

  | Method | Params | Result |
  | --- | --- | --- |
  | `desktop.browser.register` | `relay` | `{"registered":true,"generation":N}` |
  | `desktop.browser.unregister` | none | `{"registered":false}` |
  | `desktop.browser.bind` | `session_id`, `target_id` | `{"bound":true}` |
  | `desktop.browser.input` | `session_id`, `viewer?` | `{"taken":true}` |

  The relay must be exactly `http://127.0.0.1:<port>/<token>/` and answer
  `json/version` with a matching browser socket, or it is refused
  (`invalid`/`unavailable`). Registering the same relay again is a no-op; a
  different relay (the app restarted) ends the old relay's sessions. Errors:
  `unauthenticated`, `invalid`, `unavailable`, `not_found`, `duplicate`,
  `forbidden` (unknown method).
- **Opening.** A desktop `browser_open` with no relay registered fails with
  `browser_unavailable`. Otherwise the bridge answers the open at once (the
  desktop app needs the session id to create its view), then waits up to 30 s
  for `desktop.browser.bind` with the view's relay target id, attaches to it
  through the relay and reports tab state as usual. `browser_attach` is
  ignored (no frames). Closing detaches; the webview is closed by the app.
- **Native input.** The app reports a person's input in the webview with
  `desktop.browser.input`: it is a viewer take (holder id `viewer`, or
  `desktop` when none is given), so the generation bumps and agent input is
  refused until the person releases, exactly like taking control in a
  Browser tab.
- **Ending.** When the relay connection drops, the session ends with
  `source_error`; the bridge then probes the relay and, if it no longer
  answers, unregisters it (later desktop opens fail fast).
- **Agents.** The CDP proxy serves the registered relay under `/desktop/`
  (`http://127.0.0.1:<proxy port>/desktop/json/version`, and the
  `/desktop/devtools/...` sockets). The relay token never reaches agents:
  URLs are rewritten to the proxy and the token is masked. The relay is a
  Node http server and may answer chunked; the proxy decodes that and sends
  the rewritten body with a `Content-Length` (Node clients such as
  Playwright reject a reply carrying both). Input and
  navigation on a relay page that is not a bound desktop session fail with
  "not a shared browser session yet"; on a bound one they follow the same
  control gating and cursor events as stream sessions. `browser_session_cdp`
  in `src/bridge/browser_desktop.odin` returns the CDP route (relay port,
  prefix, target, or the shared browser) for a session; the agent
  `agent.browser.*` commands (`ham-ctl browser`) attach through it, so they
  work on desktop tabs with the same control refusals, and `tabs` reports
  their `backing` as `desktop`. The webview must be on screen for
  screenshots: a hidden or minimized desktop window does not paint, so
  `Page.captureScreenshot` times out there.

## Desktop webview Browser tabs

The Browser tab ties the pieces together: in the desktop app, a page on a
bridge that runs on the same computer is shown in a native view
(`src/ui/components/browser/desktopBrowserHost.ts`, `BrowserAuxTab.tsx`;
`src/ui/electron/browserBridgeLink.cts` in the main process). The web UI,
phones, older desktop apps and bridges on other computers keep the stream.

- **Which bridges are local.** The main process reads
  `<state_dir>/desktop-browser.json` of each profile `ham-bridge list --json`
  reports (cached 15 s), plus any file named in
  `HEIMDALL_DESKTOP_BROWSER_CONTROL` (path-list separated, for development
  bridges that are not installed profiles). A file counts only when it is a
  regular file of this OS user that nobody else can read or write (not
  checked on Windows), parses (`v` 1, a token, a `unix:` path or a loopback
  `tcp:` endpoint; on Windows only `tcp:`, and a `unix:` file from an older
  bridge is logged once as unusable), and its `pid` is alive. The renderer only gets the bridge
  ids (`browserViews.localBridges()`, cached 10 s); tokens never leave the
  main process.
- **Choosing the backing.** The picker opens a page as `desktop` when the
  app's host API is complete, the bridge is local, the Hub reports it
  `desktop` and the tab was not switched to the stream
  (`chooseBrowserBacking`); everything else is a stream. A desktop open first
  calls `connectBridge` (`desktop.browser.register` with the relay; repeated
  before every desktop open, a no-op on the bridge), then posts the session
  with `"backing":"desktop"`. If either step fails (older bridge or Hub, the
  bridge restarted) the page opens as a stream instead; a failed registration
  is logged in the main process with the endpoint and the reason (never the
  token). Local bridges show a
  "This computer" badge in the picker.
- **Attaching.** A desktop session answers `live` on the Hub's hello (no
  frames). The tab calls `attach(sessionId, bridgeId, url)`: the main process
  creates the view, loads the address the session was opened with (the
  bridge never navigates a desktop view) and sends `desktop.browser.bind`
  with the view's target id. A refused bind closes the view and the tab shows
  the error. Attaching again (the tab remounted) reuses the view.
- **Placement.** Each animation frame the tab measures its page area and
  sends `setBounds` when it changed, so the view follows pane resizes and
  moves, the tab strip and window zoom. The view is hidden while the area has
  no size (tab or dock hidden), the window is hidden, the session is not live
  (the reconnecting or ended card must show), or a menu, listbox, dialog or
  tooltip overlaps it (a native view is drawn above the app page). The dock
  mounts only the active tab, so switching tabs unmounts the tab and hides
  its view; the view is destroyed, and its session closed, only when no
  Browser tab in any strip shows that session any more
  (`retainDesktopBrowserViews`, driven by `selectOpenBrowserSessionKey` in
  the dock). A desktop session cannot outlive its view, so closing its tab
  ends it, unlike a streamed one.
- **Control and cursor.** The toolbar, URL bar, history and the control
  indicator work as for streams (over the viewer socket). The app page cannot
  see focus inside a native view, so the main process forwards the view's
  `webContents` `focus` and `blur` (and those of its sign-in popups, which
  count as the page) on `heimdall-browser-view:focus`; the tab applies them
  as for a stream: focus takes, blur releases after 300 ms unless focus is
  back in the view or in the tab's toolbar. The app window losing focus to
  the view itself does not release. A focus that is not a person's is held
  back until the person's first input in that page: one within 400 ms of the
  agent's own `Input.*` commands, and the first focus of a popup opened while
  the agent's input was the latest (the popup opens focused). A border around the
  view shows who holds control (accent: you, info: the agent). The tab passes
  its Hub viewer id to the view (`update({viewer})`); a person's own input in
  the view (`mouseDown`, `mouseWheel`, `keyDown`, `rawKeyDown`, `char`,
  touch and gesture starts; not hovering) is reported as
  `desktop.browser.input` with that viewer, at most once per 400 ms, so it
  takes control exactly like the control indicator; input in a sign-in popup counts
  as input in its view. The agent's own CDP `Input.*`
  commands also fire Electron input events; input within 400 ms of one is not
  reported. So while the agent sends input continuously (typing faster than
  one command per 400 ms), a click in the view does not take control; the
  toolbar's control indicator always takes. The agent cursor cannot be drawn by the app page over a native
  view, so `update({cursor})` positions a small transparent overlay view (its
  own partition, sandboxed, no preload, a static page with the pointer glyph
  and token colors) above the page view; it hides with the view and when the
  cursor idles, and blocks clicks only on its 96 x 40 px while shown.
- **Switching to the stream.** Pages the person opened (not an agent's) have
  a toolbar button that reopens the current address with the other backing
  and closes the old session; a tab switched to the stream remembers it
  (`preferStream` on the tab) for pages it opens later. A desktop session
  seen anywhere that cannot host it (the web UI, a phone, another computer)
  shows a card instead of frames, with "Show here as a stream".
- **Isolation.** Each session has its own view, target, bind and overlay;
  input in one view reports only that session. A reload of the app window
  closes its views (their sessions end with `source_error`).

## Implementation status

The bridge implements open, navigate, history, reload, close, tab state,
announce, results, session end and closing the tab of a failed session;
control (take, release, detach, Hub disconnect, auto-take, generations,
`browser_control_state` on change and reconnect), viewer input dispatch, the
agent CDP proxy and agent cursor events, adopted sessions for shared agent
tabs, the agent browser commands and tab recording. It also streams ack-paced frames while attached, with adaptive
quality. The Hub relays frames and acks (`hub/service/browser`, wired in
`transport/http/browser_frames.odin`), and control, viewer input, cursor
events and secure forms through the Hub session API and its viewer
WebSocket. The UI's Browser tab is the only viewer; the former full-page
stream viewer is gone. In the desktop app, pages on a bridge on the same
computer are shown in desktop webviews (see Desktop webview Browser tabs). The Hub's `/api/v1/streams` routes remain only for
bridges that still register tab streams.

## Tests

```sh
nix develop -c odin build src/contracts -build-mode:test -collection:odin_test=src -out:$HOME/.cache/heimdall-tests/contracts
nix develop -c odin build src/bridge -build-mode:test -collection:odin_test=src -define:HAM_CURL_VERSION=8.23.0 -out:$HOME/.cache/heimdall-tests/bridge
$HOME/.cache/heimdall-tests/bridge -tests:main.test_browser_hub_receive_routes_and_drains,...
```

Shared agent tabs: `main.test_stream_share_adopts_tab_as_browser_session`
(bridge), `http.test_browser_session_secure_forms_follow_the_sharing_agent`
(Hub) and `tests/ui_shared_tab_link_test.ts` (link page: agent and person
sessions, ended or foreign links). Copy link: `tests/ui_browser_aux_tab_test.ts`.

`main.test_browser_session_real_chromium` runs only with
`HEIMDALL_TEST_CHROMIUM=/path/to/chrome`. It launches a private browser on a
temporary profile, then checks open, tab state, navigate, back, forward,
reload and close, and that an adopted tab attaches, reports its state and
stays open when its share ends.

Control and the proxy: `main.test_browser_control_state_machine`,
`main.test_browser_proxy_frames_and_http`, `main.test_browser_proxy_decisions`
and `main.test_browser_proxy_relay` (a fake DevTools endpoint over real
sockets). `main.test_browser_proxy_real_chromium` and
`main.test_browser_session_never_behind_agent_port` (a browser launched on the
agent port is closed and the session runs on the private port) also need
`HEIMDALL_TEST_CHROMIUM`. The first drives a session tab through the proxy
over the browser and page sockets; with `HEIMDALL_TEST_PLAYWRIGHT_CORE` set to a
`playwright-core` package directory it also runs Playwright's
`connectOverCDP` against the proxy (node must be on `PATH`).

Desktop-backed sessions: `contracts.test_browser_backing_on_the_wire`,
`main.test_browser_desktop_relay_url_and_auth`,
`main.test_browser_desktop_sessions_registration_and_control` and
`main.test_browser_desktop_session_through_relay` (a fake desktop relay over
real sockets: register, open, bind, the relay's chunked `json/version`
arriving unchunked with a length, agent input through the `/desktop/`
proxy route, native-input take and refusal, relay loss),
`main.test_browser_desktop_control_endpoint_per_os` and
`main.test_browser_desktop_control_publish_and_unpublish` (the Windows tcp
endpoint choice), plus
`browser.test_browser_sessions_backing` and
`http.test_browser_session_api_desktop_backing` (Hub).

Agent browser commands: `main.test_browser_agent_parse_key`,
`main.test_browser_agent_snapshot_tree_is_compact` and
`main.test_browser_agent_tabs_visibility_and_control` (bridge, no browser);
`main.test_browser_agent_commands_real_chromium` (needs
`HEIMDALL_TEST_CHROMIUM`) drives every command on a real session, including
the refusals while a person holds control, an agent-opened session, that a
failed attach leaves no open connection, and that screenshots (viewport and
full page) taken while a viewer watches keep every screencast frame at the
tab's shape and settle on one still. On the
ctl side, `main.test_browser_session_arg_accepts_links`,
`main.test_browser_argv_parses_commands`,
`main.test_browser_exec_against_bridge`,
`main.test_browser_screenshot_writes_png` and
`main.test_browser_record_writes_mp4` run against a fake bridge endpoint.

Recording: `main.test_browser_record_concat_list_keeps_durations`,
`main.test_browser_record_jpeg_size_and_limits`,
`main.test_browser_record_add_frames_and_limits`,
`main.test_browser_record_bitrate_cap_fits_every_capture`,
`main.test_browser_record_keep_moves_large_video` and
`main.test_browser_record_start_stop_rules` (bridge, no browser or ffmpeg;
it also covers a desktop tab: `not_ready` until bound, then recorded beside
the bridge's profile).
`main.test_browser_record_real_chromium` needs `HEIMDALL_TEST_CHROMIUM` and
`ffmpeg` and `ffprobe` on `PATH`: it records a moving page with no viewer
and then with one, checks the viewer's frames during and after the
recording, probes the MP4 (H.264, 1280x800, duration within 0.1 s of the
capture), checks the `--max-seconds` limit (a 1.000 s video) and that the
frames go away on stop and when the session ends. The Artifact Viewer's
inline player is covered by `tests/ui_aux_dock_test.ts` and the video
helpers by `tests/ui_video_artifact_test.ts`.
A one-off screenshot check for the viewer's video layout
(`tests/e2e/video_artifact_browser_check.mjs`) has since been removed; git
history at 0b3302289.

Desktop webview relay: `tests/ui_browser_relay_test.ts` (node, fake targets and
a fake Electron): loopback bind, token, Origin and Host checks, Target
synthesis and filtering, the UI target never listed or attachable, child
sessions, fragmented and large WebSocket messages, view preferences,
validation, bounds and teardown, the native user agent with no header
rewriting, every popup disposition, the popup cap
with nested popups, popups closing with their view and never reaching the
relay; and the desktop-session parts: control-file
parsing and trust, the bridge link (register, bind, input, unregister, a
JSONL round trip over a real socket), attach and refused binds, native input
takes versus hovering and agent input, separate sessions, focus and blur
forwarding (views, popups, agent input, a held-back focus reported at the
person's first input, agent-opened popups, closed tabs, no notifier), and the
cursor overlay. `tests/ui_browser_aux_tab_test.ts` covers backing selection,
placement, retention, the picker opening desktop or stream (with fallbacks),
a desktop tab's view placement, control frame, cursor, floating-UI hiding,
reconnect, unmount and the switch to the stream, the card outside the
desktop app, and control following focus for stream and desktop tabs (take
on focus or tap, no take on hover, the 300 ms release, no release for the
toolbar, a click on the status row or a quick refocus, window blur, a manual
Release holding until the next focus, a take the Hub did not grant, release
on unmount, the icon-only indicator).
The same file covers the browser setup: the per-OS install and find-path
guide, `cleanBrowserPath`, `parseBridgeBrowserConfig`, the status words, the
setup card (OS tabs, copy, inline save, a refused path, an older bridge) and
the Settings -> Bridges **Shared browser** section (Ready, Not found, Offline,
Unavailable, save, auto-detect, a refused path). Run it with
`node --test tests/ui_browser_aux_tab_test.ts`.

### End to end

`tests/e2e/shared_browser_e2e.mjs` runs the whole feature on a private Hub,
bridge and browser UI under a temp root with its own `HOME`
(`tests/e2e/lib/sharedBrowserStack.mjs`, using `scripts/local-hub.sh` and
`scripts/local-bridge.sh --browser-binary`). It never touches a real Hub or
bridge. A person (headless Chromium on the real UI) opens a page in a Browser
tab; an agent (Playwright `connectOverCDP` on the bridge's proxy port) clicks
with its cursor shown; the person takes control, the agent's input is refused
while reads pass, the person releases and the agent resumes; a second Browser
tab opens another page; frame rate and bandwidth are measured while the page
scrolls (idle, agent wheel, continuous scroll in the side panel and
maximized); and the tab is checked at phone width (390 px). Screenshots and
`results.json` (steps and metrics) go to `HEIMDALL_E2E_OUT`.

```sh
HEIMDALL_E2E_BIN_DIR=<ham-hub ham-bridge ham-ctl ham-dev-proxy ham-pty-host> \
HEIMDALL_E2E_PLAYWRIGHT_CORE=<playwright-core package dir> \
HEIMDALL_E2E_NATS_BIN=<nats-server, if not on PATH> \
HEIMDALL_E2E_OUT=<dir> node tests/e2e/shared_browser_e2e.mjs
```

The binaries must run on the host: with nix-portable, `nix build` outputs
only run inside its namespace. `HEIMDALL_E2E_CHROMIUM` defaults to the newest
`~/.cache/ms-playwright` Chromium; `HEIMDALL_E2E_KEEP=1` leaves the stack
running for inspection.

The desktop app was verified by hand the same way (private Hub and bridge,
a fixture agent instance whose provider binary only runs
`ham-ctl agent start-success` and stays alive, so `ham-ctl browser` runs with
a real agent token). The app ran from `electron-dist` with `HEIMDALL_UI_URL`,
`HEIMDALL_HUB_API_URL` and `HEIMDALL_DESKTOP_BROWSER_CONTROL` pointing at the
private stack, inside a headless wlroots compositor (`cage` with
`WLR_BACKENDS=headless`, Electron on `--ozone-platform=wayland`) so the
window is shown and paints without appearing on the desktop; `grim` on that
compositor captures the native webview and the cursor overlay, which a page
screenshot of the app renderer leaves out.
