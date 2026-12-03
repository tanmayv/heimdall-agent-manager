# Recalling pending requests you sent

Use the command that matches what the user or reviewer received. A task review,
an action card, and a chat question are separate requests.

## Withdraw a task submission

```bash
ham-ctl lease withdraw <task-id> --reason "<what changed>"
```

Only the agent instance that submitted the current attempt can withdraw it. The
submission must still be awaiting review, including a plan awaiting user
approval. Any reviewer or user verdict on that attempt prevents withdrawal,
even if other verdicts are still pending. A standalone workflow gate without a
work submission cannot be withdrawn with this command.

On success, the pending review requests close and the same instance receives an
active work claim on the same ticket. The withdrawn submission and the reason
stay in history. The replacement attempt does not spend another attempt budget
slot. If work cannot resume, for example because the instance is working on
another ticket, the withdrawal does not take effect.

Read the refreshed `TASK.md`, revise the work, and run `ham-ctl lease submit`
again. For a plan awaiting user approval, send the revised `--plan-file` and a
fresh `--headline` and `--gist` with the new submission. All required reviewers
and user approvals still apply. When posting a verdict through the CLI on the
replacement, use its current `--requirements-revision`, `--expected-attempt`,
and `--expected-head`. Pass `--expected-head ''` if no head was submitted.

## Discard a pending action card

```bash
ham-ctl action discard <card-id>
```

Only the agent instance that created the action card can discard it. Discarding
a pending card runs none of its operations. It does not undo operations from an
accepted card or delete the chat message the card was attached to. To propose a
replacement, create and send a new action card. Agents cannot use this command
to discard someone else's action card or a source-backed attention card, such
as a projected task review or chat question. See [Deleting attention
cards](attention-card-delete.md) for the separate user-side operation.

## Supersede a standalone chat question

If you no longer need an answer to a grouped chat question or quick reply, send
a newer user-visible message in the same conversation saying the question is
withdrawn, or send a corrected question. The old message stays in history, but
its controls expire. This does not undo an answer already submitted. For a
[question linked to a task block](../attention-linked-questions.md), superseding
the chat message leaves the task blocker in place.
