# Attention refresh

How a changed attention card reaches the screen, and how the hub repairs what a
notification missed (attention cards plan A6).

## Changed cards

Every card change takes the owner's next **version**: stored cards, deletions,
assignments and live agent blockers. The counter lives in the hub process; `epoch`
names that process.

`attention_changed` (user WebSocket, at most one per owner per 500 ms):

```json
{"type":"attention_changed","kinds":["task"],"epoch":"18ecc…","from":41,"version":43,
 "cards":[{"card_id":"crd_task_x","kind":"task","version":43}]}
```

- It covers the versions after `from` up to `version`. Events are contiguous.
- `cards` is absent when more than 20 cards changed, or one cannot be named.
- Older clients read only `kinds` and refetch, as before.

`GET /api/v1/attention` and `/attention/summary` return the `epoch` and `version`
they are at least as new as. The version is taken before the read, so a change the
read misses always has a later version.

`GET /api/v1/attention/changes?card_ids=a,b&scopes=24h~~,all~<chain>~<instance>`
returns the named cards (light items), and for each scope its counts and which of
the cards are in it. A named card in no scope has left. Without `card_ids` it
returns counts only. A list patched this way continues with
`cursor=…&revision=<revision of the response>`.

The client (`src/ui/api/attentionChanges.ts`) patches every cached list and count
from one read. It refetches fully on reconnect, a version gap, another epoch, an
event without cards, a failed read, or a fully loaded list that no longer adds up
to its counts (a card can leave by time alone). A list response older than an
announced change is read again, not shown. Full-detail reads (the chat's
permission prompts, ticket placement) are refetched when a card of their kind changes.

## Recheck

Triggers (migration 286) write a row to `attention_source_marks` in the transaction
that changes a source. A projection clears the mark in its own transaction, so a
mark is left exactly when a notification was lost or a projection failed.

| When | What is rechecked |
|---|---|
| Every 10 minutes | Marked sources, and proposals whose card expired (expiry writes nothing) |
| Startup, then daily | Every source and every live card. Retried after an hour if part of it failed |

A new input to a card's content or visibility needs a trigger in the same change,
or it is only repaired by the daily check.

## Index

`idx_cards_live (owner_user_id, provider, card_id) WHERE status IN ('pending',
'snoozed')` replaces `idx_cards_attention`, which also held settled rows. The list
and live-card reads name it. `attention_refresh_plan_test.odin` asserts the plans,
with and without `ANALYZE` statistics:

| Read | Plan |
|---|---|
| List page | `SEARCH cards USING INDEX idx_cards_live (owner_user_id=?)`, then each page row by primary key |
| Live cards of a provider | `SEARCH cards USING INDEX idx_cards_live (owner_user_id=? AND provider=?)` |
| Expired proposals | `SCAN cards USING INDEX idx_cards_live` (live rows only) |
| Marks | `SEARCH attention_source_marks USING PRIMARY KEY` |

## Load test

`odin run tests/attention_load_test.odin -file -collection:odin_test=src` seeds
1,000 live and 100,000 settled cards and prints page bytes, read times and recheck
work. It needs the NATS link flags of the hub build. It fails on wrong results, not
on slow ones. Fetches per change are counted by `tests/ui_attention_changes_test.ts`.

### Results, 2026-11-30

Development machine, 12 CPUs, shared with other builds. SQLite in WAL with
`synchronous = NORMAL` and an 8 MiB cache, as the hub runs it. 200 runs per line;
wall time includes waiting for a busy machine.

| Measure | Target | Load average about 20 | Load average about 46 |
|---|---|---|---|
| List query, wall p95 | 20 ms | 9.5 ms (met) | 57 ms (**missed**) |
| List query, wall / CPU median | | 6.9 / 6.6 ms | 26.5 / 11.9 ms |
| Page, asks as agents write them | 50 KB | 16 to 26 KB (met) | same |
| Page, every ask at its REQ-ASK limits | 50 KB | 41 KB (met) | same |
| First page: read, display, JSON, wall median | | 7 to 11 ms | 14 to 25 ms |
| One changed card, one scope | | 1.4 KB, 5.8 ms | 1.4 KB, 8.8 ms |
| One changed card, two scopes (bar and tray) | | 1.6 KB, 9.8 ms | 1.5 KB, 16 ms |
| Fetches per change (deck, tray and bar mounted) | 1 | 1 | |
| Recheck, nothing changed | | 0 sources, 0.5 ms | 0 sources, 0.8 ms |
| Recheck, 10 changed unnoticed | | 10 sources, 5 ms | 10 sources, 10 ms |
| Full check | | 1,880 projections, 0.76 s | 1,880 projections, 1.2 s |

- With 50 cards a page missed the target: 41 to 64 KB, and 105 KB with every ask at its
  limits. The light list therefore defaults to 20 cards.
- The page is not bounded by bytes: one long sealed question can make it larger,
  because its ciphertext travels whole.
- A permission prompt costs two fetches while its chat shows full-detail prompts.
- Time grows with live cards: every page counts the owner's whole live set.
