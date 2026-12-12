---
name: heimdall-ctl-communication
description: How an agent communicates through Heimdall with ham-ctl — signal readiness at startup (start-success), read your inbox and message history (`chat read`), send to the user or another agent (`chat send --to`), ask grouped questions or quick-reply options (and when those controls expire), transfer a live voice call, and keep user-facing chat separate from technical task comments. Load when communicating through Heimdall: replying to the user, asking the user a question, coordinating agent-to-agent, or reacting to a new-message notification.
---

# Heimdall CLI communication

All commands use the managed wrapper `./bin/ham-ctl` from your run directory. Messages from the user arrive through Heimdall, NOT your terminal: text printed to stdout/stderr is NOT delivered. You MUST use `ham-ctl` to read incoming messages and send replies.

## 1. Startup
Once you are initialized and ready to work, run `./bin/ham-ctl start-success` (idempotent).

## 2. Read
```bash
./bin/ham-ctl chat read                                              # unread messages
./bin/ham-ctl chat read --transcript [--limit N] [--since <timestamp>]   # history
./bin/ham-ctl chat read --include-read [--limit N]                   # include already-read
./bin/ham-ctl chat catchup [--budget-tokens N]                       # after a restart or switch
```
`chat catchup` is for a run that continues an earlier one (your starter prompt says so): it returns the previous run's handoff note (`previous_context`) if one was saved, the most recent messages newest first within the budget (default 16000 tokens), and your current task. It marks nothing read. The previous run may still send its note as a message after you start; read it when it arrives.

## 3. Send
```bash
./bin/ham-ctl chat send --to user --body "<message>"                    # to the user
./bin/ham-ctl chat send --to <agent-instance-id> --body "<message>"     # agent to agent
```
- `--to` is REQUIRED: `user`, or an exact instance id (`inst_...`), never a display name or slug. `--stdin` reads the body from stdin. `--actions <id,...>` attaches action cards (see `action-cards`).
- ALWAYS report status, answers and completion to the user this way. Keep replies concise, concrete and actionable: what you did or found, exact results (commands run, files/paths, commit hashes), blockers, next steps. Do not dump large raw logs inline.
- A reply to the user answers the messages you consumed (read, or were prompted with) since your previous reply; the Hub records that as the reply's origin. When it answers one specific earlier message instead, add `--reply-to <message_id>` (user replies only).
- `chat set-title` is DEPRECATED: do not call it. Name your work with `task-chain set-title` instead.

## 4. Asking questions
**A set of questions**: send them together as one grouped message.
```bash
./bin/ham-ctl chat send --to user --body "Choose the release settings." --questions-file questions.json
```
`questions.json` is a UTF-8 JSON **object**, not a bare array:
```json
{
  "version": 1,
  "questions": [
    {
      "id": "target",
      "text": "Where should the release go?",
      "selection_mode": "single",
      "options": [{"id": "staging", "label": "Staging"}, {"id": "production", "label": "Production"}]
    },
    {
      "id": "checks",
      "text": "Which checks should run?",
      "selection_mode": "multiple",
      "options": [{"id": "smoke", "label": "Smoke tests"}, {"id": "integration", "label": "Integration tests"}]
    }
  ]
}
```
- Limits: `version` must be `1`; 1–12 questions, each with `id`, nonempty `text` and 1–12 `options` (`id`, nonempty `label`). `selection_mode` is optional: `single` (default) takes one selection, `multiple` one or more. IDs are stable, nonempty, at most 64 ASCII letters, digits, `_` or `-`; question IDs are unique in the group, option IDs unique within a question. Question text is at most 8192 bytes, option labels 2048 bytes, the whole file 256 KiB. Unknown fields are rejected.
- Put plaintext in the file, not vault envelopes: the CLI validates it and vault-encrypts body, `text` and `label` (it fails closed).
- Every question also offers a typed custom answer **instead of** selections; do not add an "Other" option or a custom-label field. Every question requires an answer: selecting an option only updates the draft, and the user submits the whole group once.
- **One simple choice**: `--options "Option A,Option B"` (or repeated `--option`) gives quick-reply chips. Never combine flat options with `--questions-file`; grouped questions are user-only. `--actions` may accompany a group only for unrelated operations.
- **Last-message-only rule**: flat options and grouped-question controls work only while their message is the **LAST durable user-visible message** in that agent conversation. Any newer user or agent message expires them (the content stays readable); agent-to-agent messages do not count. Freshness follows durable insertion order, independent of timestamps, history pagination or synthetic UI rows. Put all related questions in one message and send no follow-ups while waiting for answers.
- **Task approval is not a chat question.** For a task that needs user approval, put the readable `user_ask` on `lease submit` and attach the Markdown plan with `--plan-file` when seeking plan approval. Use the task review UI, or record the user's explicit verdict with `review post --on-behalf-of user`. It needs no action card. Never treat an answer selection or silence as approval.

