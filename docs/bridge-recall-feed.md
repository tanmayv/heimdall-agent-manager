# Bridge recall change feed

`GET /api/v1/bridge/recall/documents` requires a Bridge bearer token. The authenticated Bridge owner determines the scope. This cursor is independent of the existing task-chain search feed.

Start with `after_revision=0`. The default page size is 100, and the maximum is 500. Apply `documents` in ascending revision order, then persist `next_revision`. Request another page while `has_more` is true. Revisions may have gaps and are opaque to the client. Reading a page does not change Hub state.

The key is `(kind, id, attempt_no)`. Kinds are `task`, `handoff`, `comment`, and `memory`. A handoff uses its task ID and attempt number. Other kinds use their own ID and omit the attempt number.

Revisions are invalidations, not immutable versions of content. An `upsert` replaces the entire local document using the canonical row as of the page read. A `delete` removes it, including when a queued upsert no longer has a canonical row. Replaying a page is safe when applying revisions in order.

- Tasks expose sealed title, description, goal, and acceptance items.
- Handoffs expose sealed summary, decisions, and dead ends.
- Comments expose sealed body. Memories expose sealed title, description, and body.

Only complete vault envelopes are returned in content fields, unchanged. Absent fields and legacy plaintext are omitted, including individual entries in lists. A present armored field with invalid framing instead makes the replacement a tombstone with no content, even when a sibling field has a complete envelope. The Hub does not decrypt or persist another copy of the content. The Bridge must decrypt before indexing and must never index a token it cannot decrypt. Producer sealing and re-sealing are outside this feed.

### Memory lifecycle and usage

An approved replacement names one memory with `ham-ctl memory propose --supersedes <memory_id>`
or MCP `memories.create` with `supersedes`. Approval retires that active memory atomically.
It keeps both IDs for audit and never follows an older replacement link. The Bridge RPC
returns up to three same-scope `similar_memories` hints without sending the comparison
or its plaintext to the Hub.

Apply feed `delete` operations even if a memory's content hash has not changed. A retired
memory produces a tombstone without text, and historical upserts are also suppressed
when the canonical row is not active.

Bridge consumers call `bridge_report_memory_usage` with IDs of materialized
`MEMORY.md` entries, returned recall or prior-work entries, or citations in written
comments and handoffs. Report once per completed operation. Usage reports are
best-effort and contain only IDs and count deltas. They do not change recall revisions.

The Bridge scans for archive suggestions daily while connected. It suggests superseded
memories and active memories at least 90 days old that have never been retrieved or
cited. Delivery alone does not disqualify a memory. Set the Bridge environment variable
`HEIMDALL_MEMORY_ARCHIVE_UNUSED_DAYS` to a whole number from 1 to 3650 to override the
default. Accept a suggestion to archive the memory, or use Restore to undo the archive.
Restoring a superseded memory does not reactivate it.


## Bridge lexical consumer

The Bridge stores the chain and recall feeds in one in-memory FTS5 database,
with independent revisions. Owner, task/chain, project and agent scope,
timestamps, and applicable state travel as metadata. The Bridge applies each
recall page atomically. Each handoff produces a summary and individually
searchable decisions and dead ends, all replaced together on update or delete.
A replacement containing an envelope that cannot be opened clears that
document's old matches and contributes no searchable text. Vault lock clears
the database and both cursors. Refreshes cannot run after an explicit lock
until authorized unseal, and late pages from before the lock are rejected.
Child hits read the current parent task state from the index.

`agent.search` includes local decrypted hits in the caller's scopes and honors
task, chain and project filters. The `task` scope also includes handoffs,
decisions and dead ends. Local hits are ordered by weighted BM25, recency and
ID before the Hub stream, and overlapping IDs are returned once. Page cursors
track both streams and must be restarted if the local index changes during
paging. Only memory IDs on the returned page count as retrieved.
