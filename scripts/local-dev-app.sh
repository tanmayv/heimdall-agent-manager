#!/usr/bin/env bash
# local-dev-app.sh — the foreground process of the "Local dev" Ninjy app
# (.ninjy/apps/local-dev.json): a complete local Heimdall (scripts/local-dev.sh up)
# served on the port the app is given, stopped with the app.
#
#   PORT=<port> scripts/local-dev-app.sh
#
# Runs instance LOCAL_DEV_APP_NAME (default: app) on its own ports, so it never
# collides with a `local-dev.sh up` you run by hand (instance "default"). The UI is
# served on $PORT through scripts/lib/app-relay.mjs (Vite HMR included). On SIGTERM
# or SIGINT the stack is stopped (`local-dev.sh down`); its state is kept, so the
# next start keeps the paired browser and the enrolled bridge.
#
# Sign-in and pairing through the app's URL need that URL's origin as the hub's
# public origin. Record it once (it is reused on every later start):
#   scripts/local-dev.sh up --name app --public-origin https://<label>-app.<domain> \
#     --hub-port 28081 --proxy-port 28080 --ui-port 25173 --oidc-port 28090 \
#     --bridge-port 49527 --endpoint-port 49528
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
NAME="${LOCAL_DEV_APP_NAME:-app}"
: "${PORT:?PORT is required (the Ninjy app gives it to the process)}"

# shellcheck source=local-runtime/lib.sh
source "$ROOT/scripts/local-runtime/lib.sh"
HUB_ENV="$(lr_instance_dir hub "$NAME")/instance.env"

stop() {
  trap - TERM INT EXIT
  [ -n "${relay:-}" ] && kill "$relay" 2>/dev/null || true
  "$ROOT/scripts/local-dev.sh" down --name "$NAME" || true
}
trap stop TERM INT EXIT

"$ROOT/scripts/local-dev.sh" up --name "$NAME" \
  --hub-port 28081 --proxy-port 28080 --ui-port 25173 --oidc-port 28090 \
  --bridge-port 49527 --endpoint-port 49528

ui_url="$(lr_env_get "$HUB_ENV" UI_URL)"
public_origin="$(lr_env_get "$HUB_ENV" PUBLIC_ORIGIN)"
[ -n "$public_origin" ] || echo "[local-dev-app] WARN: no public origin recorded for hub '$NAME'; sign-in through the app URL needs it (see this script's header)"
node "$ROOT/scripts/lib/app-relay.mjs" --port "$PORT" --target "$ui_url" ${public_origin:+--public-origin "$public_origin"} &
relay=$!
wait "$relay"
