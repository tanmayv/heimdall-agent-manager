---
name: memory-management-workflow
description: Propose and read durable Heimdall memories. Pick a project or global scope, optionally restrict to a role template, and leave approval to the owner.
---

# Heimdall memory management

Use memories for long-term knowledge: project rules, habits, facts, expertise. All commands use `./bin/ham-ctl`.

## Scope
Answer two questions:
- **Where is it true?** Omit the scope flags for your current project, or select one with `--project <project-id>`. Use `--global` explicitly if it is true across projects for this owner. With no current project you must choose one of these flags.
- **Who is it for?** Omit the role flag for any agent in that scope. Use `--template <template-id>` for a role shared by agents initialized from that template.

New proposals cannot target a particular agent or bridge. Existing memories with those targets still match as before. In Memory settings, select a destination and request a migration card. The audience stays unchanged until the owner accepts that card.

## Types
- `fact`: static declarative truth or project configuration.
- `habit`: behavioral pattern or operational preference.
- `episode`: record of a specific past event or task run outcome.
- `expertise`: special knowledge, architectural insight or deep domain rule.
- `skill`: machine-actionable procedure or SKILL.md instruction set.

Template is the optional role filter (`--template`), not a type.

## Propose, review, approve
- Every proposal needs a descriptive title, a type, an actionable body and concrete evidence. Read existing memories first to avoid duplicates; never store secrets.
- Agents propose with `ham-ctl memory propose`; the memory is `pending`.
- Approval is a HUMAN/operator action; there is no agent `memory approve` verb. A human approves in Settings -> Memory, via `ham-ctl hub memories approve <id>` (hub/user token), or by accepting a Curator action card (`memory.approve`, see `action-cards`). Approval makes it `active`; proposals can also be edited or rejected.
- You only propose and read (`propose`, `list`, `show`, `content`); you cannot approve your own or others' memories. System memories (`owner_user_id = 'system'`) are read-only.

## Commands
```bash
./bin/ham-ctl memory propose --type fact --title "Build rule" --body "Run tests before committing."
./bin/ham-ctl memory propose --type habit --title "Reviewer checklist" --body "..." --project <project-id> --template <template-id>
./bin/ham-ctl memory propose --type habit --title "General practice" --body "..." --global
./bin/ham-ctl memory list [--status active|pending] [--type <type>] [--agent-ids ...] [--project-ids ...] [--bridge-ids ...] [--template-ids ...] [--limit N]   # metadata only
./bin/ham-ctl memory show <memory-id>      # full details: body + evidence
./bin/ham-ctl memory content <memory-id>   # raw body
```
