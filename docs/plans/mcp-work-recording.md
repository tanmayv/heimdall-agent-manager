# Recording outside work over MCP: audit and proposal

Status: the wording is implemented with this file. The `work.*` tools in section 4 are **proposed**,
not built. Audited 2026-12-24 against v0.5.168.

Goal: an agent that is connected to Ninjy over MCP, but was not launched by Ninjy, records its work by
default, and Ninjy shows that an external agent did it.

## 1. What an outside agent can record today

| Situation | Today |
| --- | --- |
| A matching published task exists | `tasks.comment` works and starts nothing. It cannot change the task's state. |
| A matching task is a draft | `tasks.comment` returns `conflict: task_draft`. |
| No matching task | Nothing fits. `tasks.create` requires an assignee and `mcp_task_target` requires an online bridge for it, so the assignee is launched. `chains.create` launches a coordinator. |
| The outside agent finishes the work | It cannot claim, submit or close the task. The task stays open, or Ninjy's own agent does it again. |
| Ninjy should show who did it | `instances.attach_external` shows an external agent in the chain, but it claims nothing, and comments are not linked to it. |

Wording can therefore cover the first row. The other rows need tools.

## 2. Attribution gaps

- A comment stores the MCP client and grant (`delegated_client_id`, `delegated_grant_id`), but the UI
  does not read them: `TaskCommentsThread.tsx` shows the comment under the user's own id. Until that
  changes, the comment text has to name the external agent.
- `instances.attach_external` needs an existing durable agent and an active chain, so an outside agent
  has to borrow the identity of one of the user's agents.
- External kinds are only `claude_cloud` and `mcp_client`.

## 3. Edge cases

| Case | Handling now | Still needed |
| --- | --- | --- |
| The agent logs its work with a tool that launches agents | Instructions and both tool descriptions forbid it | A tool that records without launching |
| A Ninjy agent already works on the task | `tasks.comment` says to read the task and ask first | An external claim, so the matcher does not launch the assignee |
| A Ninjy-launched agent also has the MCP connector and records twice | Instructions send it to `ham-ctl` | Nothing in the hub detects it |
| Trivial asks fill the log | Instructions define substantial work | None |
| Several tasks fit, or none | Ask; or say it is not recorded | `work.start` with a project |
| A retry or a second session records the same work | `request_id` deduplicates within one connection only | Match on conversation link |
| The session ends halfway | The start comment remains, with no end | Show "quiet" after 30 minutes without a call, never "done" |
| The agent says done without proof | Comment says "reported done"; state does not change | A "reported by external agent" state, separate from verified |
| No unlocked device or remote bridge | The write fails with `decryption_unavailable` | Tell the user; retry with the same `request_id` |
| The connection lacks `mcp:tasks:write` or `mcp:claims` | The tools are absent from `tools/list`; permissions are never added to an existing connection | The user reconnects and ticks them |
| The user disconnects and reconnects the client | `delegation_revoke_transaction` only marks the grant. The design's `connection_revoked` detach is not implemented, so the old external agent stays attached, its inbox refuses the new connection, and a new attach returns `external_already_attached` | Detach on revoke |
| Private content | "Never include secrets"; the text is sealed at rest, but passes through the hub in plaintext as every MCP write does | None |
| The client cuts or ignores the instructions | Under 2048 characters, with both defaults in the first 512 | Nothing can force a model to follow them. A line in the user's own CLAUDE.md, AGENTS.md or project instructions is stronger |
| The client asks before each write | The user sees approval prompts | The user allows `tasks.comment` in the client |

## 4. Proposal: `work.start` and `work.finish`

Two tools under `mcp:claims`:

- `work.start {request_id, title, goal, conversation_url, client, task_id? | project_id?}`: with a
  `task_id`, an external claim on it; without one, a new task in a chain that has no coordinator. No
  agent is launched. A repeat with the same conversation link returns the open record.
- `work.finish {request_id, work_id, outcome: done | stopped | failed, summary, links, checked, not_checked}`:
  submits through the normal review gate, and labels the result as reported by an external agent.

Progress between the two stays in `tasks.comment`, shown under the external agent's name.

This reopens a decision in [external-agents.md](external-agents.md) section 11.3, which dropped MCP
claim tools in favour of `ham-ctl` direct mode. Direct mode still suits agents that can run a command.
It cannot reach claude.ai chat, ChatGPT or other clients that only have MCP.
