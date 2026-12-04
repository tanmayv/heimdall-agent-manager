# Retention worker

One hub thread deletes finished rows a little at a time, using one policy per data
type. Today there is one policy, `cards`. Code:
[`src/hub/service/retention`](../src/hub/service/retention/retention.odin) (the loop) and
[`card_retention.odin`](../src/hub/service/card/card_retention.odin) (the cards rules).

**It deletes nothing until an operator turns it on.** Every policy starts in dry run.

## Modes

| Mode | What it does |
|---|---|
| `dry-run` (default) | Runs every check and reports what it would delete |
| `off` | Does not read or write the data at all |
| `delete` | Deletes |

Set with `--retention cards=<mode>` or `HEIMDALL_RETENTION=cards=<mode>` (comma-separate
several policies). The flag replaces the environment variable. A change needs a hub
restart. An unknown policy or mode stops the hub from starting, so a typo in an off
switch is never ignored.

## Cards policy

A card is deleted only when all of these hold, checked in the transaction that deletes it:

1. Its status is accepted, rejected, discarded or resolved. Pending and unknown statuses are never deleted (a row still stored as snoozed is pending).
2. It settled (`updated_at`) more than 7 days ago. An unreadable time keeps the card.
3. Its source no longer needs you: the ticket is finished, gone, or asks nothing of you; the message was read or answered; the memory proposal is no longer pending or has expired; the placement attempt is over or has no failures.
4. For your own decisions, the source cannot produce the same card again. A live ticket that has not changed since you decided, or a placement card on the current attempt, is kept.
5. It does not remember a [deleted](reference/attention-card-delete.md) request that could be asked again. A ticket card you deleted, or a card of any status that remembers earlier deleted requests, is kept until its ticket is finished, its placement attempt is over, or its agent has no open question. A card remembers at most 32 earlier requests; past that the oldest is forgotten.

An action card created by an agent or the curator has no source, so rules 1 and 2 decide.
Card types the policy does not recognise are kept. A ticket in review that involves you is
kept even after you approve it, until it leaves review.

Verdicts and answers live in ticket history, so no decision is lost. A chat message that
carried an action card no longer shows that card once it is deleted.

## Cards whose source goes away

On top of the seven-day rule, cards are removed at once in the transaction that archives
their source ([`card_source.odin`](../src/hub/service/card/card_source.odin)). The `cards`
mode decides: `off` does nothing, `dry-run` only counts, `delete` deletes.

| Source | Removed | Kept |
|---|---|---|
| Chain archived | Its ticket, placement and question cards of any status; its settled created action cards | Your decisions, and cards that remember deleted requests (rule 5), that a restored chain would ask again; pending created action cards, until their own expiry; memory cards |
| Memory archived | Its proposal card, any status | |

A pending card kept because of rule 5 becomes resolved, so it leaves the lists like a removed
one. Restoring the chain shows it again only for a request you did not delete.

Archiving is the only way a memory is deleted. Tickets, chains and messages have no delete
path, so nothing is done for them.

In `delete` mode a failed check or delete fails the archive: nothing changes and you can try
again. In `dry-run` a failed count is only logged.

In `delete` mode an archived chain projects no ticket or question cards. Restoring the chain
projects them again for what still needs you.
The full check at startup and daily, and the recheck of changed sources every 10 minutes,
repair a restore that was interrupted. In `off`
and `dry-run` the lists do not change, so an archived chain's cards stay as before.

Turning `delete` on hides the live cards of chains archived earlier but does not delete them.
Going back to `off` or `dry-run` shows them, and any removed ones that still need you, again.

## Load and safety

- At most 200 rows and about 50 ms per transaction, a 250 ms pause between, at most 50 batches per hourly run. The next run continues where it stopped. The first run starts two minutes after boot. The 50 ms is a target: checks stop at 30 ms, and the delete and commit that follow are not interrupted.
- Each batch is a normal unit of work, so the lock order is unchanged (`tx_mutex` first).
- Any error in listing, checking, deleting or committing rolls back the whole batch and ends the run.

## Metrics and log

