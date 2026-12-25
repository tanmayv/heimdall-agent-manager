# Bridge-local search and recall

`ham-ctl recall "why did we reject that timeout?" --token-budget 1800` calls
`agent.recall` and returns ranked excerpts with source IDs and warnings. Use
`ham-ctl search "literal phrase" --scope task,comment` for exact-first, paged
results. The local paths share the same ranker. Exact IDs come first, then
text-matching topic sections, then ordinary title and phrase matches. The `task` scope also includes handoffs, decisions, dead
ends and hiccups. A qualified source ID (including a task-derived source ID)
can be passed back as an exact query. Then reciprocal rank fusion combines FTS5 BM25 and brute-force
cosine top lists, with bounded recency, type and optional `--near-*-id` boosts.
Each candidate arm is capped at 256 hits. Stable IDs break ties. Search pins the ranking time and snapshot across pages.

Default, mixed and local agent search scopes do not relay the query. An explicit
selection made only of Hub scopes (conversation, agent, agent_instance,
project, artifact or skill) still uses Hub lexical search and sends it the query.
Human-mode search is unchanged and uses Hub lexical search. Recall never
relays query text or excerpts, and rejects Hub-only scope selections. Mixed
requests ignore Hub-only scopes and report `hub_only_scopes_not_searched`.
Use `--project-ids`, `--chain-ids` and `--task-ids` to restrict candidates.
The singular `--near-project-id`, `--near-chain-id` and `--near-task-id` flags
boost nearby hits without changing which rows are eligible. Neither IDs nor
scores widen owner or memory-audience permissions.

Vectors live beside the FTS index in Bridge RAM, under one SHA-256 model fingerprint.
A model change clears old vectors and re-embeds in bounded background batches.
Lexical search stays available while embeddings are disabled, rebuilding, or
unavailable. Vault lock drops both indexes. Feed updates and tombstones remove the
old vector in the same transaction. Usage receipts contain only the IDs of memory
hits actually returned. Recall reserves its budget for serialized items including
citations, charging UTF-8 bytes as a conservative estimated token bound. It stops
at the first item that cannot fit and returns a warning.

## Recall in the command palette

The UI's Cmd+K palette has a Recall category. It sends op `recall` on the
sealed task-chain search relay, the same Hub-blind envelope as chain search
and recall citations, so the Hub never sees the query, excerpts or item IDs.
The Bridge answers only for its enrolled owner and accepts only `query`,
`scopes`, `project_ids`, `chain_ids`, `task_ids`, `limit` (1-20) and
`token_budget`. It returns the same `Agent_Recall_Bundle` as `agent.recall`.
Because the owner can open every one of their conversations and topics, this
path does not narrow messages to one conversation or topic sections to one
project or template, as the agent path does. Owner scoping still applies, and
the palette does not record memory or topic usage. A message item carries its
`conversation_id` so the palette can open the conversation at that message.

Recall is slow, so the palette keeps type-ahead cheap for the Bridge
(`createRecallScheduler` in `src/ui/components/ui/patterns/paletteSources.ts`).
It runs only while the Recall tab is open (the All tab shows commands and Hub
search), from 3 characters and after a 500 ms pause in typing. One recall runs
at a time: when a newer query is due, or the user leaves the Recall tab or
closes the palette, the running one is aborted. Successful answers are cached
for 60 seconds per query, scope and owner, so backspacing, switching tabs or
reopening the palette reuses them. Recall does not hedge to a second Bridge:
the second one is asked only if the first fails.

An aborted recall is cancelled on the Bridge too. The UI posts
`POST /api/v1/task-chains/search/relay/cancel {bridge_id, request_id}`; the Hub
takes the owner from the session and forwards `task_chain_search_cancel` (only
that correlation, never the envelope). The Bridge handles it inline on the
reader, ahead of the queued searches, and remembers {owner, request_id} for 10
seconds (`src/bridge/task_chain_search_cancel.odin`). A queued search that was
cancelled answers `cancelled` without opening its envelope or querying the
index. A palette recall that is already running checks again once its query
embedding is ready, before it takes the index lock; a query already inside
SQLite runs to the end.

