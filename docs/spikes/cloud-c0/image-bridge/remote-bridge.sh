#!/bin/bash
# C0 remote-bridge entrypoint (spike).
# Env from the DO: SPIKE_ID SPIKE_TOKEN BEAT_URL HUB_URL [BEAT_S]
# 1. restore /home/box/rb from the Worker (/state), else enroll headlessly and report
#    the pairing code through /beat; 2. run ham-bridge; 3. on SIGTERM stop the bridge,
#    snapshot state back to /state, exit 0.
set -u
T0=$(date +%s%3N)
RB=/home/box/rb; mkdir -p "$RB"/{data,agent-runs,endpoint,cred,keystore}; chmod 700 "$RB"/cred "$RB"/keystore
export HEIMDALL_KEYSTORE_DIR="$RB/keystore"
H=(-H "x-spike-token: $SPIKE_TOKEN")
beat() { curl -s -m 5 -X POST "${H[@]}" -H 'content-type: application/json' -d "$1" "$BEAT_URL/beat/$SPIKE_ID" >/dev/null; }
ms() { echo $(( $(date +%s%3N) - T0 )); }
# Option B (REQ-CLD-9): provider login state (~/.claude, ~/.claude.json) rides in the encrypted snapshot.
snapshot() { tar czf /tmp/rb.tgz -C /home/box rb .local/share/heimdall .config/heimdall .claude .claude.json 2>/dev/null; curl -s -m 20 -X PUT "${H[@]}" --data-binary @/tmp/rb.tgz "$BEAT_URL/state/$SPIKE_ID" >/dev/null && beat "{\"ev\":\"state_saved\",\"bytes\":$(stat -c %s /tmp/rb.tgz),\"ms\":$(ms)}"; }
BR=0
on_term() { beat "{\"ev\":\"sigterm\",\"ms\":$(ms)}"; [ "$BR" != 0 ] && kill -TERM "$BR" 2>/dev/null && wait "$BR"; snapshot; exit 0; }
trap on_term TERM INT
beat "{\"ev\":\"boot\",\"img\":\"${IMG_REV:-0}\",\"ms\":$(ms),\"keyctl\":\"$(keyctl show @u >/dev/null 2>&1 && echo ok || echo blocked)\"}"
if curl -sf -m 20 "${H[@]}" -o /tmp/rb.tgz "$BEAT_URL/state/$SPIKE_ID"; then
  tar xzf /tmp/rb.tgz -C /home/box && beat "{\"ev\":\"state_restored\",\"ms\":$(ms)}"
fi
# Option A (REQ-CLD-9): long-lived provider token fetched at boot, exported for agents; never written to disk.
if PT=$(curl -sf -m 10 "${H[@]}" "$BEAT_URL/ptok/$SPIKE_ID"); then export CLAUDE_CODE_OAUTH_TOKEN="$PT"; beat "{\"ev\":\"provider_token\",\"present\":true,\"ms\":$(ms)}"; fi
unset PT
# Provider home bootstrap (finding: a fresh Claude Code home stops on first-run screens):
# mark onboarding done and trust the agent run directory, as scripts/local-runtime/provider-home.mjs does.
# Merge (not just create): a restored ~/.claude.json written by an earlier first run lacks these keys.
node -e 'const f="/home/box/.claude.json",fs=require("fs");let j={};try{j=JSON.parse(fs.readFileSync(f,"utf8"))}catch{};Object.assign(j,{hasCompletedOnboarding:true,lastOnboardingVersion:"2.1.353",bypassPermissionsModeAccepted:true});j.projects=j.projects||{};for(const p of ["/home/box","/home/box/rb/agent-runs"])j.projects[p]={...(j.projects[p]||{}),hasTrustDialogAccepted:true};fs.writeFileSync(f,JSON.stringify(j))'
CFG="$RB/config.toml"; TOKEN="$RB/cred/bridge-token"; PORT=47300; EP=47301
if [ ! -s "$CFG" ]; then
  node /opt/remote/bridge-config.mjs --template /opt/remote/config.toml --out "$CFG" --dir "$RB" --hub-url "$HUB_URL" --port $PORT --name "remote-$SPIKE_ID"
