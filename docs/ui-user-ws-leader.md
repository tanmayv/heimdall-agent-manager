# One user event socket per browser (leader tab)

The UI opens one `/api/v1/user-ws` socket per browser and user, not one per tab
(budgets design Q0, section 5). Code: `startUserWsBrowserConnection` in
`src/ui/api/useUserWebSocket.ts`. Tests: `tests/ui_user_ws_leader_test.ts`.

## How it works

- Tabs of one user request the Web Lock `heimdall:user-ws:<user id>`. The holder is the
  leader and is the only tab with a socket.
- The leader posts every frame and its connection status on the BroadcastChannel of
  the same name. Followers handle relayed frames with the same code a socket of their
  own would use (stream tracking, resync, `handleUserWsEvent`).
- A tab that joins asks the leader for its state and runs the initial resync from
  there.
- When the leader tab closes or crashes, the browser hands the lock to the next tab.
  That tab connects with the last catalog cursor it saw, and every tab runs the
  reconnect resync.
- The leader posts a tick every 25 s. A visible follower that hears nothing from the
  leader for 70 s (a frozen background tab) steals the lock. The old leader steps
  down when it wakes.
- Without Web Locks or BroadcastChannel, each tab opens its own socket as before.

## Close codes

| Close | UI behaviour |
|---|---|
| `4409` replaced | The hub closed this user's oldest socket for a newer one. No reconnect until the app is focused again (a focus on any tab of this browser). `online` does not resume it. |
| `1013` | Retried with backoff, but not sooner than `retry_ms=<n>` (or `retry_after_ms=<n>`) in the close reason, capped at 5 minutes. |
| `4401` / `4403` | Unchanged: stop, signed out / denied. |

## Manual browser check

Use a Chromium-based browser and Firefox; both support Web Locks and BroadcastChannel.

1. Sign in and open the app in three tabs.
2. DevTools → Network → WS, in each tab: exactly one tab shows an open
   `/api/v1/user-ws` socket. In that tab's console,
   `await navigator.locks.query()` lists `heimdall:user-ws:<user id>` under `held`. In the
   other tabs it is under `pending`.
3. In a follower tab, change something from another device or with `ham-ctl` (for
   example, comment on a task that tab shows). The follower updates without a socket
   of its own.
4. Close the leader tab. Within about a second another tab opens a socket whose URL
   carries `catalog_cursor=` when the hub sent one, and the views in every remaining
   tab refresh.
5. Frozen leader: in the leader tab, open DevTools → Sources and pause script
   execution. Switch to another tab and keep it visible. After about 70 s that tab
   opens a socket. Resume the paused tab: its socket closes and it follows.
6. Fallback (also covered by the test): with DevTools → Sources → Overrides, prepend
   `delete Navigator.prototype.locks;` to the app's entry script and reload every tab.
   Each tab now opens its own socket.
7. `4409`: open the app in more browsers or profiles than the hub's `ws.user` cap per
   user (8, Free 4) once the hub enforces it. The oldest browser's socket closes with
   `4409`, its status shows the replaced message, and it does not reconnect until one
   of its tabs is focused.