## Recall over MCP

Agents outside Ninjy search through the MCP tool `recall.search`
([arguments and refusals](mcp-capabilities.md#searching-earlier-work)). The Hub sends one Bridge a
`recall` device job with the signed connector consent. The Bridge verifies it like every other MCP
job and answers as the owner, limited to the kinds the consent may read
(`src/bridge/mcp_recall.odin`, `src/lib/vault/control_recall.odin`). It records no memory or topic
usage.

Unlike `ham-ctl recall` and the palette, this path is not Hub-blind. An MCP client sends its query to
the Hub and reads the answer from it, so the query and excerpts pass through Hub memory in plaintext.
The Hub does not store or log them.

## Configure a Bridge

Embeddings are off by default. In Home → Fleet, expand an online Bridge and
open **Local search embeddings**, or use the Fleet CLI with your operator
credentials:

```sh
ham-ctl bridge fleet embedding <bridge-id>
ham-ctl bridge fleet embedding-set <bridge-id> --tier small --idle-only false
ham-ctl bridge fleet embedding-set <bridge-id> --tier none
```

| Tier | Pinned model | Dimensions | Download |
|---|---|---:|---:|
| `none` | Lexical only | — | — |
| `small` | `bge-small-en-v1.5` | 384 | 25 MB |
| `medium` | `bge-base-en-v1.5` | 768 | 68 MB |
| `large` | `bge-large-en-v1.5` | 1024 | 208 MB |

The English BGE Q4_K_M weights are public. The registry pins their revision,
size and SHA-256. The optional Linux CPU worker receives text and returns
vectors over local pipes. With other platforms, no worker, a model still
warming, or an active agent that keeps an idle-only Bridge busy, use the
lexical path. A locked vault cannot serve the decrypted index at all. See the
[worker installation and model guide](bridge-embeddings.md).

## Feed, vault and restart

The [Hub feed](bridge-recall-feed.md) supplies owner-scoped sealed content and
change metadata. The Bridge opens eligible documents with its vault keyring and
never tokenizes or embeds ciphertext. Decrypted index fields and live vectors
stay in memory. Lock closes the index and fences in-flight operations even if
the next unlock reuses the same key epoch.

For document vectors only, warm restart or unlock can rehydrate from the
authenticated vault-sealed cache in the local (Hub, Bridge ID) vault scope.
An epoch-keyed HMAC of the vault identity, model fingerprint and exact inference
input names each entry and is checked inside the seal. A miss, changed input,
or invalid entry can be recomputed. Query vectors are never cached. A model
switch or disable invalidates the old cache before the new setting is committed.
Vault reset, retirement and prune remove it with the scoped vault state.
Ordinary lock and shutdown preserve only the sealed cache on disk. No Hub-hosted
vector index or Hub-side embedding service is involved.

## Knowledge topics and message context

At launch, the Bridge adds an **About the user** block
from the global `about-the-user` topic (up to 2,048 UTF-8 bytes) and a
**Knowledge topics** index (up to 1,536 bytes) to `MEMORY.md`. Neither
uses the ordinary memory budget. Topics follow the agent's project and
template scope. Pinned topics come first, followed by matches to the task
or latest conversation message, topics used during this Bridge session,
and most recently updated topics. Each entry has a `ham-ctl topic show`
command. If the list overflows, `ham-ctl topic list` shows the rest.
If the feed is still warming, bootstrap reads the agent's sealed topic
pages directly. This fallback does not run during chat delivery.

Recall gives text-matching sections priority over ordinary results, while
a copied citation ID still opens its exact source first. For example,
`ham-ctl recall "How do we recover the WAL?" --scope topic` searches
topic sections in all of the owner's projects. Add `--project-ids` to pick
projects; a broader recall that names projects includes their topics too. Other
recalls and automatic hints keep to the agent's current project and role. The Bridge resolves audience metadata from the Hub
without sending the query, and falls back to global topics if routing
metadata is unavailable. Chat citations are limited to the agent's own
conversation. Topic usage ordering resets with the vault index.

New user messages can get a separate **Context you may need** follow-up,
with up to three cited topic sections or earlier messages in that
conversation. The Bridge delivers the original message unchanged. A
bounded Bridge-local queue processes complete user inputs in the background,
with at most one active query per agent. It skips requests older than 30
seconds from the original Hub timestamp, messages with no verified timestamp,
and messages the agent has already answered. Older Hubs without the timestamp
still deliver PTY messages normally. They do not trigger PTY hints.
The one-second recall
budget covers lexical lookup and opportunistic use of an already warm local
embedding worker. No model starts as a result of a hint. A contended,
unavailable or low-confidence lookup can produce no follow-up. Structured
quote metadata stays with the original chat message and does not seed a hint.

The Bridge reserves citations while a hint is pending and remembers them
only at dispatch. It releases the reservation for a dropped hint and clears
this history and pending hints on vault lock. Notice queues carry only sealed hint text.
An item cited once is not hinted again in the same conversation while the
agent keeps its context. When the agent starts a fresh session, the Bridge
forgets that conversation's history, so a relevant item can be hinted once
more. A fresh session is any launch from the Hub (start, restart, reconfigure,
context rollover) or a provider clearing its context in place (Claude
`/clear`). A resumed session (ACP session load, Codex thread resume, a
reattached runtime) or a compaction keeps the history. A hint confirmed only
after the reset is not remembered.
The optional recall debug output records a request number, queue and query
time, candidate count and numeric outcome. Set
`recall_message_context_enabled = false` under `[bridge]` to disable
follow-ups without disabling explicit recall or topic delivery.

The separation between a pinned profile and a compact discovery index was
adapted from Synap Core's profile overview and compaction design
(`synap/cloud/application/profile`, `synap/cloud/application/compaction`,
revision `9eb5159`). Heimdall reads current, user-controlled topics
locally instead of generating or maintaining profile versions.

## Recall in task prompts

On a Bridge with a ready recall index, task delivery can add up to three cited
items to `TASK.md` under **Relevant prior work**. The selector uses the current
title and goal, searches local lexical evidence, and excludes the current
chain and task from the prior-work section. Both hints and prior work require
matching evidence above the delivery relevance bar and a valid typed citation.
Prior work also has to match the task title's subject, so procedural details
in a long goal do not qualify a task about a different feature.
Topic sections respect global,
project and role scope when known from the current bootstrap. Without
trusted scoped metadata, only global, unfiltered topics qualify. The
selector also keeps the most relevant chain
dead ends, reserves two slots for recent ones, merges near-duplicates, and
points back to the retained handoff history. Coordinator notes are kept intact.

During bootstrap, the selector can also rank facts for `MEMORY.md` after
habits and agent, project, or role guidance. Ranking cannot add an entry that
the current bootstrap manifest did not authorize. Whole entries fit within
the configured memory budget (12,000 bytes by default). The existing bounded
lookup line still lists omitted memories by title and ID. An authorized memory
can be cited in the launch's `TASK.md` too. The first ordinary lease read keeps
the prior-work section if it receives the same pack in the same vault
generation. A changed pack or explicit refresh does not reuse a prior
launch's memory authorization.

Prompt recall never contacts the Hub or starts an embedding worker. It waits
briefly for a usable index and shares a 45 ms deadline across lock admission
and SQLite queries. A locked or stale index fails closed. If only auxiliary
memory or dead-end ranking times out, the completed prior-work result can
still be shown. To disable prompt enrichment without disabling search or
explicit recall:

```toml
[bridge]
recall_prompt_context_enabled = false
```

Unlike explicit Search and Recall, prompt and message delivery use a bounded
whole-term BM25 query with exact-title and phrase boosts over its shortlist.
A copied citation resolves directly by its indexed key within the same scope.
The fused score must exceed 0.014. A candidate without an exact match must
also clear a raw BM25 floor of 2.0 or 45% of the strongest lexical match
of its source type, whichever is higher. This lets a well-supported lexical
match through without a vector and avoids treating lexical rank alone as
proof of relevance. A render with no admitted result has no prior-work heading.

Set `HAM_RECALL_TIMING=1` on a diagnostic Bridge to log one
`recall_delivery` line for each task render or eligible unread input. The
surface label, counts and terminal status contain no query, input body,
titles or excerpts. Status codes are in
`src/bridge/recall_delivery.odin`. For example, 0 means selection ran, 5
means contention exhausted the deadline, 6 means a cold index exhausted the
deadline, and 9 means the deadline expired during delivery.

The historical rank-only score sweep still runs with
`scripts/dev-odin.sh test src/bridge -define:ODIN_TEST_NAMES=main.prompt_recall_eval_threshold`.
It does not measure the delivery shortlist or the BM25 evidence floor.

## Completed and archived chains

An active chain is hot and retains individual comments and handoffs in recall.
After completion, the unlocked Bridge builds a sealed digest from indexed
evidence. The warm tier retains the digest, decisions, dead ends and hiccups.
Individual comments and full handoffs are removed from the local index, not
from the Hub. The digest cites recorded commits and includes key files when
their Git objects are available on the Bridge. The CLI seals completion
summaries before either native or agent transport. Recall does not fetch legacy
plaintext outcomes. It can use saved sealed handoffs as outcome evidence, even
if the chain was archived before the Bridge fetched it.

The task itself stays in the index only as a metadata-only row with no title
or text. Text and semantic queries never match it, but its exact task ID still
resolves to it, with its chain ID, so a copied citation from a completed chain
leads to the chain digest.

Archived chains are cold and excluded by default. Use
`ham-ctl recall "checkpoint" --include-archived` to consult their compact
evidence, including exact task IDs. Reopening a chain restores indexing from the unchanged source rows.
The synthetic compaction test reduced indexed prose from 7,469 to 473 UTF-8
bytes (94%). This measures the retained text payload, not process RSS.

Chain completion does not propose memories. The digest is its only output, and
memories are written later, on purpose, by an agent reading this record. The Hub
still stores the digest from older Bridges that send proposals, but ignores the
proposals. Memories already pending from earlier completions stay pending until
a user decides, and they still hold the chain back from auto-archive.
A completion stays pending if the Bridge cannot read any of its stored outcome
evidence.

### Knowledge check

After a chain completes, the unlocked Bridge checks it against knowledge
topics as one more step of its 30-second refresh pass. It pulls up to 16
unchecked chains from `GET /api/v1/bridge/knowledge-checks`, and turns each
changed done task into several items: one for its title, goal and
description, one per decision and one per dead end (repeats across attempts
count once; each item is clipped at 1,500 bytes). Separate items stop long
decisions from crowding the dead ends out of a single clipped query. The
submit summary is not used: it repeats the dead ends and is dropped when a
chain is compacted. A part that still holds a sealed `vault:` token is left
out. Each item ranks the topic sections the task's project can see and votes
for its best topic, but only when the match is strong enough on its own;
something always ranks first, so rank alone is not evidence:

- With embeddings ready, the best section's cosine similarity must be at least
  0.70. On the production model (bge-small-en-v1.5) related tasks scored 0.71
  to 0.96 against the live topics and unrelated ones 0.55 to 0.69.
- Without them, the section must share at least 3 meaningful words with the
  task (short, filler and project-wide words such as "bridge" or "build" don't
  count).

A topic is kept with at least 2 votes, which may come from one task. The
chain keeps one topic per 10 done tasks (at least 1, at most 10), most votes
first, ties by topic id; each topic lists the tasks that voted for it. The
result goes to `POST /api/v1/bridge/events` as
`chain.knowledge_check` (topics found) or `chain.knowledge_check_clear`, keyed
`<chain_id>:<generation>`. It carries ids and counts only, never task text.

Nothing is kept on the Bridge between passes. If the vault locks, the index
changes or a post fails, the chain stays unchecked on the Hub and is redone;
the key makes a repeat a duplicate. A pass scores about 200 items and always
finishes its first chain. Results are posted in batches sized to stay under
the Hub's 64 KB body limit.

Completed tasks are compacted and their rows carry no text. The Hub still sends
a compacted task's title and goal, and the Bridge keeps them in a table search
cannot read, only for this check.

The Hub registers both types. A result moves the chain's check row for the
generation the Bridge read: `needs_action` with the matched topics and tasks,
or `no_action`. A result for any other generation is refused as `stale`. Only
`chain.knowledge_check` fires an event, with ids and counts (`project_id`,
`generation`, `topic_ids`, `topic_count`, `max_task_count` and the new task,
decision and dead-end counts); the per-task matches stay on the row. It is an
automation trigger with the presets "Topics touched" and "Chain with new
decisions", and it appears in the event catalog.

An agent reads the check with `ham-ctl task-chain knowledge-check <chain-id>`
and closes it with `--check <check-id> --outcome acted|discarded [--note
<text>]`. `task-chain show` reports the same state. For an example rule and
prompt that routes these checks to an agent, see "Chain knowledge checks" in
[knowledge-topics.md](knowledge-topics.md).

## Recall evaluation

The recall harness measures whether a retriever returns the evidence an agent needs.
Recall@5 and Recall@10 are the fractions of expected IDs found by those ranks.
MRR is the reciprocal rank of the first expected ID in the returned top ten,
or zero for a miss. The metrics are averaged across questions. Each result
occupies its original rank, and a relevant ID earns credit only at its first
occurrence.

## Baselines

| Retrieval path | Questions | Recall@5 | Recall@10 | MRR |
|---|---:|---:|---:|---:|
| Bridge chain-only baseline, embedded synthetic fixture | 25 | 0.120 | 0.120 | 0.120 |
| Bridge lexical index, same synthetic fixture | 25 | 0.960 | 1.000 | 0.945 |
| Live agent search, historical private fixture | 26 | 0.269 | 0.269 | 0.269 |

The synthetic fixture covers chain, task, decision, dead end, memory, comment,
compound, and natural-language questions. The lexical test uses the production
SQLite FTS5 schema and ranker with the full synthetic corpus. It enforces a
Recall@10 floor of 0.70. The query combines literal prefix terms with OR,
stems them through FTS5's Porter tokenizer, and weights title more strongly
than body in BM25. The stop-word and stemming discussion in Synap Core
(`synap/cloud/shared/bm25.py` and `tokenizer.py` at `9eb5159`) informed the choice
to give inflected words a chance to match without requiring every query term.
The implementation uses SQLite's tokenizer and scorer.

The historical private measurement included the Hub search relay and is not a
lexical offline target. Neither the synthetic test nor the offline runner sends
queries to the Hub. See the explicit Hub-only search exception above.

## Running the eval

From the checkout root in the dev shell:

```sh
scripts/dev-odin.sh test src/lib/recall_eval
scripts/dev-odin.sh test src/bridge -define:ODIN_TEST_NAMES=main.recall_eval_baseline_chain_index,main.recall_eval_lexical_synthetic_floor,main.recall_small_tier_hybrid_quality_floor
```

The hermetic hybrid test uses the pinned small BGE model's quantized vectors
for this synthetic fixture. It enforces Recall@10 of at least 0.85 overall and 0.50
for the natural-language subset. To regenerate the vectors with the worker and
SHA-256-pinned small weights installed together:

```sh
python3 tools/bridge_embedding/eval_vectors.py /path/to/embedding > src/lib/recall_eval/testdata/small_vectors.json
```

For real work, assemble a version 1 JSON fixture with documents and questions
using the same schema as [the synthetic fixture](../src/lib/recall_eval/testdata/synthetic.json).
Give every document a unique ID and a kind. For chain documents, include the
title and use the body for the description. Include labeled child documents (the standalone offline runner still reports
the chain-only baseline). Give every question a unique ID,
a category, a query, and one or more unique expected document IDs.

Keep the private fixture encrypted outside the repository. Run the tool locally
on the Bridge host, with decrypted fixture JSON on stdin. For example, for an
age-encrypted fixture:

```sh
set -o pipefail
age --decrypt /path/outside/repository/recall-fixture.json.age |
  scripts/dev-odin.sh run tools/recall_eval
```

Do not write the decrypted JSON to an intermediate file. The runner creates a
private in-memory index, rejects vault envelope tokens in indexed content or
queries, and closes the index before exiting. It makes no network requests and
prints only the question count and aggregate scores. It does not use or change
the running Bridge's index, which is still cleared on vault lock.

### Build or refresh the real-chain fixture

The private live fixture is version 1 JSON with a `note` and a list of
`questions`. Each question has a unique `id`, a `category` (`chain`, `task` or
`natural`), a `query`, and `expected`, a list of Heimdall IDs. Follow these
rules when you write or refresh it:

- Each expected entry must be a full `chain_…` or `task_…` ID that
  `agent.recall` can return as `source.id`. Short labels, titles or step names
  never match and score zero.
- Use only chains and tasks of the Bridge owner. A task or chain that was
  deleted, or belongs to another owner, cannot be found.
- When a gold task's chain is completed, its task text is compacted. Only
  its exact ID, the chain digest, decisions, dead ends and hiccups remain.
  A `task` or `natural` question about it can only find that evidence. Label
  the chain ID too, or move the question to a task in an active chain. Labels
  in archived chains also need `include_archived`.
- Recheck the labels after chains complete or are archived, and before you
  compare scores across runs.

Before scoring, run this coverage check in the same agent session as the
evaluation below. It looks up every expected ID by exact ID and prints only
counts per category.

```sh
python3 - <<'PY'
import json
import os
import re
import socket
from collections import Counter
from pathlib import Path

def recall_ids(query):
    sock = socket.socket(socket.AF_UNIX)
    sock.settimeout(30)
    request = {
        "v": 1, "id": "recall-coverage", "token": os.environ["HEIMDALL_AGENT_TOKEN"],
        "method": "agent.recall",
        "params": {"query": query, "limit": 10, "include_archived": True},
    }
    with sock:
        sock.connect(os.environ["HEIMDALL_BRIDGE_ENDPOINT"].removeprefix("unix:"))
        sock.sendall((json.dumps(request) + "\n").encode())
        with sock.makefile("rb") as stream:
            reply = json.loads(stream.readline(1 << 20))
    if not reply.get("ok"):
        raise ValueError("Recall is not available")
    return {hit["source"]["id"] for hit in reply["data"]["items"]}

fixture = json.loads(Path(
    "~/.config/heimdall/recall-eval/real.json"
).expanduser().read_text())
counts = Counter()
for question in fixture["questions"]:
    for expected in set(question["expected"]):
        if not re.fullmatch(r"(chain|task)_[0-9a-f]{16}", expected):
            outcome = "not an ID"
        elif expected in recall_ids(expected):
            outcome = "found"
        else:
            outcome = "missing"
        counts[(question["category"], outcome)] += 1
for (category, outcome), n in sorted(counts.items()):
    print(f"{category}: {outcome} {n}")
PY
```

Fix every `not an ID` label. For a `missing` ID, run `ham-ctl task show` or
`ham-ctl task-chain show` on it yourself, without sharing the ID, to see
whether it was deleted or belongs to another owner. If it exists, wait for
the recall feed to catch up, then check again.

### Run against real chains after deployment

The private live fixture has only labeled questions, not a document corpus.
Do not give it to the offline chain-only runner above. On an enrolled Bridge
running this recall build or newer, wait for its recall feed to be ready and
unlock the owner's vault. Use a managed agent session on that Bridge so both
`HEIMDALL_BRIDGE_ENDPOINT` and `HEIMDALL_AGENT_TOKEN` are present. Keep the fixture
outside the checkout at `~/.config/heimdall/recall-eval/real.json`, accessible
only to that user. For an encrypted fixture, open it into memory through a
local decryptor instead of creating a new plaintext copy.

Run the following in the agent session. This Linux/macOS procedure accepts
the local Unix socket or the standard IPv4 loopback endpoint. It probes
`agent.recall` with public text before opening the fixture. It does not call
`agent.search`, send queries as process arguments, or print questions,
expected IDs or returned evidence.

```sh
python3 - <<'PY'
import ipaddress
import json
import os
import socket
from collections import defaultdict
from pathlib import Path

def recall(query):
    endpoint = os.environ["HEIMDALL_BRIDGE_ENDPOINT"]
    if endpoint.startswith("unix:"):
        sock = socket.socket(socket.AF_UNIX)
        sock.settimeout(30)
        addr = endpoint.removeprefix("unix:")
    else:
        transport, host, port = endpoint.split(":")
        if transport != "tcp" or not ipaddress.IPv4Address(host).is_loopback:
            raise ValueError("Expected a local endpoint")
        sock = socket.socket(socket.AF_INET)
        sock.settimeout(30)
        addr = (host, int(port))
    request = {
        "v": 1, "id": "recall-eval", "token": os.environ["HEIMDALL_AGENT_TOKEN"],
        "method": "agent.recall",
        "params": {"query": query, "limit": 10, "token_budget": 16384},
    }
    with sock:
        sock.connect(addr)
        sock.sendall((json.dumps(request) + "\n").encode())
        with sock.makefile("rb") as stream:
            reply = json.loads(stream.readline(65536))
    if not reply.get("ok"):
        raise ValueError("Recall is not available")
    bundle = reply["data"]
    if set(bundle["warnings"]) - {"semantic_unavailable"}:
        raise ValueError("Recall is incomplete")
    if bundle["mode"] not in {"lexical", "hybrid"}:
        raise ValueError("Unknown retrieval mode")
    return [hit["source"]["id"] for hit in bundle["items"]], bundle["mode"]

try:
    recall("recall diagnostic probe")
    fixture = json.loads(Path(
        "~/.config/heimdall/recall-eval/real.json"
    ).expanduser().read_text())
    if fixture["version"] != 1 or not fixture["questions"]:
        raise ValueError("Invalid fixture")
    scores, modes = defaultdict(list), defaultdict(int)
    for question in fixture["questions"]:
        expected = set(question["expected"])
        if not expected or question["category"] not in {"chain", "task", "natural"}:
            raise ValueError("Invalid gold labels")
        ranked, mode = recall(question["query"])
        modes[mode] += 1
        row = (len(expected.intersection(ranked[:5])) / len(expected),
               len(expected.intersection(ranked[:10])) / len(expected),
               next((1 / rank for rank, hit in enumerate(ranked, 1)
                     if hit in expected), 0))
        scores["overall"].append(row)
        scores[question["category"]].append(row)
except (OSError, ValueError, KeyError, TypeError):
    raise SystemExit("No scores. Check fixture format and the updated, unlocked, ready Bridge.")

print("| Category | n | Recall@5 | Recall@10 | MRR |")
print("|---|---:|---:|---:|---:|")
for category, rows in scores.items():
    values = " | ".join(f"{sum(col) / len(rows):.3f}" for col in zip(*rows))
    print(f"| {category} | {len(rows)} | {values} |")
print("Modes:", dict(modes))
PY
```

Record the Bridge build and mode counts with the scores. If modes were mixed,
report that fact or rerun after model warmup. Do not compare the live result
as if the historical Hub-relay path and new Bridge-only path had the same
corpus and ranking.
