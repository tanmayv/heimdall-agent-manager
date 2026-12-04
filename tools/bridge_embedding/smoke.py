#!/usr/bin/env python3
"""Offline smoke for a built worker and an already downloaded model."""
import hashlib
import math
import os
import struct
import subprocess
import sys

worker, model, dimensions = sys.argv[1:]
size = int(dimensions)
with open(model, "rb") as f:
    digest = hashlib.file_digest(f, "sha256").hexdigest()
length = str(os.path.getsize(model))

# A valid, readable GGUF must still refuse inference under the wrong pin.
rejected = subprocess.run(
    [worker, model, dimensions, "0" * 64, length],
    input=b"synthetic prompt", capture_output=True, timeout=8,
)
assert rejected.returncode == 3 and not rejected.stdout


def embed(text):
    out = subprocess.run(
        [worker, model, dimensions, digest, length], input=text, capture_output=True, check=True,
        timeout=8,
    )
    assert not out.stderr
    vector = struct.unpack(f"={size}f", out.stdout)
    assert all(map(math.isfinite, vector))
    assert math.isclose(sum(x*x for x in vector), 1, abs_tol=1e-5)
    return vector


def dot(a, b):
    return sum(x*y for x, y in zip(a, b))


anchor = embed(b"How do I reset my password?")
related = dot(anchor, embed(b"Resetting a forgotten account password"))
unrelated = dot(anchor, embed(b"Tomatoes grow in warm, sunny weather"))
assert related > unrelated, (related, unrelated)
print(f"{size} normalized dimensions, related {related:.3f}, unrelated {unrelated:.3f}")
