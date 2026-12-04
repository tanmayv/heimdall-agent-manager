#!/usr/bin/env python3
"""Measure the real pinned worker on invented short recall documents."""
import argparse
import hashlib
from pathlib import Path
import re
import struct
import subprocess
import time

p = argparse.ArgumentParser(description=__doc__)
p.add_argument("model_dir", type=Path)
p.add_argument("--tiers", nargs="+", choices=("small", "medium", "large"),
               default=("small", "medium", "large"))
p.add_argument("--short-items", type=int, default=10000)
p.add_argument("--other-items", type=int, default=1024)
args = p.parse_args()
if min(args.short_items, args.other_items) < 1:
    p.error("item counts must be positive")

root = Path(__file__).resolve().parents[2]
registry = root / "src/contracts/bridge_embedding.odin"
limits = (root / "src/bridge/recall_vectors.odin").read_text()
batch_rows = int(re.search(r"RECALL_BATCH_ROWS :: (\d+)", limits)[1])
large_rows = int(re.search(r"RECALL_LARGE_BATCH_ROWS :: (\d+)", limits)[1])
models = re.findall(r'\{"(small|medium|large)",[^\n]+?"([a-f\d]{64})", (\d+), (\d+),', registry.read_text())
assert len(models) == 3
for tier in args.tiers:
    _, sha, dims, size = next(row for row in models if row[0] == tier)
    dims, size = int(dims), int(size)
    weights = args.model_dir / (sha + ".gguf")
    with weights.open("rb") as file:
        assert hashlib.file_digest(file, "sha256").hexdigest() == sha
    assert weights.stat().st_size == size
    cmd = [args.model_dir / "ham-embedding", weights, str(dims), sha, str(size), "--batch-v1"]
    count = args.short_items if tier == "small" else args.other_items
    output_stride = 1 + 4 * dims
    start = time.monotonic()
    rows_per_batch = large_rows if tier == "large" else batch_rows
    for base in range(0, count, rows_per_batch):
        rows = [f"Task {i}: check deployment and record the result.".encode()
                for i in range(base, min(base + rows_per_batch, count))]
        packet = b"".join(struct.pack("<H", len(row)) + row for row in rows)
        assert len(packet) <= 4096
        result = subprocess.run(cmd, input=packet, stdout=subprocess.PIPE, check=True, timeout=8)
        assert len(result.stdout) == len(rows) * output_stride
        assert all(status == 1 for status in result.stdout[::output_stride])
    elapsed = time.monotonic() - start
    print(f"{tier}: {count} items in {elapsed:.2f}s ({count / elapsed:.1f} items/s)", flush=True)
    if tier == "small" and count == 10000:
        assert elapsed <= 600, "small tier exceeded the ten-minute limit"
