#!/usr/bin/env bash
# Exercise dispatch CPUID and run each worker itself under the selected CPU.
# QEMU user-mode execve can hand off to the native kernel, so tracing the
# launcher alone is not an emulated instruction-set test of the worker.
set -euo pipefail
qemu="${1:?pass qemu-x86_64}"
bin="$(cd -- "${2:?pass the extracted bundle bin dir}" && pwd -P)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

check_cpu() {
  local cpu="$1" variant="$2" worker="$bin/ham-embedding-$2"
  if ! "$qemu" -cpu "$cpu" -strace "$bin/ham-embedding" --version > "$work/version" 2> "$work/trace" ||
      ! grep -F "execve(\"$worker\"," "$work/trace" > /dev/null; then
    cat "$work/trace" >&2
    echo "FAIL: $cpu did not dispatch to $worker" >&2
    exit 1
  fi
  "$qemu" -cpu "$cpu" "$worker" --version > "$work/direct"
  cmp "$work/version" "$work/direct"
  grep -Eq '^ham-embedding protocol=1 ' "$work/direct"
  printf '%s selected %s: ' "$cpu" "$variant"
  cat "$work/direct"
}

check_cpu qemu64,-pni,-cx16,-lahf-lm baseline
check_cpu Haswell,-fma baseline
check_cpu Haswell,-popcnt baseline
check_cpu Haswell avx2
