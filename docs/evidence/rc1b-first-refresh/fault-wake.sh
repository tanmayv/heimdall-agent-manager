#!/usr/bin/env bash
# RC1b: wake with the bridge feeds failing (503) for the first W seconds.
# usage: fault-wake.sh <image> <W seconds> [all|later-pages]; prints feed requests,
# index growth and the bridge's first-full-pass log line (relative to the start).
set -uo pipefail
here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
export C35_IMAGE=$1 W=$2 MODE=${3:-all}
: > "$here/fault-proxy.log"; echo 0 > "$here/fault-until"
python3 -c 'import subprocess,sys; p=subprocess.Popen(["python3","-I",sys.argv[1],"18381","18394",sys.argv[2],sys.argv[4]],stdout=open(sys.argv[3],"w"),stderr=subprocess.STDOUT,start_new_session=True); print(p.pid)' \
  "$here/feed-fault-proxy.py" "$here/fault-until" "$here/fault-proxy.log" "$MODE" > "$here/fault-proxy.pid"
sleep 0.5
bash "$here/local-run-fault.sh" stop >/dev/null 2>&1
t0=$(python3 -c 'import time; print(time.time())')
python3 -c "print($t0 + $W)" > "$here/fault-until"
bash "$here/local-run-fault.sh" start > /dev/null 2>&1 &
for i in $(seq 1 90); do
  sleep 0.5
  line=$(podman exec c35-bridge sh -c 'cut -d" " -f14,15 /proc/3/stat; grep VmRSS /proc/3/status' 2>/dev/null | tr '\n' ' ')
  printf 't=%5.1fs %s\n' "$(python3 -c "import time; print(time.time()-$t0)")" "$line"
done
wait
echo "== feed requests (s after start)"
python3 -I -c 'import sys; t0=float(sys.argv[1]); [print(f"{float(l.split()[0])-t0:6.2f}s "+" ".join(l.split()[1:4])) for l in open(sys.argv[2]) if l.strip()]' "$t0" "$here/fault-proxy.log"
echo "== readiness (container log, s after start)"
podman logs -t c35-bridge 2>&1 | grep -E "first full feed pass" | python3 -I -c 'import sys,datetime; t0=float(sys.argv[1]); [print(f"{datetime.datetime.fromisoformat(l.split()[0].replace(\"Z\",\"+00:00\")[:26]+\"+00:00\").timestamp()-t0:6.2f}s "+" ".join(l.split()[1:])) for l in sys.stdin]' "$t0"
kill "$(cat "$here/fault-proxy.pid")" 2>/dev/null
