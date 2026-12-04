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

### Task-history hiccups

The Bridge derives review, blocker, abandoned-approach and churn hits in
memory. Each hit points to the task and its original event or scope decision,
with the attempt number when available. A review followed by approval or a
block followed by an answer links both events. Later history replaces the
hiccups for that task as part of the same index transaction.

The owner-scoped feed sends allowlisted control metadata and existing complete
vault envelopes. It does not send legacy plaintext prose or raw event payloads.
A historical event without sealed prose can still produce a structural hit.
The existing source history is never modified. Matching explicit decisions and
dead ends precede derived hiccups in lexical results. The separation of
relevance and stable source tie-breaking follows the ranking design in Synap
Core's `synap/cloud/application/client_api/retrieval_manager.py` at `9eb5159`.

Local `agent.search` returns these hits in the `hiccup` group under the task
scope. The `evidence` object contains `task_id` and the available
`attempt_no`, `event_id`, `related_event_id` and `scope_decision_id`.
Use `ham-ctl task fetch <task-id> "#<event-id>"` for the linked event.

`ham-ctl lease submit` prints a nonblocking reminder on stderr when the task
has prior blocks or review rework and the submission has no explicit decisions
or dead ends. It does not affect JSON stdout or require additional input.
