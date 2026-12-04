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
edits. It limits the whole scene to 1 MiB. A disconnected browser is view-only
until it has resynced. Each environment has one board, with no separate board
per agent.
