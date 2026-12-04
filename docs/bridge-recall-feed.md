# Bridge recall change feed

`GET /api/v1/bridge/recall/documents` requires a Bridge bearer token. The authenticated Bridge owner determines the scope. This cursor is independent of the existing task-chain search feed.

Start with `after_revision=0`. The default page size is 100, and the maximum is 500. Apply `documents` in ascending revision order, then persist `next_revision`. Request another page while `has_more` is true. Revisions may have gaps and are opaque to the client. Reading a page does not change Hub state.

The key is `(kind, id, attempt_no)`. Kinds are `task`, `handoff`, `comment`, and `memory`. A handoff uses its task ID and attempt number. Other kinds use their own ID and omit the attempt number.

Revisions are invalidations, not immutable versions of content. An `upsert` replaces the entire local document using the canonical row as of the page read. A `delete` removes it, including when a queued upsert no longer has a canonical row. Replaying a page is safe when applying revisions in order.

- Tasks expose sealed title, goal, and acceptance items.
- Handoffs expose sealed summary, decisions, and dead ends.
- Comments expose sealed body. Memories expose sealed title, description, and body.

Only complete vault envelopes are returned in content fields, unchanged. Plaintext and malformed fields are omitted, including individual entries in lists. Omitted fields clear older values on replacement, and a document with no content has no terms to index. The Hub does not decrypt or persist another copy of the content. The Bridge must decrypt before indexing and must never index a token it cannot decrypt. Producer sealing and re-sealing are outside this feed.
