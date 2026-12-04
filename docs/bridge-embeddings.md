# Bridge-local embedding model

Each Bridge starts with embeddings off. Home → Fleet → expand a Bridge → Local
search embeddings shows the selection, current state, and idle-only control.
The selection is separate from Fleet Apply for agent runtimes. The Bridge must
be online to read or save it.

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
The sealed snapshot is temporary and uses memory roughly equal to the GGUF
size in addition to inference working memory.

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
Rebuild an existing worker to enable the bounded batch protocol. In the meantime
lexical retrieval still works.

To measure throughput with the verified public GGUFs in the worker directory:

```sh
python3 tools/bridge_embedding/benchmark.py /path/to/embedding
```

The profile state directory is `<bridge data_dir>/bridge/<profile namespace>`.
The helper and its public model cache are in its `embedding/` subdirectory.
This keeps separate Bridge profiles independently configurable and leaves
the existing static Linux Bridge build unchanged. The worker has no network API.
macOS, Windows and Android/Termux retain their existing builds and use lexical
search with no supported worker. Linux profiles without the worker behave the
same way. Model weights are not shipped in Bridge release bundles.

Idle-only uses the Bridge's active or starting agent check. While busy, embeddings
are skipped and retrieval can use lexical results. A missing or unavailable
model, locked vault, or a document over the worker's input limit also falls back.
Input is capped at 4096 bytes per pipe request and 512 tokens per document.
Public model preparation happens in the background and concurrent queries
fall back to lexical ranking during setup or inference contention. A load
failure has a one-minute retry cooldown.

The local `bridge_embed_plaintext` interface takes only already-decrypted text.
It returns a normalized vector into caller-owned memory and supplies the weight
digest to identify the model. The helper receives text and returns vectors on
anonymous pipes, never in process arguments or files. It disables core dumps
before reading text and exits after a single query or bounded document batch.
Vault lock excludes in-flight inference before key purge, invalidates requests
admitted before the lock and clears the lexical and vector index. The live retrieval vectors are in RAM.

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
