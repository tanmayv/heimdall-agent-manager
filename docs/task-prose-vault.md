# Vault-sealed task prose

The task API stores authored brief goals and acceptance items, and lease handoff
summaries, decisions, dead ends and next steps as existing vault v2 envelopes.
The CLI and browser seal the text before submission. Raw REST or local agent RPC
writers must supply envelopes for these fields. Ownership, counters, facet
structure and unrelated metadata retain their current wire formats.

MCP keeps its existing opt-in device or hosted transform and trust model. The
request can carry plaintext transiently, and the Hub validates the transform's
envelopes before persisting the task. Device and hosted detail reads open allowed
fields using the same transform as existing task text.
See [the hosted vault trust model](mcp-hosted-vault.md).

Hub-generated workflow and attention brief prose is exempt and is not claimed
to be ciphertext-only. Native Hub-generated recovery instructions are also
system-authored, not authored prose. Readers continue to support legacy
plaintext alongside vault envelopes while owners re-seal existing content.
New audit snapshots omit unsealed historical requirement prose with an
explicit `legacy_plaintext_omitted` marker. Existing historical snapshots are
still readable. Mechanical chain summaries display the first line of sealed
handoff prose after opening it, while the original handoff retains every line.

## Re-seal existing rows

Run the command on the enrolled Bridge machine with that Bridge's vault
unlocked and its matching config and credential available. Start with a dry run.

```sh
ham-bridge vault reseal-task-prose --config /path/to/bridge.toml --dry-run
ham-bridge vault reseal-task-prose --config /path/to/bridge.toml --apply
```

The command defaults to dry run. It prints only the numbers of scanned rows,
eligible rows, changed rows and conflicts. It reads owner-scoped pages of
legacy prose, encrypts on the Bridge and submits only sealed replacements.
It covers task briefs, handoff facets, stored proposal briefs, titles and
descriptions, and the scoped copies in task audit events. Re-sealing a handoff also refreshes its chain's
stored mechanical summary in the same transaction, preserving curated notes.
Generated workflow and attention briefs are
not rewritten, nor are native recovery briefs. It does not change task state, requirement revisions or
attempt numbering.

A concurrent edit can cause a row to be skipped. The command reports that
as a conflict and exits nonzero. Rerun after the writer finishes. Previously
sealed values are preserved, so normal repeat runs report no eligible rows.
The tool works on logical records. It does not rewrite historical backups
or manage database retention.

## What agents read

The agent's scaffolding is compiled into the Bridge, not taken from the Hub: the
AGENTS.md/CLAUDE.md template, the built-in role templates (persona and
instructions), the built-in skills and the TASK.md Protocol Rules. The Bridge
renders them from its own copies and fills in only per-agent values (project,
memories, persona and instructions, task fields). A Hub that serves different
scaffolding changes nothing the agent reads; the Bridge logs the difference.

On a Bridge that belongs to a vault account, sealed content is what reaches the
agent. Fields that only the account seals are withheld when they arrive
unsealed: handoff prose, memory entries, memory skills, skills sent as plain
Markdown, the persona and instructions of a user's own template, and chat
message bodies. The agent sees a fixed note in their place. Prose the Hub may
legitimately write itself, or that older clients saved unsealed, is shown inside
a fixed "unverified" block. This applies to task descriptions, brief goals and
acceptance items, the chain summary, agent instructions and project details.
Titles and other short values are shown as one plain line.

The same rules apply to what an agent reads through `ham-ctl`: `task show`,
`task list`, `task comments` and `task fetch`, and bot `channel read` and
`channel history`. Comments and inbound channel messages are shown in the
unverified block, since the Hub legitimately stores them as plain text.
Plan bodies are shown in the unverified block too, and review findings,
questions and their options in the inline form. Handoff fields (summaries,
decisions, dead ends and next steps) are withheld when unsealed. A field the
Bridge does not recognise is shown as one line, so a newly added Hub field
cannot start a new instruction line.

The browser seals task titles and descriptions, agent instructions and template
persona and instructions on save. While the vault is locked it refuses the save
instead of sending plain text. Re-saving an older item, or running the re-seal
command above for task prose, moves it out of the unverified block.

An account without a vault keeps working with plain text throughout. That is a
lower-assurance mode: the Bridge has nothing sealed to compare against.
