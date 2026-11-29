# Linked attention questions

An agent can attach its latest unanswered chat question to a user block using
a structured ask and the message ID. For example:

```bash
ham-ctl lease block --waiting-on user --reason 'Choose a target' \
  --headline 'Which environment?' --gist 'Choose the deployment target.' \
  --option stage=Staging --source-message-id "$question_message_id"
```

The matching RPC field is `source_message_id`, beside `waiting_on`. The Hub checks
the owner, exact sender instance, canonical conversation, and durable insertion
order. The same source may not be bound again after its first binding ends.

While fresh, the task-backed attention item advertises the chat answer controls
in `question_group` or `question_options`. The former is the existing chat
group payload. Flat option IDs are stringified metadata indexes. Both use chat's
vault handling for labels and body. Route by `action_refs.message_id` and
`action_refs.conversation_id`. No new plaintext copy of a linked answer is
created.

- Grouped card accept uses `{expected_message_id, question_answer}`, with the
  existing grouped submission as `question_answer`.
- Quick-reply card accept uses `{expected_message_id, option_id, note}`, with
  the chosen ID and **vault-sealed** reply body in `note`. Omit `option_id`
  for a custom reply. Chat can send the same answer via the source message's
  `/answers` endpoint with `{quick_reply: {option_id, body}}`. Retry an
  identical sealed payload to get the same receipt.
- A plain message with no explicit question association supersedes the source.
  If its task is still blocked, the same task card returns to the native block
  and accepts `{expected_block, option_id}` or `{expected_block, note}`.
- Reading the chat alone does not settle a question. Cancelling or otherwise
  clearing the exact task block retires the linked chat controls. A late new
  answer conflicts. The coordinator can still explicitly unblock the task.

A linked chat answer and the task event commit in one transaction. The event
holds only an answer-message reference. The current work claim holder can
retrieve its sealed body and answer metadata with
`ham-ctl task fetch <task-id> linked-answer`, including after ownership changes.

The attention API lists generic action cards as `kind: "approval"`,
`type: "approve"` and counts them under `approval`. Accept and reject still
use the existing card endpoints and operation guards. The read model carries
plain `operation_labels` derived from the operation type when a legacy client
did not send a display label.
