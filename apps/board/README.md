# Board

Board is one shared Excalidraw canvas for a Ninjy account. Open **Board** from
**Apps**, choose the running environment, and draw. The app keeps the latest
scene in that environment's volume. Closing the tab does not clear it.

## Agent access

Use the Apps script from any agent on the same account. The script reaches the
running Board service through the app runtime, so agents do not need a public
link or a browser cookie.

```bash
ham-ctl app run board scene --env dev
ham-ctl app logs <script-run-id> --env dev
```

Read returns JSON with a revision and all Excalidraw elements, including deletion
records. To watch, pass `{"action":"watch"}` as the inputs JSON via
`--inputs-file`. Follow the script's stdout with the run's log offset. A watch
prints the initial snapshot and new revisions for about a minute. Start
another watch to pick up from the current snapshot.

To edit, pass `{"action":"edit","edit":"/path/to/edit.json"}` as the inputs.
The edit document has an `elements` array. Update an existing element using
its current `id`, `type`, `version` as `baseVersion`, and `versionNonce` as
`baseNonce`. Include the properties you want to change, such as `x` or
`strokeColor`. To delete it, set `isDeleted: true`. If the element changed
before your edit landed, re-read before retrying. To add a new element, send a
complete Excalidraw element (for example, copy one from an Excalidraw export
and give it a new ID), with `baseVersion: 0`. No base nonce is needed for a
new element.

## Run

Register the manifest at `.ninjy/apps/board.json` in Apps. Grant the dev
environment a checkout and a branch containing the committed manifest, then start
dev. The web process uses the runtime's `PORT` and `BOARD_DATA` settings.
Keep the gateway private. Do not create an app access link for this prototype.

For local development, build under `apps/board` with `npm ci && npm run build`,
then start the loopback-only service using `npm start`. It defaults to port
3333 and stores data in `.board-data/`. The browser uses WebSockets, and the
agent script uses the same service over the Apps runtime.

The prototype does not sync image files or embeds and does not support offline
edits. The saved scene is limited to 4 MiB, including deletion records. An
individual HTTP or WebSocket edit is limited to 1 MiB. A disconnected browser is view-only
until it has resynced. Each environment has one board, with no separate board
per agent.

## Compact Board operations

Send one JSON operation to the private app's `POST /api/board` endpoint, or
use `ham-ctl app run board scene --env dev --inputs-file inputs.json` and read
the script log. The inputs file is `{"action":"compact","edit":"/path/to/request.json"}`.
The request file contains the operation itself. Keep agent input small by
reusing the element IDs returned by a find or snapshot.

| Request body | Result |
| --- | --- |
| `{"op":"find","section":"Onboarding","type":"ellipse"}` | IDs, types, names when present, and direct frame memberships. Optional `name`, `bounds`, `limit`, and `offset`. |
| `{"op":"snapshot","frame":"frame-id"}` | The frame and its live members, including stable IDs, names, bounds, and useful style information. Add `"format":"raw"` for complete Excalidraw records scoped to that frame. |
| `{"op":"set","ids":["shape-id"],"frame":"frame-id","fill":"#bfdbfe"}` | The updated count and revision. Use `stroke` for outlines or `label` for a stable name. Names assigned with `label` are API names, not new text drawn on the canvas. |
| `{"op":"watch","frame":"frame-id","after":126}` | Compact change batches and the latest revision. The Apps script repeats the watch for about a minute. |

`frame` accepts a stable frame ID or unique name, and `section` accepts a unique
name. A snapshot uses actual frame relationships and omits other frames,
including shapes that only overlap the target visually. Compact bounds are
rounded to two decimals. Raw snapshots include full points and rendering data.
Use the original raw read for the full canvas.

An ID is board-wide and unchanged by moving the shape. Include `frame` on a
write if the edit should fail when the target moves out of that frame. An
optional `rev` rejects a stale read, snapshot, or write rather than applying it
to a newer scene. To edit several shapes without enumerating IDs, supply an
explicit frame or type, optionally narrowed by name. Edits are atomic and
limited to 64 targets. A no-op doesn't increment the scene revision.

Start a watch without `after` to get a current cursor. Scoped watches report
both entering and leaving the frame. When there are no matching changes,
advance the cursor without processing any scene content. Changes are retained
in bounded memory, not across a restart. If Board replies `"reset":true`, read
a fresh frame snapshot and restart from its revision. No scene snapshot is
silently sent on reset.

## Private PNG export

Send a compact operation through the existing scene script:

| Request body | Result |
| --- | --- |
| `{"op":"export","format":"png"}` | PNG of all live drawing content, fitted to drawing bounds with 10px padding. |
| `{"op":"export","frame":"frame-id","format":"png","rev":655}` | PNG clipped to that frame at the captured revision. Only actual frame members are included. |

The response contains `rev`, pixel `width` and `height`, `expires` (Unix
milliseconds), and a relative `file` such as `api/exports/opaque-id.png`.
A frame response also includes its stable `frame` ID. Resolve the file path
against the private Board app URL to retrieve the image. The script logs only
this small JSON response, never image bytes or base64. It allows up to 35 seconds
for an export. An optional revision precondition returns 409 if it is stale.

Exports capture a read-only scene snapshot before rendering, so concurrent edits
cannot change the image's reported revision. Export does not write the scene,
add drawing elements, or include pointers, selection handles, and collaboration
overlays. Frame export accepts a stable ID, uses actual membership, and clips at
the frame bounds; a visually overlapping element from another frame is excluded.
Empty boards return 404. Frames must have positive dimensions and no rotation.

The image is served through the same owner-authenticated private app gateway.
Do not create a public app access link. Files are kept in bounded process memory
for at most two minutes, with up to eight files and 32 MiB total; older files can
be evicted earlier. Restarting the service clears them. Missing or expired files
return 404. File responses disable caching.

PNG rendering uses Excalidraw's own export renderer in an isolated headless
Chromium process. It never attaches to a user's browser or account session.
Only local app assets and bundled fonts can be fetched. Each worker closes after
rendering; one export runs at a time (another receives 429). Launch is limited
to eight seconds and page/render work to twenty more. Output is fitted to at
most 4096px per side and limited to 15 MiB; excessive scene coordinates fail
validation. Browser/render failures return 503 rather than a partial image.

The app build installs a pinned Playwright Chromium runtime. For local setup:

```bash
npm --prefix apps/board ci
npm --prefix apps/board run browser:install
npm --prefix apps/board run build
```

The host needs Chromium's system libraries. `BOARD_BROWSER_EXECUTABLE` can point
to a compatible installed Chromium binary when using a managed host runtime.
A missing browser does not stop drawing or scene synchronization; export
returns a clear unavailable error. The browser's native export menu is unchanged.
