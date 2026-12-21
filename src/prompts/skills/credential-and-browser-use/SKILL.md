---
name: credential-and-browser-use
description: Drive the bridge's shared Chromium with `ham-ctl browser` (tabs, snapshot, screenshot, record video, click, type), reuse its profile and request confidential form values without exposing them to agent tools.
---

# Browser and confidential input

Use the shared Chromium only for the requested account and site. Agents on the
same registration run as the same OS user and share authenticated access. This
is a trusted bridge convention, not isolation between agents.

## Browser commands

Use `ham-ctl browser` for ordinary browsing: it needs no CDP client,
Playwright or MCP server. Each tab is a **browser session** that the owner can
watch and use in the **Browser** tab of the Heimdall side panel.

```sh
ham-ctl browser tabs                         # your sessions and the owner's open Browser tabs
ham-ctl browser open https://example.com/    # prints the session id, then a Browser-tab link
ham-ctl browser snapshot <id>                # accessibility tree with refs like [ref=e42]
ham-ctl browser click <id> --ref e42
ham-ctl browser type <id> --ref e57 --text "search words" --submit
ham-ctl browser screenshot <id> --out /tmp/page.png
```

| Command | Does |
| --- | --- |
| `tabs [--json]` | Lists session `id`, `control` (`none`, `person` or `agent`), `opened_by` (`person` or `you`), `backing`, title and URL |
| `open <url>` | Opens a new tab (http(s) or `about:blank`); prints the session id and a link that opens it for the owner. It closes when your instance stops |
| `navigate <id> <url>`, `back`, `forward`, `reload <id>` | Waits up to 15 s for the page to load, then prints URL and title (`(still loading)` when it did not finish) |
| `close <id>` | Closes the tab; a tab you shared with `stream share` is only unshared |
| `snapshot <id> [--format text\|json]` | The page as a compact accessibility tree: role, name, value, states and a `ref` per element |
| `screenshot <id> [--full-page] [--out f.png] [--artifact [--name n]]` | Full-scale PNG (default path in `$TMPDIR`); `--artifact` also uploads it as an image artifact |
| `click`, `hover <id> (--ref r \| --x px --y px)` | Points at the element's centre (scrolled into view) or at viewport CSS pixels |
| `type <id> --text t [--ref r \| --x --y] [--clear] [--submit]` | Clicks the target first (if given), `--clear` selects all and deletes, `--submit` presses Enter |
| `press <id> <key>` | `Enter`, `Tab`, `Escape`, `ArrowDown`, `F5`, `a`, `Control+a`, `Shift+Tab` ... |
| `scroll <id> --dy px [--dx px] [--ref r \| --x --y]` | Wheel scroll at the target or the viewport centre; positive scrolls down or right |
| `record start <id> [--max-seconds N]` | Starts recording the tab to video (default 120 s, at most 600; capture stops by itself at the limit). One recording per tab, two per bridge |
| `record stop <id> [--out f.mp4] [--artifact [--name n]]` | Stops and saves an H.264 MP4 (default path in `$TMPDIR`); `--artifact` uploads it as a `video` artifact that plays inline |

- Refs come from the latest snapshot and stay valid while the element exists.
  After navigation or a large page change, take a new snapshot; a gone element
  fails with `stale_ref`.
- You see your own sessions and the owner's; other agents' sessions are not
  listed.
- Exit codes: `0` done, `1` failed (the reason is on stderr), `2` usage,
  `3` a person has control of the tab (see **Shared control**).
- Do not type secrets with `type`; use **Request values privately**. Do not
  snapshot, screenshot or record a page while secret inputs are populated.
- Recording needs ffmpeg on the bridge (`encoder_missing` otherwise). A
  recording works with nobody watching and while a person has control; frames
  arrive only when the page changes, so a still page makes a small video.
  Videos over the 15 MiB artifact limit are not uploaded: the MP4 stays at the
  printed path and the command exits 1; record a shorter stretch to upload.
  A rare video too large to pass back stays on the bridge's disk until it
  restarts; pass `--out` to copy it somewhere lasting.

## In a sandbox

In a sandbox box the shared browser is outside your boundary, so the owner
decides. Use the same `ham-ctl browser` commands.

- The first command shows the owner a browser access card. The command waits
  up to 2 minutes for the answer; do not interrupt or repeat it meanwhile.
- **Allow** runs the command, and the following ones need no new card while
  your instance runs (or for the whole task chain, if the owner chose that).
