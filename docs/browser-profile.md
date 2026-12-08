# Shared browser profile

`HEIMDALL_BROWSER_PROFILE_DIR` is the bridge's absolute browser data directory
for its current registration. Agent launches and managed shell sessions inherit
the same path. A restart leaves it in place. A different registration uses a
different directory, even with the same configured data root. If the value is
empty or absent, report **profile unavailable** and stop. Don't substitute the
user's regular profile or a temporary profile. The bridge rejects symlinks in
the configured data root itself and the managed directories below it, as well
as junctions and unsafe permissions. On Unix, a root-owned alias in a protected
parent above the data root, such as Fedora Atomic's `/home`, is resolved and the
resulting path is checked before use.

## Launch and reuse

- Use an installed compatible browser, the advertised directory and the same
  OS account, browser family and cookie encryption backend used for setup.
  Chromium calls this directory its **user data directory**, not its individual
  `Default` profile directory. Check the application's signed-in account before
  reusing its session.
- Launch headless by default, including when sharing a tab, so the shared
  browser does not depend on desktop focus or a graphical session. A step
  that requires direct desktop interaction needs a working display and the
  owner's coordination. Agents do not replace an already-running shared
  browser to switch modes; the bridge does that itself (below).
- `[bridge] browser_headless = false` in the bridge's `config.toml` makes the
  bridge launch the shared browser with a window (no `--headless=new`); the
  default is `true`. Some sign-in pages, Google's among them, refuse a
  headless browser, whose user agent says `HeadlessChrome`. Headed needs a
  display in the bridge's environment (`DISPLAY` or `WAYLAND_DISPLAY`).
  Restart the bridge after changing it. A shared browser that is already
  running in the other mode is closed and relaunched in the configured mode
  when the next shared session or agent connection needs it, unless a shared
  session or an agent CDP connection is still using it: then it is reused
  and the bridge log says the mode changes once they end. Pages open in it
  are lost on that relaunch; the profile (cookies, sign-ins) is kept.
- The bridge never launches with `--enable-automation` (which sets
  `navigator.webdriver` and shows the automation infobar) and never overrides
  the user agent or client hints; the browser reports what it is. CDP control
  needs only the debugging port.
- On Linux, the bridge forwards nonempty desktop and session-bus variables.
  Explicit shell session values take precedence, including an explicit empty
  value. Absent or empty bridge values leave the launch environment alone.
- If direct desktop interaction is needed without a usable display, report
  **display required**. Don't attempt sign-in in a disposable profile or copy
  another user's desktop session credentials.
- Keep the original unlocked OS cookie store reachable. On Linux this means the
  same Secret Service or KWallet backend and matching DBus session. On macOS
  keep the login Keychain accessible. On Windows retain the original
  user/DPAPI context. If the backend is unavailable, report **session
  unavailable** and ask for it to be restored. Don't switch password-store
  backends or overwrite the profile to recover access.

## Attach, launch, and reuse

`HEIMDALL_BROWSER_CDP_PORT` is fixed per bridge. By default it is derived from
the profile path, and the bridge can override it with `browser_cdp_port`. Never
assume a common port such as 9222. The endpoint must stay local to the bridge.

