#!/usr/bin/env bash
# local-dev-app.sh — the foreground process of the "Local dev" Ninjy app
# (.ninjy/apps/local-dev.json): a complete local Heimdall (scripts/local-dev.sh up)
# served on the port the app is given, stopped with the app.
#
#   PORT=<port> LOCAL_DEV_INSTANCE=<name> LOCAL_DEV_PUBLIC_ORIGIN=<app url> scripts/local-dev-app.sh
#
# Each app environment is its own local Heimdall, so prod (on main) and dev (on any
# branch) run side by side. The environment's secrets say which:
#   LOCAL_DEV_INSTANCE       instance name: hub, bridge, binaries and ports of its own
#                            (e.g. app for prod, app-dev for dev)
#   LOCAL_DEV_PUBLIC_ORIGIN  the environment's app URL (https://<label>-app.<domain>):
#                            the browser origin the hub trusts for sign-in and pairing
# Set them per environment: ham-ctl app secret <app> --env prod|dev ...
#
# Ports are chosen on the first start (a free block of six) and recorded with the
# instance. The UI is served on $PORT through scripts/lib/app-relay.mjs (Vite HMR
# included). On SIGTERM or SIGINT the stack is stopped (`local-dev.sh down`); its
# state is kept, so the next start keeps the paired browser and the enrolled bridge.
# The dev user runs on a paid plan (local-dev.sh --plan, default hobbyist).
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
NAME="${LOCAL_DEV_INSTANCE:-${LOCAL_DEV_APP_NAME:-app}}"
ORIGIN="${LOCAL_DEV_PUBLIC_ORIGIN:-}"
: "${PORT:?PORT is required (the Ninjy app gives it to the process)}"

# shellcheck source=local-runtime/lib.sh
source "$ROOT/scripts/local-runtime/lib.sh"
lr_valid_name "$NAME" || lr_die "invalid LOCAL_DEV_INSTANCE '$NAME' (lowercase letters, digits, dashes)"
HUB_ENV="$(lr_instance_dir hub "$NAME")/instance.env"

port_free() { ! (exec 3<>"/dev/tcp/127.0.0.1/$1") 2>/dev/null; }

# first_ports: a block base B whose six ports are free: hub B+81, proxy B+80, oidc B+90,
# UI B+73, bridge B+27, bridge endpoint B+28.
first_ports() {
  local base p ok
  for base in 28000 28200 28400 28600 28800 29000 29200 29400; do
    ok=1
    for p in 81 80 90 73 27 28; do port_free $((base + p)) || { ok=0; break; }; done
    if [ $ok = 1 ]; then
      printf '%s\n' --hub-port $((base + 81)) --proxy-port $((base + 80)) --oidc-port $((base + 90)) \
        --ui-port $((base + 73)) --bridge-port $((base + 27)) --endpoint-port $((base + 28))
      return 0
    fi
  done
  lr_die "no free block of local ports for instance '$NAME'"
}

stop() {
  trap - TERM INT EXIT
  [ -n "${relay:-}" ] && kill "$relay" 2>/dev/null || true
  "$ROOT/scripts/local-dev.sh" down --name "$NAME" || true
}
trap stop TERM INT EXIT

args=(up --name "$NAME")
if [ ! -f "$HUB_ENV" ]; then
  # A new instance: ports and the public origin are recorded on its first start.
  while IFS= read -r line; do args+=("$line"); done < <(first_ports)
  [ -n "$ORIGIN" ] && args+=(--public-origin "$ORIGIN")
fi
"$ROOT/scripts/local-dev.sh" "${args[@]}"

ui_url="$(lr_env_get "$HUB_ENV" UI_URL)"
public_origin="$(lr_env_get "$HUB_ENV" PUBLIC_ORIGIN)"
if [ -n "$ORIGIN" ] && [ "$ORIGIN" != "$public_origin" ]; then
  echo "[local-dev-app] WARN: instance '$NAME' trusts ${public_origin:-no public origin}, not $ORIGIN; sign-in through the app URL needs a new instance name"
fi
node "$ROOT/scripts/lib/app-relay.mjs" --port "$PORT" --target "$ui_url" ${public_origin:+--public-origin "$public_origin"} &
relay=$!
wait "$relay"