- **Deny** or no answer fails the command with exit 1 and the reason
  (`capability_refused`). Do not loop on it: say what you need the browser
  for and ask the owner, or carry on without it.
- Raw CDP and Playwright connect to `http://127.0.0.1:9222` in the box
  (`HEIMDALL_BROWSER_CDP_PORT` and the profile checks below do not apply
  there). Each connection asks the same way and is covered by the same
  chain-wide answer.
- `secure-form` and `stream share` are not available in a sandbox. A
  recording too large to pass back fails; record a shorter stretch.

## Raw CDP and Playwright

Use the proxy directly only for what the browser commands do not cover.
`HEIMDALL_BROWSER_CDP_PORT` is the bridge's **CDP proxy** on `127.0.0.1`. It
starts the shared browser on demand and forwards CDP to it; the browser
itself listens on a private port you do not use.

1. Require `HEIMDALL_BROWSER_PROFILE_DIR` and `HEIMDALL_BROWSER_CDP_PORT`.
   Probe `http://127.0.0.1:$HEIMDALL_BROWSER_CDP_PORT/json/version`.
   Connect to the browser socket on that same loopback port and call
   `Browser.getBrowserCommandLine`. The shared browser runs without
   `--enable-automation`, so Chromium refuses that call with an error; then
   call `SystemInfo.getInfo` and read its `commandLine` string instead.
   Require exactly one `--user-data-dir` equal to the bridge-provided path.
   In the string, the path must be followed by a space or the end; on
   Windows, it may also be quoted. Never accept a prefix match. Do not
   attach if the listener responds but identity is missing or wrong. Do not
   log its command line or switch to a different port or profile.
2. If nothing answers on the port, the bridge is not serving the proxy:
   report **browser unavailable**. Do not launch your own browser on that
   port or any other; the bridge closes a browser it finds on its proxy port.
   If the probe reports a busy profile or the browser cannot start, report
   **browser busy**. If a step requires direct desktop interaction, report
   **display required** and coordinate with the owner. If the original OS
   cookie store is unavailable, report **session unavailable**. Never delete
   native locks or kill, restart or close the shared browser.
3. When you need Playwright, configure the agent's Playwright MCP server to
   run the following command with the bridge's actual port expanded in the
   config arguments. No global install, launcher helper or browser controller
   is needed.

   ```bash
   npx -y @playwright/mcp@0.0.86 --cdp-endpoint "http://127.0.0.1:$HEIMDALL_BROWSER_CDP_PORT"
   ```

   Create a tab for this operation and use only that tab. Check the active
   account before acting. Do not read or save cookies, share screenshots of
   confidential inputs, or use MCP type/fill/evaluate tools for secrets. Do
   not snapshot the page while secret inputs are populated.

## Shared control

People see and use browser tabs in the **Browser** tab of the Heimdall side
panel: pages they open there, and your tabs once you share them (see
**Share a live browser tab**). One controller at a time:

- A person can **Take control** of such a tab at any time, also while you are
  using it. While they hold it, the proxy refuses your input and navigation
  on that tab (`Input.*`, `Page.navigate`, `Page.reload`, history, closing
  the tab) with a CDP error containing `human has control, wait`. Playwright
  reports it as `Protocol error (...): human has control, wait`. The browser
  commands refuse `click`, `hover`, `type`, `press`, `scroll`, `navigate`,
  `back`, `forward`, `reload` and `close` with exit code `3` and the same
  message.
- When you see that error, **wait**: stop input and navigation on that tab,
  tell the owner in chat what you were about to do if it matters, and retry
  every few seconds until the command succeeds (the person has released
  control). Reading still works meanwhile (DOM, snapshots, screenshots). Do
  not work around it with another tab, a script, a different port or the
  browser's private port.
- Your commands work again as soon as the person releases control or leaves
  the tab. You can never take control from a person.
- People see where you point and click as an **Agent** cursor on the page.
  Script (`Runtime.evaluate`) is not gated; do not use it to change a page
  someone is controlling.

## Request values privately

Prepare a public form JSON and trusted Bash script at an absolute path. There
is no manifest. The form displays and signs the script path and purpose. Only
public text belongs in the schema, command, chat, or script source. Treat every
submitted field as confidential.

```json
{"version":1,"purpose":"Sign in to the requested service in the shared browser.","fields":[{"id":"password","label":"Password","type":"password"}]}
```

```bash
ham-ctl secure-form run --form form.json --script /absolute/path/login.sh \
  --timeout 180 --execution-timeout 60
```

