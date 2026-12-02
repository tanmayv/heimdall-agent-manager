# App gateway

Each app environment has its own host, `https://<label>-app.<domain>/`, which the Hub answers for its owner and for who has a [secret link](app-links.md). Setup, DNS and
proxy: [SELF_HOSTING.md](../SELF_HOSTING.md) 1.6c. Runs: [app-runs.md](app-runs.md).

Code: [app_host.odin](../src/hub/domain/app_host.odin) (which host is an app's),
[gateway.odin](../src/hub/service/apps/gateway.odin) (what may be opened),
[app_gateway.odin](../src/hub/transport/http/app_gateway.odin) (requests and sign-in), `tunnel_relay` in
[shell_session_handlers.odin](../src/hub/transport/http/shell_session_handlers.odin) (shared with previews).

```mermaid
flowchart LR
  R["Request"] --> H{"Host fits --app-origin?"}
  H -- no --> HUB["Preview host, then Hub routes"]
  H -- yes --> L{"label of an app?"}
  L -- no --> N["404"]
  L -- yes --> O{"own site, or a link?"}
  O -- no --> F["403"]
  O -- yes --> S{"signed in on this host?"}
  S -- no --> B["sign-in bounce (page) or 401"]
  S -- yes --> A{"app_authorize Open"}
  A -- no --> N
  A -- yes --> E{"exposed process healthy?"}
  E -- no --> P["503 page; nothing is started"]
  E -- yes --> T["bridge tunnel"]
```

## Rules

- **Host first.** An app host is recognised before any Hub route, `OPTIONS` or the preview host, also with a wrong port, a trailing
  dot or more labels. Those are 404. No Hub API or page exists there.
- **Label.** 8 characters of `a-z` and `2-9` without `i`, `l`, `o`, stored with the environment when it is made and never
  changed. Names such as `www`, `auth` or `api` are not labels. The pattern may not cover the Hub's, the preview's or the
  identity provider's hosts.
- **Target.** The newest run of the environment, its only process with `expose: true`, healthy, at the endpoint of its current
  start. Bridge, session and port are stored state: the tunnel goes to the bridge that process runs on, also when the
  run is on several machines. A machine of the run that is away closes the page only when it is the exposed process's. Opening an app never starts it. An app that exposes several processes has no page.
- **Sign-in** is the preview ticket flow with the label as audience: `<ui>/api/v1/app-auth/start`, then
  `<app host>/__ninjy/auth`. The cookie `__Host-heimdall_app` is valid on that host only. Paths under `/__ninjy/` never reach the app.
- **Who.** `app_authorize` with `Open`: the owner. Others get the same 404 as for no app, unless they have a working
  [secret link](app-links.md).
- **Other sites** (other apps and previews too) may link to an app. Their requests, forms, WebSockets and frames are refused;
  only the Hub's UI may frame an app.
- **To the app:** an allowed list of headers. Hub, preview, gateway and `authentik_` cookies, device signatures and client-sent
  identity or `X-Forwarded-*` headers are dropped. The app's own cookies and `Authorization` pass.
- **From the app:** `Domain` is removed from `Set-Cookie`, cookies with the Hub's names and `Clear-Site-Data` are dropped, and
  redirects to its loopback address become paths.
- **Caching:** no shared cache (a CDN such as Cloudflare in front of the Hub) may store an app's answer, since every page is
  the owner's or a secret link's. The final response gets one `Cache-Control` (several are merged): none becomes `private`,
  `public` becomes `private`, and `private` is added unless `private` or `no-store` is already there. Other directives stay
  (`public, max-age=3600` becomes `private, max-age=3600`); `private="<fields>"` becomes plain `private`. Browsers still cache as
  the app says. Previews are not changed. Code: `_app_cache_control`.
- **Requests** with a method that is no token, a `Content-Length` that is not plain digits, or control characters are 400. Bytes after the
  body are dropped.
- **WebSockets:** what the visitor sends reaches the app only after its 101. Any other answer to an upgrade ends the tunnel.
- **Streams** (long responses and WebSockets) are checked again every 5 s and end on stop, restart, another version, logout
  or a lost right, also while the visitor does not read. Bad health alone does not end one.
- **Hub and preview host** refuse every request whose `Origin` is an app host.

## Limits

- Without sign-in, 404 and the sign-in bounce tell an existing label from a missing one. Labels are random and also visible in
  DNS queries.
- A browser still lets an app's code set cookies for the parent domain and send requests without `Origin` (images) to
  sibling hosts; see the same-site notes in SELF_HOSTING.md.
- A visitor who takes nothing for 60 s is cut off, and so is one who falls more than 32 MiB behind the app. The bridge is not slowed
  down, so a large download over a slow connection can end early; apps should support `Range`.
- **Apps must not trust the client's address.** Every connection comes from loopback and `X-Forwarded-For` is the Hub's own peer, usually
  `127.0.0.1`: an app that trusts local clients would trust every visitor.
- The Hub relays in plaintext between the browser and the bridge.
- A plain response with no data for 120 s ends, as for previews.
