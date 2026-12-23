---
name: search-command
description: How to search the Bridge and Hub for text matches and non-matches — the `ham-ctl search` CLI and the `agent.search` RPC, with scopes, typed parent-id filters, negation/exclusion, previews and cursor paging — across conversations, tasks, comments, chains, memories, artifacts, agents and skills. Load before searching Heimdall or authoring tasks that need prior context.
---

# Searching Heimdall

In agent mode, `ham-ctl search` calls `agent.search` through the local Bridge. Use it
for a paged, exact-first list of chains, tasks, comments and memories. Task results
also include handoffs, decisions, dead ends and task-history hiccups. Default, `all`, and mixed scopes
stay on the Bridge. A mixed request does not search its Hub-only scopes.

An **explicitly Hub-only** scope (conversations, messages, agents, agent instances,
projects, artifacts or skills) uses the legacy lexical path and **sends the query
to the Hub**. Use only a non-private query on that path. Human CLI mode uses the
Hub API and a user token, not the Bridge-local index.

Use `ham-ctl recall "query" --token-budget 1800` for a Bridge-local bundle
with source IDs and warnings, instead of search pages. The Bridge uses hybrid
ranking when embeddings are available and lexical ranking otherwise. Neither a
recall query nor its excerpts go to the Hub. An explicit Hub-only recall is
rejected. Treat warnings such as `index_warming`, `index_stale`,
`semantic_unavailable` and `token_budget_reached` as limits on what the bundle
can prove. A locked vault has no decrypted index to query.

```sh
ham-ctl recall "Why did the previous deployment retry fail?" --scope task --near-project-id proj_123 --limit 5 --token-budget 1800
```

Use the item's `source.id` as a citation or exact lookup. Use the plural
`--project-ids`, `--chain-ids` and `--task-ids` flags for hard filters, and
the singular `--near-*-id` flags for rank boosts. For durable knowledge, recall
active memories with `--scope memory`; read named knowledge topics separately
with `ham-ctl topic list [--project <id>]` and `ham-ctl topic show <topic-id>`.
You can read and add to topics of any project. `--scope topic` recall covers
every project; narrow it with `--project-ids`. Check
`memory-management-workflow` before proposing a replacement or choosing a
project/global audience and optional role.

**Owner isolation and skills.** Every result is scoped to the caller's owner; you cannot reach another owner's data by naming its ids. **Skills are global** (owner-independent) and have no task/chain/project/conversation parent, so typed parent-id filters do NOT apply to them: a positive parent-id filter excludes skills, while a query with only negation filters still returns them.

## Parameters (CLI flag / RPC field)
| CLI | RPC | Meaning |
|---|---|---|
| `<query>` | `query` | text to match |
| `--scope csv` | `scopes` (CSV or array) | examples of scopes (agent default: local only): `conversation,message,agent,agent_instance,task-chain,task,comment,project,artifact,memory,skill` |
| `--task-ids` `--chain-ids` `--project-ids` `--conversation-ids` | `task_ids` `chain_ids` `project_ids` `conversation_ids` | KEEP only rows under the named parent, owner-AND-ed (CSV; RPC accepts a JSON string array or a CSV string) |
| `--not-in-task-ids` `--not-in-chain-ids` `--not-in-project-ids` `--not-in-conversation-ids` | `not_in_task_ids` `not_in_chain_ids` `not_in_project_ids` `not_in_conversation_ids` | DROP rows under the named parent (also owner-AND-ed) |
| `--exclude text` | `exclude` | drop hits whose matched text contains this substring |
| `--limit n` | `limit` | page size (server-clamped) |
| `--cursor` | `cursor` | page forward with the returned `next_cursor` while `has_more` is true |
| `--json` | (none) | CLI only: print the raw first-page envelope (with `next_cursor` / `has_more`) instead of auto-paging |

There is NO `--scope-ids` / `scope_ids`: use the typed per-parent filters.

- CLI usage: `ham-ctl search <query> [--scope csv] [typed id filters] [--exclude text] [--limit n] [--json]`. Auth: `--hub-url` + `--user-token` (or `HAM_HUB_URL` / `HAM_HUB_USER_TOKEN`). Human mode auto-pages and aggregates; `--json` prints the raw first-page envelope (with `next_cursor` / `has_more`) for scripted paging. Agent mode prints one page and takes `--cursor` to continue.
- RPC: `{"method": "agent.search", "params": {"query": "memory leak", "scopes": "task,comment,memory", "task_ids": ["task_1"], "chain_ids": "chain_123", "not_in_chain_ids": ["chain_9"], "exclude": "retry", "limit": 50, "cursor": ""}}`. Omit or leave empty the fields you do not need: the handler reads each missing key as empty (`agent_action_csv_field` in `src/hub/transport/http/agent_action_handlers.odin` falls back to empty), and `ham-ctl` itself sends only the non-empty ones (`src/ctl/agent_mode.odin`).

## Examples (CLI; the RPC takes the same values)
```bash
ham-ctl search "memory leak"                                              # local scopes in agent mode
ham-ctl search "deploy runbook" --scope task,comment                      # Bridge only
ham-ctl search "public formatter" --scope skill                            # sends query to the Hub
ham-ctl search zebra --scope task,comment --chain-ids chain_123 --limit 20   # only under a chain
ham-ctl search zebra --project-ids proj_1 --not-in-chain-ids chain_9      # under a project but NOT a chain
ham-ctl search timeout --exclude retry                                    # text non-match
ham-ctl search zebra --limit 50 --json    # read next_cursor/has_more, then pass --cursor
```

## Results

Local hits carry a one-based `rank` across groups. Keep the query, filters and limit
when advancing a cursor. If the index changes, restart without a cursor.

Each hit carries `type`, `id`, `label`, `sublabel`, `route`, `score`, `matched_field`, `preview` (the match bracketed, e.g. `…fix the memory [leak] before…`) and `parent` (`{id,type}` or null, e.g. a comment's parent task), inside a page envelope (`next_cursor`, `has_more`). `matched_field` is `label` (any primary title/name match: a title-vs-name distinction is NOT exposed), a secondary column such as `description`, `slug` or `instructions`, `body` (a comment body), `name` or `content` (a skill), or `id`.

## Non-matching cheat-sheet
- Drop hits containing a term anywhere in the matched text: `--exclude <term>` / `"exclude"`.
- Drop hits under a specific parent: `--not-in-*-ids` / `"not_in_*_ids"`.
- Keep ONLY hits under a specific parent: `--*-ids` / `"*_ids"` (this excludes skills).
