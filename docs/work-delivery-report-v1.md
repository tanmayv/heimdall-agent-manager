# Bridge work delivery report v1

The Hub stores Git pointers and delivery state. The bridge computes Git status.
Neither a report nor a response grants permission to execute Git mutations.

## Transport and scope

`POST /api/v1/bridges/work-delivery/report`, JSON, authenticated with the
existing bridge access token. Owner and bridge identity come from the verified
token, never the body. One body covers one configured chain directory on
that bridge. A clone used by several chain directories reports once per
directory. The Hub checks that every reported task belongs to that directory's
chain and that the directory is assigned to the authenticated bridge. One
invalid row rejects the entire report. An accepted report returns HTTP 200
with `{"accepted":true}` as the API envelope’s `data`; retry an unacknowledged report before sending the
next one for this directory.

```json
{
  "version": 1,
  "kind": "delta",
  "directory_id": "dir_123",
  "repo": {
    "remote_url_norm": "https://example.org/team/repo",
    "root_sha": "",
    "provider": "git"
  },
  "destination_ref": "origin/main",
  "origin_tip": {
    "sha": "0123456789abcdef0123456789abcdef01234567",
    "fetched_at": "2026-12-03T18:07:00Z"
  },
  "rows": [
    {
      "task_id": "task_123",
      "branch": "heimdall/task_123",
      "base_sha": "",
      "head_sha": "0123456789abcdef0123456789abcdef01234567",
      "dest_sha": "0123456789abcdef0123456789abcdef01234567",
      "bucket": "not_landed",
      "cause": "",
      "landed_local": false,
      "stale_base_possible": false
    }
  ]
}
```

- `kind` is `delta`, `full_snapshot`, or `heartbeat`. A delta carries only
  changed observations. On reconnect, send a full snapshot of all actively
  tracked observations for the directory, including explicit `unknown`
  observations for branches known to be missing. Omission does not delete
  refs or checkpoints. A heartbeat carries no rows. It can carry an origin tip.
- The clone path is the configured directory's path, not a path supplied in the
  report. Repo identity is scoped to the owner. For a remote-backed repo the
  bridge sends a canonical, credential-free remote URL (no user info, query,
  or fragment). Otherwise send the root object ID. A `jj` provider is
  unsupported and reports `unknown` only.
- `destination_ref` is the configured destination. If the directory has no
  saved destination, the bridge proposes the remote default tracking ref,
  otherwise its current branch. Later reports must use the saved destination.
- `origin_tip` is optional. The Hub accepts only a strictly newer fetch
  timestamp for the owner, repo and destination. Use UTC RFC 3339.
- IDs and refs are nonempty, with refs limited to 255 bytes. Object IDs use
  lowercase Git hex (40 or 64 characters). An empty object ID means unknown.
  `dest_sha` and `head_sha` are required for `needs_integration`.
- Buckets in descending severity are `needs_integration`, `uncommitted`,
  `unpushed`, `not_landed`, `unknown`, `no_work`, `landed`. Causes are
  `conflict`, `diverged`, `push_rejected`, `stale_base`, and `wrong_base`
  for `needs_integration`; otherwise send the empty string. `landed_local`
  is true only with `not_landed`.
- `reported_at` is Hub-assigned when a persisted observation changes.
  A heartbeat never advances that clock. Replaying an identical observation
  does not write a work-ref or rollup row. A changed head, cause or flag
  does not write a rollup unless the aggregate bucket changes.
- Ahead/behind, dirty-file counts, landed evidence, orphan diagnostics, files,
  diffs and raw Git output stay on the bridge. `dest_sha` participates in
  integration-event deduplication. No notification or Git operation is
  requested by a report.

WD-3 wires lifecycle checkpoint and branch-creation calls. WD-4 consumes
integration-needed events. WD-5 consumes Delivery reads and bridge diagnostics.

## Manual registration

An authenticated agent may run `ham-ctl task branch register <task-id>
--directory-id <id> --branch <ref> [--base-sha <sha>]`. The directory must
already have a clone identity from a bridge report. Registration records a
pointer with an unknown bucket until the bridge observes the branch. It
does not run Git or change the workflow state.
