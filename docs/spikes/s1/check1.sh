#!/bin/bash
# Check 1 + 4 on host: claude with only a placeholder token, empty HOME, base URL -> injecting proxy.
rm -f /tmp/s1/model_proxy.log
REAL_CRED=$(security find-generic-password -s "Claude Code-credentials" -w 2>/dev/null | python3 -I -c 'import json,sys; print(json.load(sys.stdin)["claudeAiOauth"]["accessToken"])') \
  INJECT_MODE=oauth python3 -I /tmp/s1/scripts/model_proxy.py 18080 & P=$!
sleep 1
H=$(mktemp -d /tmp/s1home.XXXX)
s=$(python3 -c 'import time;print(time.time())')
out=$(cd /tmp && env -i PATH=$PATH HOME=$H TERM=dumb ANTHROPIC_BASE_URL=http://127.0.0.1:18080 CLAUDE_CODE_OAUTH_TOKEN=sk-ant-oat01-PLACEHOLDER-not-a-secret timeout 120 claude -p "Reply with exactly: SANDBOX_OK" --model haiku 2>&1 | tail -3)
e=$(python3 -c 'import time;print(time.time())')
echo "claude output: $out"
echo "elapsed_ms: $(python3 -c "print(int(($e-$s)*1000))")"
echo "files written in empty HOME:"; (cd $H && find . -maxdepth 3 | head -20)
echo "proxy log:"; cat /tmp/s1/model_proxy.log | head -8
kill $P; rm -rf $H
