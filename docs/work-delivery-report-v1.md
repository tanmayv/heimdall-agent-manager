# Bridge work delivery report v1

The Hub stores Git pointers and delivery state. The bridge computes Git status.
Neither a report nor a response grants permission to execute Git mutations.

## Exact submitted delivery

A successful Git submission may add `vcs.submitted_commits` with its
recorded `base_sha`, the capture `state`, and the exact commit OIDs reachable
from the submitted `head` but not the base. The list is bounded at 256 OIDs.
Only `complete` carries the list. `missing_base`, `unavailable`, and `limit`
record why a complete list could not be captured. There is no inferred base.
The Hub binds this immutable evidence to the submission event and promotes
only the accepted event to Delivery. The original submit/done history stays
available independently of branch and worktree retirement.

Inventory may include `submitted_event_id` and, for complete evidence,
`submitted_head_sha` on a task row. A supporting Bridge adds
`submitted_event_id`, `submitted_bucket`, and (if verified)
`submitted_dest_sha` to observations for that event. It checks exact Git
ancestry against the named target using the background scan, independently of
`head_sha`, which still describes the current workspace. A fresh observed
target yields `landed` or `not_landed` (Pending). Missing or stale targets and
incomplete evidence yield `unknown` (Unverified). Explicit `refs/heads/` names
use the local ref. Remote targets require the scanner's observed origin tip.
No content-equivalence test can satisfy the submitted check.

All fields are optional additions. Legacy submissions keep their existing
classification. An observation without the accepted event cannot establish
or overwrite exact delivery for a newer submission. Reports for an older
directory binding cannot establish delivery for its replacement.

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
  An agent-registered pointer is unstamped until its first bridge observation,
  even if the branch is still unknown. A heartbeat never advances that clock.
  Replaying an identical observation
  does not write a work-ref or rollup row. A changed head, cause or flag
  does not write a rollup unless the aggregate bucket changes.
- Ahead/behind, dirty-file counts, landed evidence, orphan diagnostics, files,
  diffs and raw Git output stay on the bridge. `dest_sha` participates in
  integration-event deduplication. No notification or Git operation is
  requested by a report.

Lifecycle checkpoint and branch-creation calls are documented below. WD-4 consumes
integration-needed events. WD-5 consumes Delivery reads and bridge diagnostics.

## Manual registration

An authenticated agent may run `ham-ctl task branch register <task-id>
--directory-id <id> --branch <ref> [--base-sha <sha>]`. The directory must
already have a clone identity from a bridge report. Registration and retries
use the clone at the directory's current bridge and path. A registration
retained on a previous clone cannot satisfy a retry after a move. Registration
records a pointer with an unknown bucket until the bridge observes the branch.
It does not run Git or change the workflow state.

## Delivery reads and chain discovery

- `GET /api/v1/task-chains/{chain}/delivery` returns the chain rollup,
  directory destinations and origin tips, and a page of ticket work
  refs. Each ref carries its `directory_id`, retained `clone_id`, and
  `origin_sha` / `origin_fetched_at` for that clone’s repo and configured
  destination. The directory header identifies the current clone by
  `clone_id` and describes the current origin tip. After a directory
  moves, use the tip on each ref for stale-device comparisons, not the
  tip on the current directory header.
  A ticket with no refs still has a row. A ticket with many refs
  can span consecutive pages. Task IDs and creation timestamps support
  the existing ticket-key projection.
- `GET /api/v1/tasks/{task}/delivery` returns task state, a page of refs,
  and up to 200 recent lifecycle checkpoints. WD-3 supplies checkpoints.
- `GET /api/v1/task-chains?pending=1` and
  `GET /api/v1/task-chains/{chain}/tasks?pending=1` seek their partial
  pending indexes. These list endpoints use the existing API page envelope.
