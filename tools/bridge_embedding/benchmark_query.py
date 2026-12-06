#!/usr/bin/env python3
"""Compare one-shot and resident worker latency on 20 synthetic BGE-small queries."""
import argparse
import math
from pathlib import Path
import re
import socket
import statistics
import struct
import subprocess
import sys
import time


def warm_query(channel, text, size):
    channel.sendall(struct.pack("<H", len(text)) + text)
    reply = bytearray()
    while len(reply) < size + 1:
        chunk = channel.recv(size + 1 - len(reply))
        if not chunk:
            raise RuntimeError("warm worker closed mid-reply")
        reply.extend(chunk)
    if reply[0] != 1:
        raise RuntimeError("warm worker rejected synthetic query")
    return reply[1:]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("worker", type=Path)
    parser.add_argument("weights", type=Path)
    parity = parser.add_mutually_exclusive_group()
    parity.add_argument("--emit-reference", action="store_true",
                        help="write only one-shot synthetic float32 vectors to stdout")
    parity.add_argument("--compare-reference", action="store_true",
                        help="compare both modes to a Linux reference on stdin")
    parser.add_argument("--expect-idle-exit-within", type=float, metavar="SECONDS",
                        help="check that a worker exits idle with its channel still open")
    args = parser.parse_args()
    if (args.emit_reference or args.compare_reference) and args.expect_idle_exit_within is not None:
        parser.error("reference options cannot be combined with the idle check")
    if args.expect_idle_exit_within is not None and (
        not math.isfinite(args.expect_idle_exit_within) or args.expect_idle_exit_within <= 0
    ):
        parser.error("idle exit timeout must be positive and finite")
    registry = (Path(__file__).resolve().parents[2] / "src/contracts/bridge_embedding.odin").read_text()
    sha, dims, weights_size = re.search(
        r'\{"small",[^\n]+?"([a-f\d]{64})", (\d+), (\d+),', registry
    ).groups()
    cmd = [str(args.worker.resolve()), str(args.weights.resolve()), dims, sha, weights_size]
    floats = struct.Struct(f"={dims}f")
    queries = [
        f"Find {topic} notes for the {project} project.".encode()
        for topic in ("deployment", "test failures", "design decisions", "release checklist", "access requests")
        for project in ("fictional observatory", "sample railway", "demo greenhouse", "practice archive")
    ]
    if args.emit_reference:
        for query in queries:
            raw = subprocess.run(cmd, input=query, capture_output=True, timeout=8, check=True)
            if raw.stderr or not all(map(math.isfinite, floats.unpack(raw.stdout))):
                raise SystemExit("invalid Linux reference vector")
            sys.stdout.buffer.write(raw.stdout)
        return

    baseline = []
    if args.compare_reference:
        reference = sys.stdin.buffer.read(len(queries) * floats.size + 1)
        if len(reference) != len(queries) * floats.size:
            raise SystemExit("expected exactly 20 Linux reference vectors")
        baseline = list(floats.iter_unpack(reference))
        if not all(math.isfinite(value) for vector in baseline for value in vector):
            raise SystemExit("non-finite Linux reference vector")
    cold_times, warm_times = [], []
    max_diff = 0.0
    max_reference_diff = 0.0
    parent, child = socket.socketpair()
    with parent, child, subprocess.Popen(
        [*cmd, "--serve-v1"], stdin=child, stdout=child, stderr=subprocess.DEVNULL
    ) as worker:
        child.close()
        parent.settimeout(8)
        try:
            start = time.perf_counter()
            warm_query(parent, b"Warmup with a synthetic query.", floats.size)
            first_ms = 1e3 * (time.perf_counter() - start)
            if args.expect_idle_exit_within is not None:
                start = time.perf_counter()
                try:
                    status = worker.wait(timeout=args.expect_idle_exit_within)
                except subprocess.TimeoutExpired:
                    raise SystemExit("warm worker stayed alive with its idle channel open") from None
                if status != 0 or parent.recv(1) != b"":
                    raise SystemExit("idle worker failed to exit cleanly")
                print(f"warm worker exited with its idle channel open after {time.perf_counter() - start:.3f} s")
                return

            for i, query in enumerate(queries):
                start = time.perf_counter()
                cold = subprocess.run(cmd, input=query, stdout=subprocess.PIPE,
                                      stderr=subprocess.DEVNULL, timeout=8, check=True).stdout
                cold_times.append(time.perf_counter() - start)
                start = time.perf_counter()
                warm = warm_query(parent, query, floats.size)
                warm_times.append(time.perf_counter() - start)
                for cold_value, warm_value in zip(floats.unpack(cold), floats.unpack(warm)):
                    if not math.isfinite(cold_value) or not math.isfinite(warm_value):
                        raise RuntimeError("non-finite embedding")
                    max_diff = max(max_diff, abs(cold_value - warm_value))
                if baseline:
                    for actual in (cold, warm):
                        max_reference_diff = max(max_reference_diff, max(
                            abs(a - b) for a, b in zip(floats.unpack(actual), baseline[i])
                        ))

            parent.shutdown(socket.SHUT_WR)
            if worker.wait(timeout=8) != 0:
                raise RuntimeError("warm worker did not exit cleanly")
        finally:
            if worker.poll() is None:
                worker.kill()
    cold_ms = 1e3 * statistics.median(cold_times)
    warm_ms = 1e3 * statistics.median(warm_times)
    print(f"BGE small: {len(queries)} queries, max abs diff {max_diff:.9g}")
    print(f"one-shot p50 {cold_ms:.2f} ms, warm p50 {warm_ms:.2f} ms ({cold_ms / warm_ms:.2f}x)")
    print(f"first serve reply including startup {first_ms:.2f} ms")
    if max_diff > 1e-6:
        raise SystemExit("resident and one-shot embeddings differ")
    if baseline:
        print(f"Linux reference vs both modes: {len(queries)} queries, "
              f"max abs diff {max_reference_diff:.9g}")
        # Different CPU kernels (including Accelerate on macOS) need not be
        # bit-identical. Still require close agreement for every coordinate.
        if max_reference_diff > 0.002:
            raise SystemExit("embeddings differ from the Linux reference by more than 0.002")


if __name__ == "__main__":
    main()