**Task blockers are routed by role.** Workers ask the coordinator and park a work lease on `coordinator` if necessary. Only the coordinator or work with no coordinator blocks on `user`, with a short headline, gist, and options (`worker-task-management`). A task card's `user_ask` is separate from audit details. Never copy sealed chat text into it or repeat the same task question as a chat prompt.

### Recall a question or action card

- **Standalone chat question or quick replies.** If the question no longer needs an answer, send a newer user-visible message saying so, or send a corrected question. That expires the old controls without deleting the message or undoing an answer already submitted. If the question was linked to a task block, superseding it does not clear the block.
- **Pending action card.** Run `ham-ctl action discard <card-id>` from the instance that created the card, even if you already attached it to chat. No operations run and the chat message stays. This does not work on a standalone chat question's attention card or on a card someone else created.
- **Task submission or plan awaiting approval.** Only the submitting instance can recall it, and only before any verdict. Use `ham-ctl lease withdraw <task-id> --reason "<what changed>"`, then revise and resubmit for fresh review. See `worker-task-management` for the resubmission flow.

### Delivered answers
`chat read` returns a `user_to_agent` message with `message_type: "multi_question_answer"`. `body` is a readable summary; `metadata.multi_question_answer` carries the structure:
```json
{
  "direction": "user_to_agent",
  "message_type": "multi_question_answer",
  "body": "Where should the release go? Staging\nWhich checks should run? Run the full release suite.",
  "metadata": {"multi_question_answer": {
    "version": 1,
    "source_message_id": "msg_source",
    "idempotency_key": "client_generated_uuid_kept_for_retries",
    "answers": [
      {"question_id": "target", "option_ids": ["staging"]},
      {"question_id": "checks", "custom_text": "Run the full release suite."}
    ]
  }}
}
```
- Each question appears exactly once. A custom answer has nonempty `custom_text` and omitted or empty `option_ids`; mixing text and selections is invalid. A `multiple` answer lists several `option_ids`. The CLI decrypts `text`, `label` and `custom_text` as well as the body; the summary wording is illustrative.
- The Hub records one answer per source and delivers one inbox message. On the wire the summary body and custom text are vault-encrypted. A retry with the same `idempotency_key` replays success without a second delivery; a different key after success returns `question_answered` (409); a source superseded by a newer visible message returns `question_stale` (409). Preserve drafts on errors.

## 5. Chat vs task comments
- **Task comments** (`ham-ctl task comment <task-id> --body "..."`): permanent, auditable engineering log on the task: technical progress, test output, diff summaries, review handoffs.
- **Chat** (`ham-ctl chat send --to user|<agent-instance-id> --body "..."`): conversation with the user (answers, confirming intent, milestones, acknowledgements) and peer coordination, including routing questions and blockers to the coordinator.

## Live voice calls: transfer

Transfer a live call when the user asks to speak with another agent or when the topic belongs to another chain's coordinator.

```text
./bin/ham-ctl voice transfer <instance-id|name> --summary <text>
./bin/ham-ctl voice transfer --back --summary <text>
```

Only the agent currently holding the call can transfer it. The recipient must be on the same account, already running, and ready for live voice. Use an instance ID if the name is ambiguous.

Quote the summary as a single argument. Include what you discussed, what is still open, and what the user wants next. The summary goes to the recipient's chat as a sealed handoff message and is not spoken. The browser announces the transfer and shows the new agent.

`--back` manually transfers the call to its most recent previous holder. Only that one previous holder is remembered.
