# Deleting attention cards

Delete replaced Snooze. It removes a card from your lists and changes nothing else: the
ticket, message, memory or placement behind it is untouched and can still be acted on from
its own page. A review whose card you deleted still waits for you on its ticket.

Code: [`card_discard.odin`](../../src/hub/service/card/card_discard.odin).

## API

`POST /api/v1/cards/{card_id}/discard`, owner user authentication. Other owners and bridges are
refused. `ham-ctl hub cards discard <card-id>` is the user command.

An agent instance may still withdraw a pending action card it created itself
(`ham-ctl action discard <card-id>`). It can never delete a ticket, question, memory or placement card, or
a card someone else created, nor change the status or expiry of a card with PATCH (`403`).
See [Recalling pending requests you sent](recall-pending-requests.md) for agent-side recall.

The body is optional. A client sends back what it showed, and gets `409` when the card shows
something newer:

| Field | Compared with |
|---|---|
| `expected_request` | `request_key` of the attention item: opaque, works for every card type |
| `expected_attempt_no` | The ticket or placement attempt |
| `expected_block` | `block_id` of a blocked ticket |
| `expected_message_id` | The chat question, also one linked to a ticket |

The hub also projects the source again in the same transaction, so a request it had not seen
yet is a `409` too, with or without these fields. The refusal brings the stored card up to date,
so a reload shows the newer request. Deleting a deleted card succeeds; a card that
was answered or retired meanwhile is a `409`.

It takes effect at once. Deleting an action card runs none of its operations, sends no message
and wakes no agent; like any answer it resets the sending coordinator's idle timer.

`DELETE /api/v1/cards/{card_id}` removes the row of a created action card only. For a card that
follows a source it is a `409`, because the next projection would bring the request back.

Live permission and terminal prompts are not stored cards and have no delete.

## When a deleted card returns

Only when its request changes:

| Card | The same request while this is unchanged |
|---|---|
| Ticket | Attempt, kind of attention and block. Holds, votes and other ticket writes do not count |
| Question | The message |
| Memory | The proposal: its revision, text, scope and expiry |
| Placement | The attempt's failures. Other tickets waiting for the same agent do not count |

The row stays, as `discarded`, as the record of this; retention keeps it while its source could
still ask, and so does archive cleanup (see [retention](../retention.md)). A card that showed another request in between, for
example a second question from the same agent, remembers its last 32 deleted requests in
`details.discarded_requests` (hashes). Past 32 the oldest is forgotten and could be shown again.

## Snooze

`/snooze`, and `status: "snoozed"` or a `snooze_until` on create or PATCH, return a validation
error that says snooze was removed. Nothing was migrated: a row stored as `snoozed` is read as
`pending` in every list and count. For older clients `counts.snoozed` is `0`, items carry
`"snoozed": false`, and `kind=snoozed` returns no items.
