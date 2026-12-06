# Bridge-local embedding model

Each Bridge starts with embeddings off. Settings → Bridges → <bridge> →
Semantic search has one On / Off switch: On selects the `small` tier. Idle-only
is suggested from the host type (on for macOS and the desktop app's own Bridge,
off for other hosts) and can be changed under Details. The section shows the
state in words (Downloading model 12 MB / 25 MB, Building vectors 1,240 /
8,000, Ready, or the failure reason) and is disabled with the reason on Windows
and Termux/Android Bridges. Home → Fleet links to this page; the setting is
separate from Fleet Apply for agent runtimes. The Bridge must be online to read
or save it. The CLI below sets any tier, including `medium` and `large`.

```sh
ham-ctl bridge fleet embedding <bridge-id>
ham-ctl bridge fleet embedding-set <bridge-id> --tier small --idle-only false
ham-ctl bridge fleet embedding-set <bridge-id> --tier none
```

The tiers are `none`, `small` (BGE small, 384 dimensions, 25 MB), `medium`
(BGE base, 768 dimensions, 69 MB), and `large` (BGE large, 1024 dimensions,
208 MB). `--model` can pin the model ID listed for the selected tier. The registry
pins MIT-licensed English BGE v1.5 Q4_K_M model weights by repository revision,
size, and SHA-256. Only a registry model can be selected. The configured model
is downloaded over HTTPS only on first use, verified before publication to
the local cache, and rechecked before use. The worker verifies the exact snapshot it maps, so replacing
or deleting cached weights cannot make it report another model under the pin.
On Linux the snapshot is a sealed anonymous memory file. On macOS the worker
unlinks a private temporary file before copying into it and closes the writer
before loading through the read-only descriptor. Only public model weights
are copied. The snapshot takes roughly the size of the GGUF in addition to
inference working memory.

The worker can report its protocol and supported modes without a model or any
input. `ham-embedding --version` prints one line on stdout and exits 0:

```text
ham-embedding protocol=1 modes=single,--batch-v1,--serve-v1
```

`single` is the default one-shot mode with no mode argument. `--batch-v1`
and `--serve-v1` are the framed batch and resident query modes.

## Which worker the Bridge runs

The Bridge looks for `ham-embedding` in two places, in this order:

1. Next to the running `ham-bridge` executable (the release bundle). This copy
   is replaced with every Bridge update.
2. The profile's `embedding/` directory (a worker built with
   `scripts/build-bridge-embedding.sh`). It is used when no usable bundled
   worker exists.

The Bridge runs `--version` once for each binary (path plus file identity) and
uses only the modes that answer lists: one-shot needs `single`, vector
backfill needs `--batch-v1`, and warm queries need `--serve-v1`. A candidate
must report protocol 1 with `single` and `--batch-v1` to be chosen. A worker
built before the handshake existed does not answer and is not used; rebuild
it or update the Bridge. Recall hints never start this check.

When the chosen binary is replaced or removed (a Bridge update), the warm
query worker is stopped by the next recall refresh, and the next query starts
the new binary. A binary that reports a different `--version` line also
replaces the warm worker.

## Status for the UI

`GET /api/v1/bridges/{id}/fleet/embedding` (and `PUT`) returns the legacy `status` word plus:

| Field | Meaning |
|---|---|
| `state` | `off`, `downloading`, `building`, `ready`, `unsupported` or `error` |
| `last_error` | Why the state is `unsupported` or `error`; fixed text only |
| `download_bytes`, `download_total` | Model download progress in bytes |
| `vectors_built`, `vectors_total` | Indexed documents with vectors for the current model, and all indexed documents |
| `worker`, `worker_version` | `bundle` or `profile`, and the worker's `--version` line |

`downloading` also covers a model queued for its first download. `building`
covers a locked vault or an Idle-only bridge that is busy; `status` keeps that
detail. Windows and Android/Termux report `unsupported` with a reason.

## Linux runtime

Install the optional CPU-only worker once on the Linux Bridge host, as the user
running the Bridge. It requires Git, CMake, a C/C++ compiler, OpenSSL development headers, and network access
during installation. Use the profile directory containing `local-tokens.jsonl`.

```sh
./scripts/build-bridge-embedding.sh /absolute/profile/state/directory/embedding
```

The worker build defaults to the Linux host's native CPU instructions (including
SIMD when supported). Build on the host where it will run. Set
`HEIMDALL_EMBEDDING_NATIVE=OFF` to build a portable baseline worker instead.
Rebuild an existing worker to enable bounded document batches and resident query
inference. An older worker can still embed queries in one-shot mode.

To measure throughput with the verified public GGUFs in the worker directory:

```sh
python3 tools/bridge_embedding/benchmark.py /path/to/embedding
```

