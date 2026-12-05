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

## Point, circle, and temporary focus

Use the same compact Apps script for these operations:

| Request body | Result |
| --- | --- |
| `{"op":"point","id":"shape-id"}` | `{"ok":true}`; a pointer marks the target for 5 seconds. |
| `{"op":"circle","section":"Onboarding","name":"Review"}` | A circle surrounds the uniquely named shape for 5 seconds. |
| `{"op":"circle","frame":"frame-id"}` | Marks the frame itself. |
| `{"op":"focus"}` | Current transient focus and an opaque cursor. |
| `{"op":"focus","after":"returned-cursor"}` | Waits up to 15 seconds for a focus change, independently of scene changes. |

Use an ID or a name; supplying both is rejected. A name matches exactly and must be unique within
the requested frame, or across the board if no frame is supplied. Use compact
`set` with `label` to give a shape an explicit API name. Duplicate names return
HTTP 409 with up to eight candidate IDs; missing or deleted targets return 404.
An ID outside an explicitly requested frame returns 409. No geometry is needed
or accepted in point/circle requests.

Choose **Annotate**, then drag an ellipse around a single shape or frame.
The ellipse is a separate interaction layer: ordinary drawing remains available
after the gesture, and Escape cancels. A target must be fully enclosed, including
its rotated bounding box. An enclosed frame represents its children, and an
enclosed shape represents its bound text. Several unrelated enclosed objects
produce `choices`, with no selected target; an empty gesture or more than eight
candidates clears focus. Small or cancelled drags do not choose a target.
This is conservative enclosure, rather than recognition of freehand strokes.

A successful gesture sends just the target IDs through the live connection.
For example a focus response contains
`{"cursor":"opaque","focus":{"source":"user","kind":"circle","target":{"id":"shape-id","type":"rectangle","frame":"frame-id"},"expires":1796400000000}}`.
Names, when present, are limited to 80 characters. Ambiguity replaces `target`
with `choices`; expired or cleared focus is `null`. Treat focus as a short-lived
reference, never as authorization to edit. Use an explicit ID and a revision or
frame guard for a later write.

The compact Apps script follows focus changes for about a minute, printing only
cursor changes. User focus expires after 15 seconds; agent markers expire after
5 seconds. The latest focus replaces the previous one, across viewers and agents.
Expiry and reconnects use the current state, with no event replay. Focus is
in memory and disappears on server restart. A new server changes the cursor.
Markers follow current element bounds, pan, and zoom; they do not move the view.
Deleting the selected target clears focus.

Focus uses neither scene storage nor scene revisions, and creates no drawing
elements or undo entries. Existing scene watches continue to report only drawing
edits. The private app gateway and same-owner Apps authorization are unchanged.

For a manual Dev check, record the scene revision, point and circle a known ID,
and check that each marker disappears. Repeat a name in two frames: an unscoped
name must fail and a scoped name must identify the correct shape. Annotate one
shape, a whole frame, several unrelated shapes, and empty space while watching
`focus`. Check the returned target, choices, and clear event respectively, then
confirm the scene revision is unchanged. Pan or zoom while a marker is active
to check anchoring. A signed-in app browser is needed to verify the private
gateway; an Apps script can independently verify the compact operations.

## Deleted-element cleanup and generations

Board keeps deletion records for at least ten minutes. Once editing has been
idle for five seconds, cleanup can replace the saved scene atomically if expired
records total at least 256 KiB, or at least 64 KiB while the saved scene is
3 MiB or larger. Eligibility is checked five seconds after startup and every
30 seconds thereafter. Active editing defers cleanup. Live records and recent
deletions are retained verbatim.

Deletion age uses server-owned timestamps, persisted separately from elements.
Existing legacy deletion records use their saved update time on first load;
missing, invalid, or future timestamps start their retention window at load.
New browser/agent deletes are timed by the server, so a supplied element update
time cannot age a new deletion prematurely. Logs report checkpoint revision,
generation, deleted-record count, and reclaimed bytes without element contents.

A checkpoint increments both the scene revision and its persisted `generation`.
Connected browsers replace their canvas instance and resync before editing,
discarding active gestures and undo/replay history. Recent deletes support normal
undo before that checkpoint; their records survive it, but the browser's old undo
stack does not. Pruned records cannot be recovered through Board undo. Reloading
or reconnecting also clears stale undo history. An older app tab must reload
after rollout before it can edit a compacted board.

Raw reads now return `generation` with `revision` and `elements`. For every raw
edit, send the generation from the scene used to prepare the patch:

```json
{
  "generation": 1,
  "elements": [
    {
      "id": "shape-id",
      "type": "rectangle",
      "baseVersion": 4,
      "baseNonce": 123456,
      "strokeColor": "#1d4ed8"
    }
  ]
}
```

Before the first checkpoint (generation zero), legacy edits remain compatible.
After it, an omitted or stale generation returns HTTP 409 with `reset: true`
and the current generation, without any partial write. Read the scene again
and reconsider the edit; never stamp an old patch with a newly read generation
without reconciling its target. The Apps scene script passes the supplied edit
unchanged and does not silently add a generation. The live browser write path
uses the same fence.

Compact reads and edits return the generation. A compact operation can include
it as a precondition. An unbound compact `set` still works because it resolves
only existing live targets and cannot add or resurrect an element. Compact
watches carry `generation` alongside `after`; an old or missing generation on
a post-checkpoint cursor returns `reset: true`. Read a fresh snapshot after a
reset. The Apps compact watch carries the returned generation automatically.
Raw scene watches receive the new full checkpoint through its new revision.

The 4 MiB scene and 1 MiB edit limits remain in force. Cleanup affects only the
active saved scene; exported copies and separate backup/history systems are
unchanged.

## Text sizing

Agents don't need to measure text. Send `text`, `originalText`, `fontSize`,
`fontFamily` and a rough `width` and `height`; an open Board browser fits them
with Excalidraw's own font measurement once that font has loaded.

- **Free text** (`autoResize: true`) grows to its measured lines. The left, center
  or right anchor and the top edge stay where they were placed.
- **Fixed-width text** (`autoResize: false`) keeps its width, wraps from
  `originalText`, and grows downwards.
- **Bound labels** (`containerId`) wrap to their shape's width. The shape itself
  is never resized or moved. If a label needs more height than its shape, the
  browser shows a notice; resize the shape to show all of it.
- Fonts are never shrunk, and bounds that are already big enough are left alone,
  so viewers with slightly different font rendering can't trade corrections.

A viewer saves a correction only for text that arrived from an agent edit, once
per element version, as a normal versioned change. The server applies it only on
top of the exact version it was measured from, so it can never replace a newer
edit, a move or a deletion. An agent edit that races a correction fails like any
other stale edit; read again and retry. Text loaded from a saved scene, or
received from another browser, is only corrected on screen and is not written
back. Connecting, reloading, panning and zooming never write the scene.

Limits: measuring needs a connected browser. Until one has fitted an agent's
text, a raw read returns the geometry the agent sent. Existing saved drawings
are not migrated in bulk; their text is fitted on screen only. Elements sent
without an Excalidraw `index` are given one by the first browser, which is an
ordinary write.