As soon as the command prints the owner link, post it in chat with one line explaining what the form is for. The link requires the owner’s Hub session and is not a bearer token. Share only the link and context, never form values or raw command output.

The Bridge runs `bash <script>` in its parent directory with the agent's usual
environment, supplying one versioned JSON object on private stdin. Do not put
values in files, environment, arguments or diagnostics. Never enable tracing or
print values. Both bounded stdout and stderr are returned to the agent, even
on script failure.

After a confirmed terminal failure, check the destination for side effects
before retrying. If appropriate, edit the script in place and explicitly run:

```bash
ham-ctl secure-form retry --request REQUEST_ID --after-attempt ATTEMPT
```

The same instance and task can retry the same path and purpose for five minutes
from original answer receipt. Retries do not extend the window, prompt again,
or replay automatically. After expiry, ask for fresh input with a new form.
Do not automatically retry an uncertain outcome. Stop and report passkey or
CAPTCHA challenges for the owner to complete on the shared browser.

| Fixed CLI code | Meaning |
| --- | --- |
| 0 | Success |
| 20 | Invalid request or unauthorized |
| 21 | Declined |
| 22 | Form response expired |
| 23 | Cancelled |
| 24 | Not delivered |
| 25 | Stdin delivery failed |
| 26 | Script failed |
| 27 | Script execution timed out |
| 28 | Outcome unknown or prior attempt unresolved |
| 29 | Retention expired, request fresh input |

The CLI reports the child's numeric exit separately when available. Codes
25–28 can leave external effects. Generic CLI startup errors 1 and 2 do not
establish whether a script ran.

## Fill only the verified tab

This Bash example requires Node with the built-in WebSocket API. Before
requesting values create a public `login-target.json` next to the script with `origin` and
`target_id` set to the exact origin and CDP target ID of the tab you created. Adapt the reviewed
form selectors and field mapping to the intended page. Require HTTPS outside
an isolated loopback test. Keep the script on the bridge and do not forward
the CDP endpoint.