- `GET /api/v1/task-chains?group_by=none|project|pending|active_agents`
  opts into the grouped read. Use `filter=open,pending,active_agents`
  and/or `project=id1,id2` to narrow it. `per_group` defaults to five
  and is capped at 200. Follow a group's cursor by keeping the filters and
  adding `group={group_key}&cursor={next_cursor}`. The continuation carries
  the first-page total and label, so it does not recount. Refresh the first
  page for current totals. The list does not persist sidebar preferences.
- The grouped active-agent filter uses live/running member lifecycle, not
  per-turn activity. The sidebar working dot still uses its existing
  working predicate. Project grouping prefers a project-bearing coordinator
  conversation and falls back to a project-bearing chain conversation.
  For a tie in candidate conversations it prefers the newest created row
  with conversation ID as a stable tie-breaker.

The first grouped page uses one exact owner-index-range aggregate and one
bounded page statement per non-empty group. A page seeks by explicit
project first, then by its group dimension. For the ungrouped list the
fallback priority is pending, active agents, open, then owner order.
Other indexed predicates in that range are residual checks. Several
selected projects are read as bounded branches of one UNION ALL statement
and merged by updated time and chain ID. This costs one seek per selected
project, not one query per ticket. Reconnect recounts delivery counters
and separately repairs the chain's indexed grouping attributes.

## Bridge inventory (v1 addition)

Use the bridge bearer for
`GET /api/v1/bridges/work-delivery/inventory?since_revision=<n>&cursor=<c>&limit=<k>`.
Owner and bridge come from the token. No identity or path parameter changes
the scope. Limit defaults to 100 and accepts 1–200.

The response data contains `inventory_revision`, `items`, and
`next_cursor`. An empty cursor ends the snapshot. Omit `since_revision` for
a full read. Pass the last fully applied revision (including 0) for a delta.
Continue paging with the same `since_revision` and the returned cursor.
The cursor is scoped to the token's owner and bridge and pins the target
revision. If membership changes mid-page, restart from the original
`since_revision` when the Hub returns a conflict. Do not advance the
watermark or apply a partial inventory.

Items with an empty `task_id` are directories (`directory_id`, `path`,
`destination_ref`, `vcs_kind`). A work ref has `directory_id`, `task_id`,
`branch`, `base_sha`, last observed `head_sha`, `bucket`, and `manual`.
The full inventory includes registered refs the bridge cannot find on disk.
Logs and raw Git output are never inventory fields. The `manual` bit records
registration via the manual endpoint. Historical registrations already
observed before the inventory migration had no stored provenance, so only
still-unobserved registrations can be recovered as manual on upgrade.

A delta returns the newest change for each key after the watermark, including
`removed:true` tombstones. Tombstones carry only key fields. A removed directory
invalidates its refs in the bridge. Moving a directory to another bridge
tombstones the old mapping without returning the new path to the old bridge.
Mapped directories and their refs are current at the scope's bridge/path.
An equal revision returns no items after the one revision-key read. Reported
bucket and head changes do not change inventory membership or bump its clock.

The bridge uses a full read on startup and WebSocket reconnect, followed by
a full delivery snapshot. It polls for deltas every 30 seconds. Ordinary
reports send only changed observations. Ahead/behind, dirty counts, orphan
diagnostics and the degraded indicator remain bridge-local.

The bridge fetches `origin` at most once per clone per interval. The default is
five minutes and `HEIMDALL_WORK_DELIVERY_FETCH_SECONDS` accepts 30–86400.
Only successful fetches advance `origin_tip.fetched_at`. The scanner uses
inotify on Linux, with bounded metadata watching on other platforms and
periodic reconciliation if a watcher hits its cap.

A cold branch check batches distinct remote and local merges on Git 2.39 or
newer. Git 2.38 uses separate merges and derives ancestry from the same
left/right count used for diagnostics. Older Git uses `git cherry` and
records the degraded indicator. Each path uses at most four per-branch
comparison invocations, excluding the single worktree status and shared
clone inventory. No path creates commits, updates a user's branch, or
initiates a push. The existing user push action can supply a non-fast-forward
observation scoped to the attempted worktree head.

