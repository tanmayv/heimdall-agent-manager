#!/usr/bin/env bash
# RC1: one stop + start under the cloud limits (--cpus 0.5 --memory 4g); samples the
# bridge's CPU time and RSS (podman exec on /proc/3) every 2 s, 15 samples (~30 s).
# Needs .run/local-run-limited.sh: local-run.sh with --cpus 0.5 --memory 4g added to pm run (README, Reproduce).
set -uo pipefail
here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
export C35_IMAGE=localhost/heimdall-remote-bridge:rc1
bash "$here/local-run-limited.sh" stop >/dev/null 2>&1
t0=$(date +%s)
hello=$(bash "$here/local-run-limited.sh" start 2>/dev/null | tail -1)
echo "hello_ms=$hello"
for i in $(seq 1 15); do
  line=$(podman exec c35-bridge sh -c 'cat /proc/3/stat | cut -d" " -f14,15; grep VmRSS /proc/3/status')
  echo "t=$(( $(date +%s) - t0 ))s $line" | tr '\n' ' '; echo
  sleep 2
done