The profile state directory is `<bridge data_dir>/bridge/<profile namespace>`.
The helper and its public model cache are in its `embedding/` subdirectory.
This keeps separate Bridge profiles independently configurable and leaves
the existing static Linux Bridge build unchanged. The worker has no network API.
The macOS worker path is **macOS unverified**: its source compiles for arm64
and x86_64 macOS 13 targets, but it has not been built, run or checked for
vector parity on a Mac. The macOS Bridge uses the same worker resolution and a
Unix socket query channel; its Odin code type-checks for `darwin_arm64` but has
not run on a Mac. Windows, Android/Termux and
profiles without a usable worker use lexical search. Model weights are
not shipped in Bridge release bundles.

To check a candidate worker against an existing Linux build with the pinned
BGE-small GGUF, run the offline smoke and stream the 20 synthetic reference
vectors through a pipe:

```sh
python3 tools/bridge_embedding/smoke.py "$candidate" "$model" 384
set -o pipefail
python3 tools/bridge_embedding/benchmark_query.py "$linux_reference" "$model" --emit-reference |
  python3 tools/bridge_embedding/benchmark_query.py "$candidate" "$model" --compare-reference
```

Idle-only uses the Bridge's active or starting agent check. While busy, embeddings
are skipped and retrieval can use lexical results. A missing or unavailable
model, locked vault, or a document over the worker's input limit also falls back.
Input is capped at 4096 bytes and 512 tokens per input.
Public model preparation happens in the background and concurrent queries
fall back to lexical ranking during initial setup or inference failure. A load
failure has a one-minute retry cooldown.

The local `bridge_embed_plaintext` interface takes only already-decrypted text.
It returns a normalized vector into caller-owned memory and supplies the weight
digest to identify the model. The helper receives text and returns vectors over
unnamed local IPC, never in process arguments or files. It disables core dumps
before reading text. Document batches and fallback queries use one-shot
processes. Recall queries normally reuse one worker per Bridge process
and its verified, sealed model snapshot. Warm queries check file and executable
identity but reuse the verified snapshot without hashing the entire file again.
Cold starts and one-shot inference still validate the pinned digest.

The resident worker creates and frees an inference context for each query. The
Bridge and helper wipe their own query and reply buffers, and the helper wipes
its token buffer. The close-on-exec socket endpoints are not inherited by
unrelated programs. The worker keeps no query history or result cache, but
llama.cpp and its allocator do not guarantee erasure of freed scratch memory,
and the Bridge does not prevent OS swapping. The resident process therefore
has a longer RAM lifetime than a one-shot process.

The worker exits after five minutes without another request, even if the Bridge
is parked and leaves the channel open. The Bridge reaps exited workers on a
refresh tick when available, or before reusing the channel. Changing or
disabling the model stops the worker when the configuration is saved. A replaced
worker executable is detected on the next query. A protocol failure stops the
worker and falls back to the
one-shot path. First-reply failures suppress warm starts for that executable
for ten minutes. Vault lock takes the inference gate, terminates the resident
worker before key purge, invalidates older admissions, and clears the lexical
and vector index. Foreground queries wait for an already-started batch rather
than dropping the semantic arm. Background inference yields between batches
when a query is queued. An incremental backfill uses only the surviving vectors
for the current model and document revisions, while an initial or new-model
backfill still warms before serving semantic results.

To compare worker latency and vectors using 20 synthetic queries and the pinned
BGE-small GGUF, run the following command. This excludes Bridge-side model
checks and retrieval.

```sh
python3 tools/bridge_embedding/benchmark_query.py /path/to/ham-embedding /path/to/bge-small.gguf
```

To check idle exit without waiting five minutes, build the opt-in
`ham-embedding-idle-test` CMake target, then pass that binary and
`--expect-idle-exit-within 3` to the same script. The test keeps the socket
open after a successful reply and waits for the worker to exit on its own.

Document vectors can be reused when the Bridge rebuilds the index after a
restart or unlock. The Bridge saves only authenticated vault ciphertext in the
same local vault scope as the enrolled Bridge identity. An epoch-keyed digest of
the model fingerprint and exact inference input indexes each entry, so neither
document text nor unsealed vectors are written to disk. Warm batches can load
without starting the worker. Corrupt or missing entries are ordinary cache misses.

Lock and shutdown wipe the live index but preserve the sealed cache. Changing or
disabling the model invalidates the previous cache, while vault reset, retirement,
and prune remove it with the Bridge vault state. Queries are not cached. See
[Bridge-local recall](recall.md).


For request profiling, start a benchmark Bridge with `HAM_RECALL_TIMING=1`.
Each authenticated local agent recall or search logs one `recall_timing` line
with integer microseconds and a fixed operation label. No request IDs, query
text, audience metadata or results are included. `total_us` covers JSONL
request handling through response generation. Use CLI wall time separately
to include process startup and socket I/O. Zero stage values indicate a stage
that was skipped or took less than a microsecond.
