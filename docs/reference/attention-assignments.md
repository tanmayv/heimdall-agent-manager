# Attention assignment API

Assign and Take back require owner user authentication. Instance tokens never
inherit the user's decision rights. Both endpoints return an assignment receipt.

- `POST /api/v1/attention/{card_id}/assign` takes `request_id`, `agent_id`,
  optional `chain_id`, and optional `new_instance` with `bridge_id`,
  `provider`, `model` and `provider_profile`. Supply a destination
  `chain_id` when the card has none or the API returns `chain_required`.
  The Hub never creates a chain for an assignment.
- `POST /api/v1/attention/{card_id}/take-back` takes the original
  `request_id`. Repeat calls cannot affect a newer assignment. Take back
  conflicts after submission.
- Repeating Assign with the same request ID and arguments returns the existing
  receipt. Changing the arguments conflicts. Generate a fresh request ID for a
  new assignment.
- `GET /api/v1/attention?kind=assigned` shows assigned cards, not counted in
  the regular deck total. Assignment metadata contains `request_id`,
  `status`, `agent_name`, `work_task_id` and, on a returned recommendation,
  optional `recommendation` and `recommended_option_id`.

The recommendation comes from the bounded ticket's submission, not a verdict.
Returning it retains the source card's controls and its user approval gate.
A recommendation task never gets a task worktree or merges code. For Fix cards,
Assign transfers the original work or its open recovery task. A different
worker can start only after the old claim's fenced stop. Take back or stop
restores the previous assignee and block without moving the branch or worktree.

An assigned durable agent cannot accept, reject, or discard its source card,
including through a different instance or an action card that refers to the
same task or memory. Native task controls apply the same decision fence. The
owner's authority and unrelated card operations are unchanged.

An externally cancelled work ticket closes its assignment in the same
transaction. Cancelling a generated recommendation also excludes it from
required chain work, so Take back does not prevent chain completion.

Assign adds the agent to the chain fleet (capacity 1) when it has no row, so an
answered block or requested change is dispatched to it. An existing row is kept
as it is, and the coordinator's own agent gets none. A failed Assign adds no row.

An assigned agent that stops, or runs `lease handoff` or `lease switch`, returns
the card with status `stopped`. Handoff stops the process; switch keeps it for
the task it moved to. A later crash then affects only that task.
