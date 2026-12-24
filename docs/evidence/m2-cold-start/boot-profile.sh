#!/usr/bin/env bash
# M2: one stop + start; prints the container's timestamped log relative to `podman run`.
set -uo pipefail
here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
export C35_IMAGE=${C35_IMAGE:-localhost/heimdall-remote-bridge:m2}
bash "$here/local-run-m2.sh" stop >/dev/null 2>&1
hello=$(bash "$here/local-run-m2.sh" start 2>/dev/null | tail -1)
t0=$(podman inspect -f '{{.State.StartedAt}}' c35-bridge)
created=$(podman inspect -f '{{.Created}}' c35-bridge)
echo "hello_ms_from_run=$hello created=$created started=$t0"
podman logs -t c35-bridge 2>&1 | python3 -I -c '
import sys,re,datetime
def p(s):
  s=s.strip().split(" ")[0:2]; s=" ".join(s)
  m=re.match(r"(\d{4}-\d\d-\d\d)[T ](\d\d:\d\d:\d\d)(\.\d+)?", s)
  frac=(m.group(3) or ".0")[:7]
  return datetime.datetime.strptime(m.group(1)+" "+m.group(2)+frac, "%Y-%m-%d %H:%M:%S.%f")
t0=p(sys.argv[1]); 
for line in sys.stdin:
  ts,_,msg=line.partition(" ")
  try: t=p(ts)
  except Exception: print("?", line.rstrip()); continue
  print(f"{(t-t0).total_seconds()*1000:8.0f} ms  {msg.rstrip()[:150]}")
' "$t0"
