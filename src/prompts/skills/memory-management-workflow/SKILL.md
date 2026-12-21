---
name: memory-management-workflow
description: Propose and read durable Heimdall memories. Pick a project or global scope, optionally restrict to a role template or one agent, and leave approval to the owner.
---

# Heimdall memory management

Use memories for long-term knowledge: project rules, habits, facts, expertise. All commands use `./bin/ham-ctl`.

Use `./bin/ham-ctl recall "short question" --scope memory --limit 5` to find
applicable active guidance and possible duplicates. Verify the cited record with
`memory show`. A warming or locked Bridge may not have complete results; consult
`MEMORY.md` and the memory list before deciding a record is missing.

## Scope
Answer two questions:
- **Where is it true?** Omit the scope flags for your current project, or select one with `--project <project-id>`. Use `--global` explicitly if it is true across projects for this owner. With no current project you must choose one of these flags.
- **Who is it for?** Pick the widest audience the lesson really applies to:

| Audience | Flag | Use when |
| --- | --- | --- |
| Any agent | none | Project rules and facts every agent in that scope needs. |
| One role | `--template <template-id>` | A practice for every agent of a role, such as all reviewers or all workers. |
| One agent | `--agent <agt_id>` | A lesson tied to one durable agent identity, such as a named reviewer's habit or a correction the user gave that agent. It applies to every instance of that agent. |

`--template` and `--agent` can be combined, and both work with `--project` or `--global`. Each takes one id. Your own agent id is `agent_id` in `./bin/ham-ctl context`; another agent's id comes from `agents list`. Prefer role or project scope when the lesson would help other agents too.

New memories cannot target a bridge or several agents, projects or roles. Existing memories with those targets still match as before. In Memory settings, select a destination and request a migration card. The audience stays unchanged until the owner accepts that card.

## Types
- `fact`: static declarative truth or project configuration.
- `habit`: behavioral pattern or operational preference.
- `episode`: record of a specific past event or task run outcome.
- `expertise`: special knowledge, architectural insight or deep domain rule.
- `skill`: machine-actionable procedure or SKILL.md instruction set.

Template is the optional role filter (`--template`), not a type.

Catalog skills (added in the Skills section) are not memories: the owner installs and edits them in the UI; you can only read them with `ham-ctl skill list|show`, so suggest a new one as a `skill` memory.

## Propose, review, approve
- Every proposal needs a descriptive title, a type, an actionable body and concrete evidence. Read existing memories first to avoid duplicates; never store secrets.
- Agents propose with `ham-ctl memory propose`; the memory is `pending`.
- Approval is a HUMAN/operator action; there is no agent `memory approve` verb. A human approves in Settings -> Memory, via `ham-ctl hub memories approve <id>` (hub/user token), or by accepting a Curator action card (`memory.approve`, see `action-cards`). Approval makes it `active`; proposals can also be edited or rejected.
- You only propose and read (`propose`, `list`, `show`, `content`); you cannot approve your own or others' memories. System memories (`owner_user_id = 'system'`) are read-only.

## Replace a memory without losing its history

When new guidance replaces an active memory, add `--supersedes <memory-id>`
to the proposal and keep the same audience. Approval activates the replacement
and retires the old record from normal recall and bootstrap. Until approval
the old guidance remains active. Supersession is not deletion and does not
cascade to other records. For extra context that is still compatible with the
old guidance, propose an addition instead.

## Knowledge topics

Use a topic for an evolving answer or stable named question with multiple
sections. Read the current version with `topic list` and `topic show <topic-id>`
while the vault is unlocked. Topics have a global or
project scope and optional role, selected with `--role <template-id>` on
`topic create` (memories use `--template`). The reserved
`about-the-user` key is global.

Agent `topic create` and `topic append` publish a new current version directly.
Use `topic edit` to change or remove existing sections and `topic pin` to
request a pin change. These agent actions return an owner approval card.
An unapproved edit does not replace the current version. For a maintenance
sweep, use `topic batch --file <json> [--reason <text>]` to propose one card for
all edits and any new topics. Read each edit's revision with `topic show` and
put it in the file as `expected_revision`. Entries use `replace`, `metadata`,
or `create` (see `ham-ctl topic help` for fields). A stale revision or failed
entry leaves all topics unchanged. Use `topic archive`
with one or more topic IDs to propose retiring them in a single card. Approved
archives hide the topics from normal listings, bootstrap and recall but reserve
their keys and keep their content. Use `topic list --include-archived` to find
them or `topic unarchive` to propose restoring a topic.

## Commands
```bash
./bin/ham-ctl memory propose --type fact --title "Build rule" --body "Run tests before committing."
./bin/ham-ctl memory propose --type habit --title "Reviewer checklist" --body "..." --project <project-id> --template <template-id>
./bin/ham-ctl memory propose --type habit --title "General practice" --body "..." --global
./bin/ham-ctl memory propose --type habit --title "Cite file:line in findings" --body "..." --global --agent <agt_id>
./bin/ham-ctl memory propose --type fact --title "Updated build rule" --body "..." --supersedes mem_123 --project proj_123
./bin/ham-ctl topic list --project proj_123
./bin/ham-ctl topic show ktop_123
./bin/ham-ctl topic batch --file sweep.json --reason "Consolidate the runbooks"
./bin/ham-ctl topic archive ktop_123 ktop_456 --reason "Superseded drafts"
./bin/ham-ctl topic unarchive ktop_123
./bin/ham-ctl memory list [--status active|pending] [--type <type>] [--agent-ids ...] [--project-ids ...] [--bridge-ids ...] [--template-ids ...] [--limit N]   # metadata only
./bin/ham-ctl memory show <memory-id>      # full details: body + evidence
./bin/ham-ctl memory content <memory-id>   # raw body
```
