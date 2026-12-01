# Secret links to apps

Whoever has a secret link may open one published app, without an identity and without any other access. It is the only
sharing there is. Addresses and the rest of the gateway: [app-gateway.md](app-gateway.md).

Code: [links.odin](../src/hub/service/apps/links.odin), [authorize.odin](../src/hub/service/apps/authorize.odin)
(`app_authorize_link`), [app_gateway_links.odin](../src/hub/transport/http/app_gateway_links.odin),
[card_app_link.odin](../src/hub/service/card/card_app_link.odin).

```mermaid
sequenceDiagram
  participant V as Visitor
  participant G as Gateway
  participant S as Links
  V->>G: GET /__ninjy/link (what follows # stays in the browser)
  G-->>V: page: takes the token out of the address, posts it
  V->>G: POST /__ninjy/link
  G->>S: hash: active, not expired, this environment?
  G-->>V: 204 and a host-only cookie; the page goes to /
  V->>G: every request, with the cookie
  G->>S: asked again
```

## Rules

- **Token.** `applink_` and 32 bytes from the system's random source, in hex. The Hub keeps its SHA-256 and shows the URL
  once. It is in no list, log, header, query or audit entry, and reaches neither the bridge nor the app.
- **Cookie.** `__Host-heimdall_app_link` holds the token: HttpOnly, Secure, this host only, 30 days. The link decides, not the
  cookie. The gateway drops one that does not work, so the owner can sign in with the next request.
- **Reach.** The `prod` environment it was made for, through the one process with `expose: true`. Scripts, Dev runs and other
  processes are refused. A stopped app is a page; a link starts nothing.
- **Lifetime.** Until revoked, or 1 to 8784 hours. It also ends when the owner is disabled, turns apps off, or the app is archived.
- **Revoking** is final. Open streams and WebSockets end at their next check, within 5 s, also when the visitor does not read.
- **Who.** `app_authorize` with `Share`: the owner in person (browser session or user login). Agents and the Hub itself are refused
  (403). A signed-in owner is always the owner, also with a link's cookie.
- **Failures.** An unknown, expired, revoked or wrong host's token gets one answer, 403.
- **Headers.** Link pages and everything a visitor gets have `Referrer-Policy: no-referrer` and `X-Robots-Tag: noindex, nofollow`,
  whatever the app says. A browser then sends `Origin: null` with the app's own forms; the gateway puts the app's origin back
  when `Sec-Fetch-Site` is `same-origin`.

## Limits

Fixed one-minute windows, reset by a Hub restart; 429 with `Retry-After: 60`.

| What | Limit |
|---|---:|
| Requests of one link | 3000 a minute |
| Link requests of one address | 1200 a minute |
| Unknown tokens of one address; then its other link requests wait too | 20 a minute |
| Open streams of one link, of one address | 256, 128 |
| Active links of one app | 20 |

The address is the client's as a proxy named with `--forwarded-for-trusted-cidr` reports it. Its default does not count here: without the
setting `X-Forwarded-For` is ignored, and everyone behind a proxy is one address.

## API and ham-ctl

Under `/api/v1/apps/{app}/envs/prod`, owner and `apps` experiment as in [apps-api.md](apps-api.md):

| Route | ham-ctl app | What |
|---|---|---|
| `POST /links` | `link create <app> [--expires-hours <n>]` | `{expires_in_hours?}`; 201 `{link, url}` |
| `GET /links` | `link list <app>` | state and times, newest first |
| `POST /links/{link}/revoke` | `link revoke <app> <link>` | |
| `GET /links/audit` | `link audit <app>` | the newest 200 entries |
| `POST /api/v1/app-links/off` | `link off` | revokes every link of every app of the owner |

**Audit:** `created` and `revoked` with the actor; `opened` and `refused` (a token that exists but does not work) with the visitor's
address, when a token is exchanged for the cookie. The newest 500 visits of each link are kept.

**Agents** ask with an action card. Its label must be exactly what happens, and it is the card's only operation:

```bash
ham-ctl action create --title "Share Photos" --operations '[{"op":"app.link.create",
  "label":"Create a secret link, for 24 hours: anyone who has it can open app photos",
  "args":{"app_id":"photos","expires_in_hours":24}}]'
```

Without `expires_in_hours` the label says `until revoked` in place of `for 24 hours`. Only the owner can accept it, through
`POST /api/v1/cards/{card}/accept`; that answer has `app_link_url`, once. The agent does not get it. The UI takes it out of the card and shows it in a dialog
([appLinkReveal.ts](../src/ui/services/appLinkReveal.ts)).

## Limits of the idea

- Anyone who has the URL can use it and pass it on. The app runs with your user's access on your machine, and the Hub relays in
  plaintext.
- A visitor shares the address's rate limits with others behind the same address.
- The app's own code runs on the same host as the link page, so it could learn the token of a visitor. It is the owner's code.
- What a browser or an app's service worker cached stays readable there after a link ends.
