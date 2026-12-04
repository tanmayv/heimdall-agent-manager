# Bridge-local search and recall

`ham-ctl recall "why did we reject that timeout?" --token-budget 1800` calls
`agent.recall` and returns ranked excerpts with source IDs and warnings. Use
`ham-ctl search "literal phrase" --scope task,comment` for exact-first, paged
results. The local paths share the same ranker. Exact ID, title and phrase
matches come first. Then reciprocal rank fusion combines FTS5 BM25 and brute-force
cosine top lists, with bounded recency, type and optional `--near-*-id` boosts.
Each candidate arm is capped at 256 hits. Stable IDs break ties. Search pins the ranking time and snapshot across pages.

Default, mixed and local agent search scopes do not relay the query. An explicit
selection made only of Hub scopes (conversation, message, agent, agent_instance,
project, artifact or skill) still uses Hub lexical search and sends it the query.
Human-mode search is unchanged. Recall never relays query text or results.

Vectors live beside the FTS index in Bridge RAM, under one SHA-256 model fingerprint.
A model change clears old vectors and re-embeds in bounded background batches.
Lexical search stays available while embeddings are disabled, rebuilding, or
unavailable. Vault lock drops both indexes. Feed updates and tombstones remove the
old vector in the same transaction. Usage receipts contain only the IDs of memory
hits actually returned. Recall reserves its budget for serialized items including
citations, charging UTF-8 bytes as a conservative estimated token bound. It stops
at the first item that cannot fit and returns a warning.

## Recall in task prompts

On a Bridge with a ready recall index, task delivery can add up to five cited
items to `TASK.md` under **Relevant prior work**. The selector uses the current
title and goal, searches the same local exact and lexical recall arms, and
excludes the current chain and task. It also keeps the most relevant chain
dead ends, reserves two slots for recent ones, merges near-duplicates, and
points back to the retained handoff history. Coordinator notes are kept intact.

During bootstrap, the selector can also rank facts for `MEMORY.md` after
habits and agent, project, or role guidance. Ranking cannot add an entry that
the current bootstrap manifest did not authorize. Whole entries fit within
the configured memory budget (12,000 bytes by default). The existing bounded
lookup line still lists omitted memories by title and ID. An authorized memory
can be cited in the launch's `TASK.md` too. The first ordinary lease read keeps
those citations if it receives the same pack. A changed pack or explicit
refresh does not reuse a prior launch's memory authorization.

Prompt recall never contacts the Hub or starts an embedding worker. It uses
the index only if an immediate lock is available and skips enrichment on a
query error or a 15 ms SQLite deadline. A busy, locked, stale, or warming
index leaves the legacy prompt rendering in place. To disable all three
prompt changes without disabling search or the recall command:

```toml
[bridge]
recall_prompt_context_enabled = false
```

The prior-work score cutoff (0.0174) was selected on the existing synthetic
recall fixture. These results use the production prior-work kinds and the
five-item limit. Chain and comment labels are ineligible, leaving 24 labeled
items across 20 of the full 25 questions. Questions without eligible labels
still count against precision if they produce citations.

| Score cutoff | Precision | Evidence recall | Questions with a relevant citation |
|---:|---:|---:|---:|
| None | 24/65 (36.9%) | 24/24 (100%) | 20/20 |
| 0.0170 | 24/60 (40.0%) | 24/24 (100%) | 20/20 |
| 0.0174 | 20/39 (51.3%) | 20/24 (83.3%) | 18/20 |
| 0.0176 | 19/33 (57.6%) | 19/24 (79.2%) | 17/20 |
| 0.0180 | 11/15 (73.3%) | 11/24 (45.8%) | 11/20 |

Run the sweep with
`scripts/dev-odin.sh test src/bridge -define:ODIN_TEST_NAMES=main.prompt_recall_eval_threshold`.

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
scripts/dev-odin.sh test src/bridge -define:ODIN_TEST_NAMES=main.recall_eval_lexical_synthetic_floor,main.recall_small_tier_hybrid_quality_floor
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
