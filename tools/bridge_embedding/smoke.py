#!/usr/bin/env python3
"""Offline smoke for a built worker and an already downloaded model."""
import hashlib
import math
import os
import socket
import struct
import subprocess
import sys
import tempfile

worker, model, dimensions = sys.argv[1:]
size = int(dimensions)
with open(model, "rb") as f:
    digest = hashlib.file_digest(f, "sha256").hexdigest()
length = str(os.path.getsize(model))
command = [worker, model, dimensions, digest, length]

version = subprocess.run([worker, "--version"], input=b"", capture_output=True,
                         timeout=8, check=True)
assert version.stdout == b"ham-embedding protocol=1 modes=single,--batch-v1,--serve-v1\n"
assert not version.stderr

# Refuse a wrong pin before entering any protocol mode. A fresh private temp
# directory also catches a leaked named Darwin snapshot on startup failures.
with tempfile.TemporaryDirectory() as temp:
    for mode in ([], ["--batch-v1"], ["--serve-v1"]):
        rejected = subprocess.run(
            [worker, model, dimensions, "0" * 64, length, *mode],
            input=b"", capture_output=True, timeout=8, env={**os.environ, "TMPDIR": temp},
        )
        assert rejected.returncode == 3 and not rejected.stdout and not rejected.stderr
        assert not os.listdir(temp)


def embed(text):
    with tempfile.TemporaryDirectory() as temp:
        out = subprocess.run(
            command, input=text, capture_output=True, check=True, timeout=8,
            env={**os.environ, "TMPDIR": temp},
        )
        assert not os.listdir(temp)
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


# The batch arm must preserve row identity and semantic direction even with
# a rejected item between two distinct prompts.
prompts = [b"How do I reset my password?", b"x " * 600, b"Tomatoes grow in warm, sunny weather"]
packet = b"".join(struct.pack("<H", len(text)) + text for text in prompts)
batch = subprocess.run([*command, "--batch-v1"],
                       input=packet, capture_output=True, check=True, timeout=8)
stride = 1 + size * 4
assert not batch.stderr and len(batch.stdout) == 3 * stride
assert batch.stdout[::stride] == bytes([1, 0, 1])
assert batch.stdout[stride+1:2*stride] == bytes(size*4)
for i in (0, 2):
    vector = struct.unpack_from(f"={size}f", batch.stdout, i * stride + 1)
    assert math.isclose(sum(x*x for x in vector), 1, abs_tol=1e-5)
    assert dot(vector, embed(prompts[i])) >= 0.995

# A non-embeddable request must not poison the next frame in a warm session.
queries = [prompts[0], b"vault:synthetic-ciphertext", prompts[2]]
frames = b"".join(struct.pack("<H", len(text)) + text for text in queries)
parent, child = socket.socketpair()
with tempfile.TemporaryDirectory() as temp, parent, child, subprocess.Popen(
    [*command, "--serve-v1"], stdin=child, stdout=child, stderr=subprocess.PIPE,
    env={**os.environ, "TMPDIR": temp},
) as serve:
    child.close()
    parent.settimeout(8)
    try:
        parent.sendall(frames)
        output = bytearray()
        while len(output) < 3 * stride:
            chunk = parent.recv(3 * stride - len(output))
            assert chunk, "worker closed mid-frame"
            output.extend(chunk)
        # Verify there is no named snapshot while the verified model is live.
        assert serve.poll() is None and not os.listdir(temp)
        parent.sendall(b"\0\0")
        assert serve.wait(timeout=8) == 0 and not serve.stderr.read()
        assert not parent.recv(1)
    finally:
        if serve.poll() is None:
            serve.kill()
assert output[::stride] == bytes([1, 0, 1])
assert output[stride + 1:2 * stride] == bytes(size * 4)
for i in (0, 2):
    vector = struct.unpack_from(f"={size}f", output, i * stride + 1)
    assert max(abs(a - b) for a, b in zip(vector, embed(queries[i]))) <= 1e-6
