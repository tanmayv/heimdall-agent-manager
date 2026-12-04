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
| Bridge chain index, embedded synthetic fixture | 25 | 0.120 | 0.120 | 0.120 |
| Live agent search, historical private fixture | 26 | 0.269 | 0.269 | 0.269 |

The synthetic fixture covers chain, task, decision, dead end, memory, comment,
compound, and natural-language questions. The current in-memory Bridge index
indexes only chain titles and descriptions. It found all three chain answers at
rank one and none of the other answers. The synthetic baseline test uses the
same index code as the Bridge and needs no network, credentials, or running vault.

The historical real-chain measurement used both Hub search and the Bridge merge.
It is recorded for context, not as an expected score for the offline runner.
The old search command relays query text to the Hub. The new runner uses only
the Bridge chain index, so compare new results on the same corpus and retrieval
path. An improvement should be measured against the corresponding baseline.

## Running the eval

From the checkout root in the dev shell:

```sh
scripts/dev-odin.sh test src/lib/recall_eval
scripts/dev-odin.sh test src/bridge -define:ODIN_TEST_NAMES=main.recall_eval_baseline_chain_index
```

For real work, assemble a version 1 JSON fixture with documents and questions
using the same schema as [the synthetic fixture](../src/lib/recall_eval/testdata/synthetic.json).
Give every document a unique ID and a kind. For chain documents, include the
title and use the body for the description. Include labeled child documents
even though this baseline cannot return them. Give every question a unique ID,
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
