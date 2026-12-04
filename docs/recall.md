# Recall evaluation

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
queries to the Hub. Live `agent.search` still relays the caller's query to the
Hub to return its other search hits.

## Running the eval

From the checkout root in the dev shell:

```sh
scripts/dev-odin.sh test src/lib/recall_eval
scripts/dev-odin.sh test src/bridge -define:ODIN_TEST_NAMES=main.recall_eval_lexical_synthetic_floor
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