Linked worktrees share fetch scheduling by their canonical Git common directory,
even though they have separate report directory IDs. On each fetch cycle the
bridge discovers the advertised destination and inventory branches, then fetches
only those refs with explicit refspecs. Missing and excluded branches do not
qualify. Before fetching, the bridge removes only obsolete private refs that
would block a branch-name hierarchy change, such as `topic` to `topic/next`.
This cleanup cannot make a failed fetch publish a fresh tip. The bridge does
not update the user's branches, tracking refs or `FETCH_HEAD`. A qualified
destination such as `refs/heads/origin/release` keeps the literal branch name
`origin/release`, while the shorthand `origin/release` means branch `release`
on origin.

Verified evidence is held under `refs/heimdall/remotes/<remote_key>/`, where
the key hashes the normalized origin URL. The bridge also fences the effective
transport and fetch policy around the fetch and before publishing. An origin
change invalidates the old tip, observations and unacknowledged report.
Destination containment uses only the current private destination, and
pushed status requires exact equality with the current private branch tip.
The clone keeps the last verified observation on a fetch failure, marked
stale without advancing the tip timestamp. Old namespaces are removed
after seven days when the clone next fetches. This does not overwrite a
different repository's existing Hub mapping at the same path.

Comparison slots include the directory's actual checkout, canonical common
directory, destination and repository identity. A bridge restart can reuse
matching on-disk slots. A remap or source change cannot reuse that binding.

## Branch creation and lifecycle history

Branch provisioning fetches the configured origin destination before creating
a new task branch. It keeps the fetched object in a temporary Git ref without
advancing the checkout or changing user tracking refs. If fetching fails, it
uses the corresponding saved origin-tracking ref. If neither exists, it does
not start from the shared checkout. A repository with no origin uses its
named local destination. Existing task branches are not reset.

The bridge saves immutable creation intent in the shared Git administration
directory before creating the worktree, then registers the new ref through
the separate bridge-authenticated route. A retry uses the same intent. `base_source` is permanent and is one of `origin_fetched`,
`remote_tracking_fallback`, or `manual`. The scanner report retains its
original wire fields and `stale_base_possible` remains a recoverable fetch
indicator. For a checkout without a mapped chain directory, an agent can
register the checked-out branch with
`ham-ctl task branch register <task-id> --path <worktree> --branch <ref>`.
This does not enroll the location as a chain directory.

Submit and handoff prefer the task's placed worktree, then `--workdir`, then
an unambiguous work ref registered for the task on this bridge, then the
command's own Git toplevel. The shared launch checkout never supplies the
head. Committed-file diffs use the selected ref’s saved base or an explicit
`--vcs-base`. If there is no usable worktree, the command can still be
recorded and prints a warning. The Hub captures history at submit, done and
work-claim release, without changing the existing merge-back operation.
Done copies evidence from the accepted submission event only. If that event
has no identified ref, Done does not borrow evidence from an earlier attempt.

Successful merge-back marks the branch lifetime retired before removing the
checkout. Reopening fetches a fresh base and registers a new creation ID
against the retired lifetime's ID. Inventory work refs expose their membership
`revision` and automatic refs also expose their `creation_id`. On a managed
ref revision change, the scanner drops the old local observation and any
pending batch that contains it.

The report v1 JSON body is unchanged. The bridge sets the HTTP header
`X-Heimdall-Inventory-Revision` to its most recent fully applied inventory
watermark when it assembles a batch. Retries keep the original watermark.
Before applying any part of a report for an automatically registered ref, the
Hub checks that the watermark covers that ref's current membership revision.
For a revision-bearing report the Hub also checks the directory inventory
entry, even if no clone or ref has been recorded at the current path. This
prevents a delayed report from a former checkout from creating or updating
evidence at the new one. A stale watermark (or a missing watermark for a
managed ref) brings a 409 with no report writes. The scanner's next inventory
poll invalidates the stale batch and schedules a fresh scan. Newer unrelated
inventory does not invalidate a report. Legacy reports without managed refs
do not require the header and cannot carry directory-binding proof.

