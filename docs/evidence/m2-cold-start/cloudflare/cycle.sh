#!/usr/bin/env bash
# Time start → container up (start response) → first container call back to the Worker (state GET), on standard-1.
set -u
O=https://heimdall-rb-m2.<subdomain>.workers.dev; OWN=${OWN:-m2probe}; K=$(cat ~/m2cf-secrets/hub.key); TAIL=~/m2cf-run/tail.jsonl
ms() { python3 -c 'import time;print(int(time.time()*1000))'; }
call() { curl -s -m 120 -X "$1" -H "authorization: Bearer $K" "$O/v1/u/$OWN/$2"; }
for i in $(seq 1 ${N:-3}); do
  for _ in $(seq 1 60); do s=$(call GET status); echo "$s" | grep -q '"state":"stopped"' && break; sleep 2; done
  sleep ${GAP:-20}
  t0=$(ms); r=$(call POST start); t1=$(ms)
  cb=""; for _ in $(seq 1 120); do
    cb=$(python3 -I - "$TAIL" "$t0" <<'PY'
import json,sys
t0=int(sys.argv[2])
d=open(sys.argv[1]).read(); dec=json.JSONDecoder(); i=0
while True:
  j=d.find("{",i)
  if j<0: break
  try: e,i=dec.raw_decode(d,j)
  except Exception: i=j+1; continue
  if not isinstance(e,dict): continue
  u=((e.get("event") or {}).get("request") or {}).get("url","")
  ts=e.get("eventTimestamp",0)
  if "/v1/c/" in u and "/state" in u and ts>=t0: print(ts); break
PY
); [ -n "$cb" ] && break; sleep 1; done
  echo "cycle=$i start_resp_ms=$((t1-t0)) first_state_call_ms=$([ -n "$cb" ] && echo $((cb-t0)) || echo none) resp=$r"
  sleep 5; call POST stop >/dev/null
done