The port is served by the bridge's **CDP proxy** on `127.0.0.1`. The proxy
starts the shared browser on demand and forwards CDP to it; the browser
itself listens on a private loopback port derived from the profile, which
agents do not use. The probe and profile check below pass through the proxy
unchanged. A browser of this profile found listening on the proxy port (one
launched before the proxy existed) is closed and relaunched behind the proxy
when the next shared browser session opens; reconnect on the same port. See
[shared-browser.md](shared-browser.md#agents-and-the-cdp-proxy).

1. Probe `http://127.0.0.1:$HEIMDALL_BROWSER_CDP_PORT/json/version`. On the
   browser WebSocket at the same address and port, call
   `Browser.getBrowserCommandLine`. Require exactly one `--user-data-dir`
   argument matching `HEIMDALL_BROWSER_PROFILE_DIR`. Chromium answers that
   call only for a browser started with `--enable-automation`, which the
   shared browser is not; on its error, call `SystemInfo.getInfo` and check
   its `commandLine` string. That string must also have exactly one
   `--user-data-dir`, and its value must be exactly the profile, followed by
   a space or the end of the string (on Windows, possibly quoted). A prefix
   match such as `<profile>-other` is not a match. A browser whose
   `getBrowserCommandLine` returns a different profile is foreign; do not
   retry it the other way. If the listener exists but cannot be verified,
   stop without attaching or launching.
2. If nothing answers, the bridge is not serving the proxy: report
   **browser unavailable**. Do not launch a browser on that port (the bridge
   would close it) or on any other. If the browser cannot start because the
   profile is busy, report **browser busy**. Never remove lock files.
3. Configure the agent's MCP server to run pinned
   `npx -y @playwright/mcp@0.0.86 --cdp-endpoint` with the verified endpoint
   as its next argument. Expand the bridge port in the configuration. No
   launcher helper or global install is needed.

## Shared control

People use the same browser from the **Browser** tab of the Heimdall side
panel: pages they open there, agent tabs shared with `ham-ctl stream share`
(below) and tabs agents open with `ham-ctl browser open`. Such a tab is a
browser session with one controller at a time. Agents use sessions with the
`ham-ctl browser` commands (see Agent browser commands in
[shared-browser.md](shared-browser.md)), which follow the same rules:

- A person's **Take control** always succeeds, also while an agent is using
  the tab. While a person holds control, the proxy refuses the agent's input
  and navigation on that tab (`Input.*`, `Page.navigate`, `Page.reload`,
  history navigation, closing the tab) with a CDP error containing
  `human has control, wait`. Reads (DOM, screenshots, target lists) and
  script still pass.
- An agent that gets the error waits: it stops input on that tab, keeps
  reading if useful and retries every few seconds. Its commands work again
  once the person releases control or leaves. It never switches to another
  tab, port or the browser's private port to get around it.
- People see the agent's pointer and clicks as an **Agent** cursor.

Tabs that are not browser sessions (an agent's own, unshared tabs) are never
gated.

## Sharing an agent tab

`ham-ctl stream list --sources tabs` lists the shared browser's tabs and
`ham-ctl stream share --tab <cdp-target-id>` shares one of them. The bridge
adopts the tab as a browser session for the agent (it attaches to the tab;
it does not open a new one) and prints a link,
`<Heimdall UI>/#/streams/<session-id>`. Opening it takes the owner to the
agent's conversation with the tab live in a Browser tab of the side panel,
under the shared control above. Sharing the same tab again returns the same
link. The share ends with `ham-ctl stream stop <session-id>`, when the tab
closes, or when the agent instance stops; the tab itself stays open. Each
share uses one of the bridge's eight browser session slots.

The sharing agent's pending secure forms appear over the page in that
Browser tab as well as in chat, so the owner can answer them while watching.
Passwords still go through secure forms, never through the page: a person's
input in the Browser tab passes through the Hub without secure-form
encryption.

The bridge itself starts or attaches to the same browser the same way when
the Heimdall UI opens a shared browser session; see
[shared-browser.md](shared-browser.md). It uses `[bridge] browser_binary` when
set (a missing file is an error, never a fallback), otherwise Chromium on
`PATH`, otherwise Chrome, Chromium, Edge or Brave in their standard install
locations (macOS `/Applications` and `~/Applications`; Windows
`%ProgramFiles%`, `%ProgramFiles(x86)%` and `%LOCALAPPDATA%`), otherwise the
newest Playwright Chromium under `~/.cache/ms-playwright` (Linux),
`~/Library/Caches/ms-playwright` (macOS) or `%LOCALAPPDATA%\ms-playwright`
(Windows).

Use only your own tab. Leave the shared browser running. Never close another
tab or the shared browser. For confidential
input, use the secure-form script in the [credential and browser skill](../src/prompts/skills/credential-and-browser-use/SKILL.md).
Do not type or fill secrets through Playwright MCP.

Agents on one registration share authenticated access as the same OS account.
Never attach the profile, cookies or diagnostics containing session data to an
artifact, transcript or agent-shared backup. Browser logout or owner cleanup
revokes local reuse independently of the credential vault.

## If a shared tab stops updating

The Browser tab draws a new frame only when the page changes; a settled page
keeps its last frame, which is current. When the viewer connection drops the
tab shows **Reconnecting** over the last frame and retries with backoff. When
the bridge goes offline it shows that the bridge is offline and retries every
five seconds until the bridge re-announces the session. A share whose tab
closed or whose agent stopped shows that the page has ended. Closing the
Browser tab or switching to another side-panel tab disconnects only that
viewer; the session keeps running.
