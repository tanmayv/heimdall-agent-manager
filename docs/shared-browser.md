# Shared browser sessions

A **browser session** is one tab in the bridge's shared headless Chromium (the
browser on the bridge profile, see [browser-profile.md](browser-profile.md)).
The bridge owns the tab and drives it over CDP. People watch and use it from
the Heimdall UI. Agents read it at any time and take control when nobody else
holds it. The Hub relays between viewers and the bridge.

The contracts live in `src/contracts/browser_session.odin`; the bridge side in
`src/bridge/browser_session.odin`. The older `agent.stream.*` tab-share path
(`src/contracts/stream.odin`) is separate and keeps working unchanged.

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
- Sessions survive a Hub reconnect. After each connect the bridge sends
  `browser_session_announce` and the current `browser_tab_state` for every
  live session, so the Hub can rebuild its registry.
- A session ends with `browser_session_ended` when it is closed, its tab is
  closed outside Heimdall (`tab_closed`), the browser goes away
  (`browser_exited`) or CDP fails (`source_error`). `instance_ended` is
  reserved for agent sessions whose instance stops, which the agent control
  work wires up. A failed open ends with its failed result only.

## Starting the shared browser

On the first `browser_open`, the bridge connects to the profile's fixed
debugging port (`HEIMDALL_BROWSER_CDP_PORT`). If something listens there, it
attaches only after `Browser.getBrowserCommandLine` shows exactly the bridge
profile as `--user-data-dir`; a listener for any other profile is refused
(`browser_unavailable`). If nothing listens, it launches Chromium with the
documented flags (`--headless=new`, loopback debugging address, the profile
port and directory) and waits up to 15 seconds for the verified endpoint.

Binary order:

1. `[bridge] browser_binary` in the bridge config. If set but missing, the
   open fails; the bridge does not fall back to another browser.
2. `chromium`, `chromium-browser`, `google-chrome`, `google-chrome-stable` or
   `chrome` on `PATH`.
3. On Linux, the newest `~/.cache/ms-playwright/chromium-<rev>/chrome-linux*/chrome`.

With no binary the open fails with `browser_unavailable` and the bridge log
says what to set. The launched browser keeps running after the session ends
and after the bridge stops; agents share it.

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
| `browser_attach` / `browser_detach` | `session_id` | first viewer connected / last viewer left; frames flow only while attached |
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
JavaScript. The bridge keeps at most `BROWSER_MAX_FRAMES_IN_FLIGHT` (2)
unacknowledged frames per session and stays within 30 fps and 4 MB/s.
Viewers acknowledge each whole frame with `browser_frame_ack`.

## Control

One controller at a time (`browser_control_apply`):

- A person taking control always succeeds and preempts the agent or another
  person: the latest person to take holds control.
- An agent takes control only when nobody holds it (or it already does), so
  it never preempts a person.
- Only the holder can release.
- Reading (frames, tab state) never needs control.

The bridge dispatches viewer input only from the viewer that holds control
(`browser_input_allowed`). Each viewer sees control as `you`,
`another-viewer`, `agent` or `unclaimed` (`browser_control_view`).

## Implementation status

The bridge implements open, navigate, history, reload, close, tab state,
announce, results and session end. Attach/detach, frame acks, control and
viewer input are decoded and accepted, and are wired by the follow-up frame,
control and Hub work, which extend the bridge through these contracts.

## Tests

```sh
nix develop -c odin build src/contracts -build-mode:test -collection:odin_test=src -out:$HOME/.cache/heimdall-tests/contracts
nix develop -c odin build src/bridge -build-mode:test -collection:odin_test=src -define:HAM_CURL_VERSION=8.23.0 -out:$HOME/.cache/heimdall-tests/bridge
$HOME/.cache/heimdall-tests/bridge -tests:main.test_browser_hub_receive_routes_and_drains,...
```

`main.test_browser_session_real_chromium` runs only with
`HEIMDALL_TEST_CHROMIUM=/path/to/chrome`. It launches a private browser on a
temporary profile, then checks open, tab state, navigate, back, forward,
reload and close.
