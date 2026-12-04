#!/usr/bin/env python3
"""Generate int8 vectors for the public synthetic evaluation from the pinned small worker."""
import argparse
import base64
import json
from pathlib import Path
import re
import struct
import subprocess

p = argparse.ArgumentParser(description=__doc__)
p.add_argument("model_dir", type=Path)
args = p.parse_args()
root = Path(__file__).resolve().parents[2]
registry = (root / "src/contracts/bridge_embedding.odin").read_text()
sha, dims, size = re.search(r'\{"small",[^\n]+?"([a-f\d]{64})", (\d+), (\d+),', registry).groups()
fixture_path = root / "src/lib/recall_eval/testdata/synthetic.json"
fixture = json.loads(fixture_path.read_text())
worker = args.model_dir / "ham-embedding"
weights = args.model_dir / (sha + ".gguf")
command = [worker, weights, dims, sha, size, "--batch-v1"]
dims = int(dims)

def batch(rows):
    packet = b"".join(struct.pack("<H", len(r)) + r for r in rows)
    result = subprocess.run(command, input=packet, stdout=subprocess.PIPE, check=True, timeout=8).stdout
    stride = 1 + 4 * dims
    assert len(result) == len(rows) * stride
    for i in range(0, len(result), stride):
        assert result[i] == 1
        vector = struct.unpack_from(f"={dims}f", result, i + 1)
        # Fixed symmetric quantization. Preserve direction for cosine.
        scale = 127 / max(map(abs, vector))
        yield base64.b64encode(struct.pack(f"{dims}b", *(round(c * scale) for c in vector))).decode()

def embed(rows):
    out = {}
    current, ids, used = [], [], 0
    for ident, text in rows:
        encoded = text.encode()
        if len(current) == 64 or used + len(encoded) + 2 > 4096:
            out.update(zip(ids, batch(current), strict=True))
            current, ids, used = [], [], 0
        current.append(encoded)
        ids.append(ident)
        used += len(encoded) + 2
    if current:
        out.update(zip(ids, batch(current), strict=True))
    return out

def document(row):
    title, body = row["title"], row["body"]
    # Mirror recall_batch_text, preserving UTF-8 and the byte cap.
    title = title.encode()[:480].decode(errors="ignore")
    budget = 480 - len(title.encode()) - bool(title)
    if body and budget >= 0:
        return title + (" " if title else "") + body.encode()[:budget].decode(errors="ignore")
    return title

prompt = "Represent this sentence for searching relevant passages: "
output = {"fingerprint": sha, "dims": dims,
          "docs": embed((d["id"], document(d)) for d in fixture["docs"]),
          "questions": embed((q["id"], prompt + q["query"]) for q in fixture["questions"])}
print(json.dumps(output, indent=2))