Work-claim release history uses the released claim ID so distinct releases
remain distinct at the same clock time.

## Directory delivery details relay (v1.1 addition)

`GET /api/v1/task-chains/{chain}/directories/{dir}/vcs/delivery-details`
accepts exactly one selector, `task_id=<id>` or `orphans=1`. This is a
Heavy, owner-checked directory VCS read. It uses the directory's registered
bridge and path, not an alternate worktree. The standard API success envelope
wraps the following `data`. Unknown fields must be ignored by clients.
Compatible additions keep `v: 1`.

For a task, an example with one saved ref is:

```json
{
  "v": 1,
  "status": "ok",
  "unavailable_reason": null,
  "as_of": "2026-12-03T20:00:00Z",
  "refs": [{
    "clone_id": "12",
    "bridge_id": "brg_example",
    "branch": "topic",
    "head_sha": "a8cc96969cb16825398cf437afdb6327145b0477",
    "ahead": 3,
    "behind": 1,
    "dirty_files": null,
    "diffstat": {"files": 2, "insertions": 14, "deletions": 3, "truncated": false},
    "landed_evidence": "none",
    "cross_copy": {"state": "different", "other_clone_ids": ["19"]},
    "as_of": "2026-12-03T20:00:00Z"
  }]
}
```

- Refs join saved work refs by decimal-string `clone_id` and exact `branch`,
  with at most 50 refs. An individual uncached ref keeps its saved head and
  report time, if known, with null diagnostic fields. Null is not zero.
- Counts target the observed destination. Diffstat is the committed change
  from merge base to head, capped at 200 files. In a truncated diffstat the
  totals cover only those 200 files. Diffstat can be briefly null on older Git
  until a follow-up background scan fills it. Failed Git invocations also leave
  diffstat null and are retried by the background scanner. Files without numeric line counts still
  count as files. Landed evidence is `ancestor`, `content`, `none` (checked
  and not landed), or null (not checked).
- `cross_copy` compares saved nonempty heads for the same task and exact branch
  on other clones of the same remote-backed repo. It is null without a
  comparable peer. `same` means all comparable heads match and the ID list is
  empty. `different` lists differing clone IDs, capped at 50. Show **Copies
  differ**, not **Copies diverged**. Unequal heads are not evidence of Git
  ancestry or divergence.

For orphans, `orphans` replaces `refs`. Up to 100 cached entries are returned:

```json
{
  "v": 1,
  "status": "ok",
  "unavailable_reason": null,
  "as_of": "2026-12-03T20:00:00Z",
  "orphans": [{
    "clone_id": "12",
    "bridge_id": "brg_example",
    "kind": "worktree",
    "name": "topic",
    "path": "/work/topic",
    "head_sha": "a8cc96969cb16825398cf437afdb6327145b0477",
    "ahead": 1,
    "as_of": "2026-12-03T20:00:00Z"
  }]
}
```

`kind` is `branch` or `worktree`. `path` is null for branch-only entries.
`ahead` can be null. `name` is the branch or, for a detached worktree, its
basename. Entries that would exceed the bridge response byte cap are omitted.
An empty inventory is `ok` with `orphans: []` only after a complete scan.
A missing destination, unreadable ref or worktree inventory, or failed
candidate comparison does not establish that there are no orphans.

`status: "unavailable"` carries `bridge_offline`, `not_cached`, or
`unsupported_vcs` in `unavailable_reason`. Overall `as_of` is null when no
observation is available. A known offline bridge returns immediately and does
not trigger Git, a bridge command, or a retry loop. Authorization failures
still use the normal API error envelope. Details are not persisted at the Hub.