fi
if ! [ -s "$TOKEN" ] || ! [ -s "$TOKEN.refresh" ]; then
  mkdir -p /tmp/shims; for s in systemctl sv launchctl; do printf '#!/bin/sh\nexit 0\n' > /tmp/shims/$s; chmod +x /tmp/shims/$s; done
  PATH=/tmp/shims:$PATH ham-bridge enroll --hub "$HUB_URL" --headless --config "$CFG" --bridge-token-file "$TOKEN" > /tmp/enroll.log 2>&1 &
  EPID=$!
  for i in $(seq 1 120); do
    CODE_LINE=$(grep -aoE '^[[:space:]]+[A-Z2-7]{4}-[A-Z2-7]{4}-[A-Z2-7]{4}-[A-Z2-7]{2}[[:space:]]*$' /tmp/enroll.log | tail -1 | tr -d '[:space:]' || true)
    [ -n "$CODE_LINE" ] && break; sleep 0.5
  done
  beat "$(node -e 'console.log(JSON.stringify({ev:"enroll_prompt",line:process.argv[1],log:require("fs").readFileSync("/tmp/enroll.log","utf8").slice(-1500)}))' "$CODE_LINE")"
  wait $EPID; RC=$?
  beat "$(node -e 'console.log(JSON.stringify({ev:"enroll_done",rc:+process.argv[1],log:require("fs").readFileSync("/tmp/enroll.log","utf8").slice(-1500)}))' "$RC")"
  [ "$RC" = 0 ] && snapshot
fi
HEIMDALL_HAM_CTL_BIN=/opt/heimdall/bin/ham-ctl HEIMDALL_BRIDGE_PTY_HOST=1 HEIMDALL_HAM_PTY_HOST_BIN=/opt/heimdall/bin/ham-pty-host \
  ham-bridge --config "$CFG" --bind-host 127.0.0.1 --port $PORT --hub "$HUB_URL" --bridge-token-file "$TOKEN" \
  --local-endpoint-port $EP --local-run-dir "$RB/endpoint" > /tmp/bridge.log 2>&1 &
BR=$!
READY=0
while kill -0 "$BR" 2>/dev/null; do
  if [ "$READY" = 0 ] && grep -q 'bridge hub runtime ready' /tmp/bridge.log; then READY=1
    # Subscription self-test (Option A token): one tiny headless prompt; reports only the reply/error text.
    ( cd /tmp && OUT=$(timeout 90 claude -p "Reply with exactly: ok" --model claude-sonnet-5-5 2>&1 | tail -5); beat "$(node -e 'console.log(JSON.stringify({ev:"claude_selftest",out:process.argv[1].slice(-600)}))' "$OUT")" ) &
    beat "$(node -e 'const l=require("fs").readFileSync("/tmp/bridge.log","utf8").split("\n").filter(x=>/vault|locked|keyring|unlock/i.test(x)).slice(-8);console.log(JSON.stringify({ev:"bridge_ready",ms:+process.argv[1],vault:l}))' "$(ms)")"; fi
  # Report vault lines once more 60 s after ready (late unlock or lock state)
  if [ "$READY" = 1 ] && [ -z "${LATE:-}" ] && [ $(( $(date +%s%3N) - T0 )) -gt 60000 ]; then LATE=1; beat "$(node -e 'const l=require("fs").readFileSync("/tmp/bridge.log","utf8").split("\n").filter(x=>/vault|locked|keyring|unlock/i.test(x)).slice(-8);console.log(JSON.stringify({ev:"vault_late",vault:l}))')"; fi
  MEM=$(awk '/MemAvailable/ {print $2}' /proc/meminfo)
  RSS=$(ps -eo rss= | awk '{s+=$1} END {print s}')
  beat "{\"ev\":\"tick\",\"ms\":$(ms),\"mem_avail_kb\":$MEM,\"rss_total_kb\":$RSS,\"ready\":$READY}"
  # Diagnostics for the spike: agent processes and the bridge log tail (no secrets are logged there).
  if [ "$READY" = 1 ]; then
    beat "$(node -e 'const cp=require("child_process");const ps=cp.execSync("ps -eo pid,etime,rss,args --sort=-rss | head -12").toString();const log=require("fs").readFileSync("/tmp/bridge.log","utf8").split("\n").filter(l=>!/token|secret|key=/i.test(l)).slice(-25).join("\n");console.log(JSON.stringify({ev:"diag",ps,log}))')"
  fi
  sleep "${BEAT_S:-10}" & wait $!
done
beat "$(node -e 'console.log(JSON.stringify({ev:"bridge_exited",log:require("fs").readFileSync("/tmp/bridge.log","utf8").slice(-2000)}))')"
snapshot