| Metric | Meaning |
|---|---|
| `heimdall_retention_rows_deleted_total{policy}` | Rows deleted |
| `heimdall_retention_would_delete_rows{policy}` | Rows the last dry run would have deleted |
| `heimdall_retention_kept_rows{policy,reason}` | Rows the last run kept, by reason |
| `heimdall_retention_last_run_timestamp_seconds{policy}` | Last run, successful or not |
| `heimdall_retention_runs_total{policy,result}` | Runs by outcome |
| `heimdall_retention_errors_total{policy,stage}` | Failed runs, by stage |
| `heimdall_retention_source_cleanup_rows_total{policy,result}` | Cards handled because their source was archived: `deleted`, `would_delete`, `kept` |
| `heimdall_retention_mode{policy}` | 0 off, 1 dry run, 2 delete |

Gauges describe one run. A run that hit its batch cap covers part of the data; its log line
says `complete=false`. Every enabled run, including a final empty page, writes one
`ham-hub retention policy=cards …` audit line.

| Kept reason | Meaning |
|---|---|
| `source_live` | The source still needs you, or is in review and involves you |
| `decision_still_needed` | The row is the only record of a decision that could be asked again |
| `unknown_type`, `owner_mismatch`, `not_settled` | Not recognised as safe |
| `bad_timestamp`, `too_recent`, `changed` | Age unreadable, not old enough, or changed before the delete |

## Operator procedure: first cleanup (backfill)

Turning deletion on also clears the existing backlog: there is no separate backfill job.
**On a production hub this needs the owner's explicit approval first.**

1. Run the release with the default (dry run). Wait for a run that logs `complete=true`.
2. Check that `errors_total` is 0 and that `would_delete_rows` and `kept_rows` look right.
   When a scan spans runs, use the audit lines from startup through the first
   `complete=true` for the totals. The gauges only show the most recent run.
3. Back up the database and verify the copy. `.backup` is safe while the hub runs:
   ```bash
   sqlite3 /path/to/heimdall.db ".backup '/path/to/heimdall-before-retention.db'"
   sqlite3 /path/to/heimdall-before-retention.db "PRAGMA integrity_check; SELECT status, COUNT(*) FROM cards GROUP BY status;"
   ```
4. Restart the hub with `--retention cards=delete`.
5. Compare the increase in `rows_deleted_total` after a full scan with the dry-run
   total, allowing for intervening activity. Confirm that the cleanup did not
   remove pending cards. Up to 10,000 rows are examined per run.

**To stop:** restart with `--retention cards=off` (or `dry-run`). A batch already committed
stays deleted.

**To restore cards:** copy the missing rows from the backup into the live database, with the hub stopped:
```bash
sqlite3 /path/to/heimdall.db "ATTACH '/path/to/heimdall-before-retention.db' AS b;
  INSERT OR IGNORE INTO cards SELECT * FROM b.cards WHERE status IN ('accepted','rejected','discarded','resolved');"
```
Set the policy to `off` first, or the next run deletes them again. Both databases must have
the same `cards` columns.

Deleting rows does not shrink the file: SQLite reuses the freed pages. Shrinking (`VACUUM`)
is a separate operation that needs its own approval.

## Adding a data type

Write a `retention.Policy` (name, days, list, may-delete check, batch delete) and call
`retention.register` in `src/hub/app/wiring.odin`. `list` must page by `(settled time, id)`
on an index. `may_delete` must return an error, never "yes", when it cannot read the source.


## Automatic chain archive

The Hub's reaper archives completed chains after 14 idle days by default.
Set `--chain-archive-idle-days N` on the Hub to override the threshold or `0`
to disable automatic archive. Idle time starts at the latest of completion,
chain and conversation activity, task updates, and task comments. Finishing
a digest or deciding its proposals does not restart the idle clock.

The Hub checks that work is done or excluded, there are no leases or unresolved
merges, an unlocked Bridge committed the sealed digest to its local index,
and the digest's pending memory proposals have been decided. The receipt holds
only a completion ID and records that indexing succeeded at least once. It
does not imply that a Bridge is online or has an unlocked vault now.

Run `ham-ctl task-chain archive-readiness <chain-id>` to see the blockers for
one chain. Omit the ID for the owner-scoped hygiene report, which includes
the timestamps of current automatic archives, and pass `--after <next_after>`
for the next page. The HTTP equivalent is
`GET /api/v1/task-chains/archive-readiness?chain_id=<id>` or
`GET /api/v1/task-chains/archive-readiness?after=<cursor>`. Archive preserves
source material. `ham-ctl task-chain unarchive <chain-id>` restores it to
active with the normal unarchive behavior.