```bash secure-form-fill
#!/usr/bin/env bash
node --input-type=module - 3<&0 <<'NODE'
import { readFileSync } from 'node:fs';

// Public values only. Replace these with the intended site and owned tab.
let EXPECTED_ORIGIN, TARGET_ID;
const port = process.env.HEIMDALL_BROWSER_CDP_PORT;
const profile = process.env.HEIMDALL_BROWSER_PROFILE_DIR;
let socket;
const pending = new Map();
const contextIds = new Map();
let id = 0;

function cdp(method, params = {}, sessionId) {
  return new Promise((resolve, reject) => {
    const call = ++id;
    pending.set(call, { resolve, reject });
    socket.send(JSON.stringify({ id: call, method, params, sessionId }));
  });
}

try {
  ({ origin: EXPECTED_ORIGIN, target_id: TARGET_ID } = JSON.parse(readFileSync('login-target.json', 'utf8')));
  if (!/^\d{1,5}$/.test(port ?? '') || +port < 1 || +port > 65535 ||
      !profile || !/^[\w-]+$/.test(TARGET_ID ?? '')) throw Error();
  const endpoint = `127.0.0.1:${port}`;
  const response = await fetch(`http://${endpoint}/json/version`, { redirect: 'error' });
  if (!response.ok) throw Error();
  const { webSocketDebuggerUrl } = await response.json();
  const path = new URL(webSocketDebuggerUrl).pathname;
  if (!/^\/devtools\/browser\/[\w-]+$/.test(path)) throw Error();
  socket = new WebSocket(`ws://${endpoint}${path}`);
  socket.addEventListener('message', ({ data }) => {
    const reply = JSON.parse(data);
    if (reply.method === 'Runtime.executionContextCreated') {
      const { id, uniqueId } = reply.params.context;
      contextIds.set(id, uniqueId);
    } else if (reply.method === 'Runtime.executionContextsCleared') {
      contextIds.clear();
    } else if (reply.method === 'Runtime.executionContextDestroyed') {
      contextIds.delete(reply.params.executionContextId);
    }
    const call = pending.get(reply.id);
    if (!call) return;
    pending.delete(reply.id);
    if (reply.error) call.reject(Error());
    else call.resolve(reply.result);
  });
  socket.addEventListener('close', () => {
    for (const call of pending.values()) call.reject(Error());
    pending.clear();
  });
  await new Promise((resolve, reject) => {
    socket.addEventListener('open', resolve, { once: true });
    socket.addEventListener('error', reject, { once: true });
  });
  let argv = null;
  try {
    ({ arguments: argv } = await cdp('Browser.getBrowserCommandLine'));
  } catch {} // Refused without --enable-automation; use the command-line string.
  if (argv) {
    const profiles = argv.filter(arg => /^--user-data-dir(?:=|$)/.test(arg));
    if (profiles.length !== 1 || profiles[0] !== `--user-data-dir=${profile}`) throw Error();
  } else {
    const line = ` ${(await cdp('SystemInfo.getInfo')).commandLine ?? ''} `;
    const flags = line.match(/[ "]--user-data-dir(?=[= ])/g) ?? [];
    const forms = [`--user-data-dir=${profile} `, `--user-data-dir="${profile}" `, `"--user-data-dir=${profile}" `];
    if (flags.length !== 1 || !forms.some(form => line.includes(` ${form}`))) throw Error();
  }
  const { sessionId } = await cdp('Target.attachToTarget', { targetId: TARGET_ID, flatten: true });
  await cdp('Runtime.enable', {}, sessionId);
  const { frameTree } = await cdp('Page.getFrameTree', {}, sessionId);
  if (new URL(frameTree.frame.url).origin !== EXPECTED_ORIGIN) throw Error();
  const { executionContextId } = await cdp('Page.createIsolatedWorld', {
    frameId: frameTree.frame.id, worldName: 'heimdall-secure-form'
  }, sessionId);
  // Use the unique context identity rather than a numeric ID that Chromium can recycle.
  const context = contextIds.get(executionContextId);
  if (!context) throw Error();
  const { version, values } = JSON.parse(readFileSync(3, 'utf8'));
  if (version !== 1 || typeof values?.password !== 'string' || !values.password) throw Error();
  const result = await cdp('Runtime.evaluate', {
    uniqueContextId: context,
    expression: `(${((expected, password) => {
      if (location.origin !== expected) return false;
      const form = document.querySelector('form#login');
      const input = form?.querySelector('input[type=password][name=password]');
      const submit = form?.querySelector('button[type=submit]');
      if (!input || !submit || submit.form !== form || input.form !== form ||
          input.disabled || input.readOnly || submit.disabled ||
          (submit.hasAttribute('formmethod') ? submit.formMethod : form.method) !== 'post' ||
          !['', '_self'].includes(submit.hasAttribute('formtarget') ? submit.formTarget : form.target) ||
          new URL(submit.hasAttribute('formaction') ? submit.formAction : form.action).origin !== expected) return false;
      input.value = password;
      form.requestSubmit(submit);
      return true;
    }).toString()})(${JSON.stringify(EXPECTED_ORIGIN)}, ${JSON.stringify(values.password)})`,
    returnByValue: true
  }, sessionId);
  if (result.exceptionDetails || result.result?.value !== true) throw Error();
} catch {
  // Never print rejected CDP responses, exceptions, page content or values.
  process.exitCode = 1;
} finally {
  socket?.close();
}
NODE
```

A zero script exit means the submission was initiated. Separately verify the
expected signed-in state without reading the secret values.

## Share a live browser tab

A tab you open with `ham-ctl browser open` is already visible to the owner:
send them the link it prints. Share a tab you created yourself over CDP when
the owner wants to follow or help with what you are doing. Confirm that the target is the tab you are working in, not another
agent's tab in the shared Chromium profile.

```sh
ham-ctl stream list --sources tabs
ham-ctl stream share --tab <cdp-target-id>
```

Send the exact link printed by `stream share` to the owner in Heimdall chat.
It opens your conversation with the tab live in a **Browser** tab of the side
panel. Sharing the same tab again returns the same link. The link is not a
credential: only the signed-in Heimdall owner can open it. Each share is one
of the bridge's eight browser sessions (people's pages count too); with none
free, `stream share` fails with `unavailable`.

The owner watches the page itself (not browser chrome or OS dialogs) and can
**Take control** to act in it, for example to complete a sign-in step you
cannot do. Follow **Shared control** while they hold it. Their input passes
through the Hub in memory without secure-form encryption: keep using secure
forms for passwords. Your pending secure forms also appear over the page in
that Browser tab, so the owner can fill them in while watching.

Anything visible on the page is visible to the owner while they watch,
including account details and codes. A secure form does not hide the page.
Do not put unmasked secret values on screen or share a tab whose visible
content the owner should not see. The Hub relays the page without recording
frames.

The share lasts until you run `ham-ctl stream stop <id>` with the ID at the
end of the link, the tab closes, or your agent instance stops. Stopping the
share leaves your tab open. Frames flow only while someone is watching.
