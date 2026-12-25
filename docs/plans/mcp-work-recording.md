# Recording outside work over MCP

Status: the wording and the `work.*` tools (section 4) are implemented with this file. Sections 1 and 2
record what was missing when it was audited, 2026-12-24 against v0.5.168.

Goal: an agent that is connected to Ninjy over MCP, but was not launched by Ninjy, records its work by
default, and Ninjy shows that an external agent did it.

## 1. What an outside agent could record before

| Situation | Before |
| --- | --- |
| A matching published task exists | `tasks.comment` works and starts nothing. It cannot change the task's state. |
| A matching task is a draft | `tasks.comment` returns `conflict: task_draft`. |
| No matching task | Nothing fits. `tasks.create` requires an assignee and `mcp_task_target` requires an online bridge for it, so the assignee is launched. `chains.create` launches a coordinator. |
| The outside agent finishes the work | It cannot claim, submit or close the task. The task stays open, or Ninjy's own agent does it again. |
| Ninjy should show who did it | `instances.attach_external` shows an external agent in the chain, but it claims nothing, and comments are not linked to it. |

Wording could therefore cover only the first row. `work.start` and `work.finish` cover the others.

## 2. Attribution gaps

The first two are closed: comments show the external agent, and new records need no borrowed identity.

- A comment stores the MCP client and grant (`delegated_client_id`, `delegated_grant_id`), but the UI
  does not read them: `TaskCommentsThread.tsx` shows the comment under the user's own id. Until that
  changes, the comment text has to name the external agent.
- `instances.attach_external` needs an existing durable agent and an active chain, so an outside agent
  has to borrow the identity of one of the user's agents.
- External kinds are only `claude_cloud` and `mcp_client`.

## 3. Edge cases

| Case | Handling now | Still needed |
| --- | --- | --- |
| The agent logs its work with a tool that launches agents | Instructions and both tool descriptions forbid it and name `work.start` | None |
| A Ninjy agent already works on the task | `work.start` refuses with `task_in_progress`; while the outside agent holds a task, the matcher does not launch its assignee | None |
| A Ninjy-launched agent also has the MCP connector and records twice | Instructions send it to `ham-ctl` | Nothing in the hub detects it |
| Trivial asks fill the log | Instructions define substantial work | None |
| Several tasks fit, or none | Ask if several fit; otherwise `work.start` opens a new record | Placing a record under a project |
| A retry or a second session records the same work | `request_id` deduplicates within one connection only | See the limits in section 4 |
| The session ends halfway | The task stays in progress and its timeline shows it as quiet, never done | A reminder to the user |
| The agent says done without proof | The submit and the stored report say an external agent reported it and Ninjy did not check it; `checked` and `not_checked` are separate | None |
| No unlocked device or remote bridge | The write fails with `decryption_unavailable` | Tell the user; retry with the same `request_id` |
| The connection lacks `mcp:tasks:write` or `mcp:claims` (`work.*` needs both) | The tools are absent from `tools/list`; permissions are never added to an existing connection | The user reconnects and ticks them |
| The user disconnects and reconnects the client | `delegation_revoke_transaction` only marks the grant. The design's `connection_revoked` detach is not implemented, so the old external agent stays attached, its inbox refuses the new connection, and a new attach returns `external_already_attached` | Detach on revoke. A task held by the old connection has to be cancelled or sent for review by the user |
| Private content | "Never include secrets"; the text is sealed at rest, but passes through the hub in plaintext as every MCP write does | None |
| The client cuts or ignores the instructions | Under 2048 characters, with both defaults in the first 512 | Nothing can force a model to follow them. A line in the user's own CLAUDE.md, AGENTS.md or project instructions is stronger |
| The client asks before each write | The user sees approval prompts | The user allows `tasks.comment` in the client |

## 4. `work.start` and `work.finish`

Built. The behaviour is documented in [mcp-capabilities.md](../mcp-capabilities.md#work-records);
the choices behind it:

- **No launch.** The external instance holds the claim, and a record's own chain pauses its agent, so
  the matcher has nothing to start and raises no "Start agent" card.
- **The report is a report.** `done` goes through the normal review gate and is stored as reported by
  an external agent. New records skip user review unless `user_review` is true.
- **The claim ends with the session.** Submit does not keep a waiting claim, because an outside
  session cannot be woken for rework. After a request for changes the task is ready, and a new
  `work.start` with its `task_id` continues it. For an existing task, Ninjy may start the assigned
  agent first; then `work.start` is refused.
- **Edits are not skipped.** `work.start` acknowledges the task as it is. If the user edits it later,
  `work.finish` with `done` is refused until the caller names the new `requirements_revision`.
- **Provenance, not shape.** Only a chain whose `work.start` receipt says it opened the record is closed
  with it.
- **Two scopes.** Both tools need `mcp:claims` and `mcp:tasks:write`; a grant signed for only one
  gains nothing. An existing grant that already holds both can use them.

Limits:

- When a Ninjy agent worked first and an outside agent finishes the task, the earlier branch is not merged.
- A record opened with `user_review` keeps its chain active after the approval, until the user completes it.
- A task with an output contract cannot be started, because the report carries no structured output.
- An external agent cannot be detached while it holds a task. For an abandoned session, the user cancels
  the task and can reopen it, or sends it for review, which ends the claim. A later `work.finish` is then
  refused with `work_not_held` and its report is not stored. An agent that joined with a seat keeps its
  claim when the task is sent for review, and pulls the rework itself.
- `request_id` is the only guard against duplicates. Two conversations that record the same work
  under different ids make two records: the conversation link is sealed, so the hub cannot compare it.
- One connection can serve many conversations. The hub knows the connection, not the conversation, so
  another conversation of the same connection can comment on or finish an open record.
- A session that ends without `work.finish` leaves its task in progress. The timeline shows it as quiet
  after about 40 minutes; the user can cancel the task.
- A record moves to another provider in two ways. `work.finish` with `handoff` leaves it open and ready, so
  any external agent can start it. `work.start` with `take_over: true` continues one whose session ended
  without that: the earlier session loses its claim and is detached (`takeover`). The hub cannot check
  that the user asked for it, so the descriptions forbid it on the agent's own initiative and in
  scheduled runs. A Ninjy agent on a bridge is never taken over this way. `stopped` closes a record for good.
- New records are not placed under a project, and `work.start` cannot add a task to an existing chain.

This reopens a decision in [external-agents.md](external-agents.md) section 11.3, which dropped MCP
claim tools in favour of `ham-ctl` direct mode. Direct mode still suits agents that can run a command.
It cannot reach claude.ai chat, ChatGPT or other clients that only have MCP.
