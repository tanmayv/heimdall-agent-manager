# Worker-clock phases from a `wrangler tail --format json` capture: each hub start request
# to the container's first call back (its state GET), and to the container's exit event.
import json,sys
d=open(sys.argv[1]).read(); dec=json.JSONDecoder(); i=0; ev=[]
while True:
  j=d.find("{",i)
  if j<0: break
  try: e,i=dec.raw_decode(d,j)
  except Exception: i=j+1; continue
  if isinstance(e,dict) and "eventTimestamp" in e: ev.append(e)
ev.sort(key=lambda e:e["eventTimestamp"])
start=None; n=0
for e in ev:
  r=(e.get("event") or {}).get("request") or {}; u=r.get("url",""); ts=e["eventTimestamp"]
  if r.get("method")=="POST" and u.endswith("/start"): start=ts
  elif start and r.get("method")=="GET" and "/state" in u:
    n+=1; print(f"wake={n} worker_start_to_container_state_get_ms={ts-start} state_status={(e['event'].get('response') or {}).get('status')}"); start=None
