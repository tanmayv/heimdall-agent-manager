#!/bin/sh
# in-box forwarder: 127.0.0.1:8080 -> /run/heimdall/model.sock (the only route out)
node -e 'const n=require("net");n.createServer(c=>{const u=n.connect("/run/heimdall/model.sock");c.pipe(u);u.pipe(c);u.on("error",()=>c.destroy());c.on("error",()=>u.destroy())}).listen(8080,"127.0.0.1")' &
sleep 0.5
# non-secret seed (S1 check 4): onboarding done, theme, trust for the run dir
printf '{"hasCompletedOnboarding":true,"theme":"dark","bypassPermissionsModeAccepted":true,"projects":{"%s":{"hasTrustDialogAccepted":true}}}' "$PWD" > "$HOME/.claude.json"
exec "$@"
