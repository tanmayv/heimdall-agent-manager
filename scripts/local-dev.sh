#!/usr/bin/env bash
# local-dev.sh — one command for a complete local Heimdall: hub + UI + enrolled bridge.
#
# Usage: scripts/local-dev.sh <up|down|status|help> [options]
#
#   up        start (or keep) the local hub with its browser UI, then the local bridge,
#             enrolled headlessly by the hub's seed approver. The browser that opens
#             the UI is paired automatically (scripts/lib/dev-auto-pair.mjs), even
#             one already signed in to another Heimdall account. Idempotent: running
#             parts are left alone.
#   down      stop the preview (if any), the bridge and the hub. State is kept.
#   status    show the hub and bridge instances.
#   build     only build the binaries `up` would use (nothing is started).
#
#   --name NAME          hub AND bridge instance name (default: default)
#   --preview            also start a Heimdall live preview of the UI against this hub
#                        (scripts/dev-preview.sh; run it from a Heimdall agent session)
#   --public-origin URL  passed to local-hub.sh: an extra browser origin to trust and
#                        to accept pairing from (e.g. a reverse proxy in front of the UI)
#   --build MODE         nix | native | odin | none (default: nix when installed,
#                        else native: the nix-free release build, see below)
#   --bin-dir DIR        prebuilt ham-hub/ham-dev-proxy/ham-bridge/ham-ctl
#   --plan PLAN          billing plan of the dev user (default: hobbyist, a paid plan:
#                        terminal input and shells work; pass free to test limits)
#   --hub-port, --proxy-port, --ui-port, --oidc-port N   passed to local-hub.sh
#   --bridge-port, --endpoint-port N                     passed to local-bridge.sh
#                        (ports are recorded per instance on first start)
#
# This wraps scripts/local-hub.sh and scripts/local-bridge.sh (see their headers for
# every knob); use them directly for anything unusual. scripts/dev-stack.sh is the
# legacy single stack and does not pair browsers or enroll bridges by itself.
#
# Without nix (e.g. macOS) `up` builds like the nix-free release: the pinned static
# native libraries (scripts/unix/build-native-libs.sh, cached in ./native-libs;
# needs cmake, perl, make and a C compiler) and the binaries
# (scripts/unix/build-binaries.sh) into $HEIMDALL_LOCAL_STATE_ROOT/bin/<name> (one
# folder per instance: a running instance's agents keep the ham-ctl its bridge was
# built with when another instance is rebuilt from another branch), with the
# pinned Odin and nats-server installed by scripts/ci into ~/.cache/heimdall-ci. The
# bridge runs agents with the installed Heimdall's ham-pty-host.
set -euo pipefail
# shellcheck disable=SC2034 # read by local-runtime/lib.sh (log prefix)
LR_TAG=local-dev
# shellcheck source=local-runtime/lib.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/local-runtime/lib.sh"
SCRIPTS="$LR_ROOT/scripts"

usage() { awk 'NR > 1 { if (!/^#/) exit; sub(/^# ?/, ""); print }' "${BASH_SOURCE[0]}"; }

CMD="${1:-help}"; [ $# -gt 0 ] && shift
NAME=default PREVIEW=0 PUBLIC_ORIGIN="" BUILD="" BIN_DIR="" PLAN=hobbyist HUB_PORTS=() BRIDGE_PORTS=()
while [ $# -gt 0 ]; do
  case "$1" in
    --name) NAME="$2"; shift 2 ;;
    --preview) PREVIEW=1; shift ;;
    --public-origin) PUBLIC_ORIGIN="$2"; shift 2 ;;
    --build) BUILD="$2"; shift 2 ;;
    --bin-dir) BIN_DIR="$2"; shift 2 ;;
    --plan) PLAN="$2"; shift 2 ;;
    --hub-port|--proxy-port|--ui-port|--oidc-port) HUB_PORTS+=("$1" "$2"); shift 2 ;;
    --bridge-port) BRIDGE_PORTS+=(--port "$2"); shift 2 ;;
    --endpoint-port) BRIDGE_PORTS+=(--local-endpoint-port "$2"); shift 2 ;;
    -h|--help) CMD=help; shift ;;
    *) lr_die "unknown option $1 (see: $0 help)" ;;
  esac
done
lr_valid_name "$NAME" || lr_die "invalid --name '$NAME' (lowercase letters, digits, dashes)"
HUB_DIR="$(lr_instance_dir hub "$NAME")"
BRIDGE_DIR="$(lr_instance_dir bridge "$NAME")"
CI_CACHE="$HOME/.cache/heimdall-ci"

# Without nix, build the binaries the way the nix-free release does
# (scripts/unix/build-native-libs.sh + build-binaries.sh: pinned static libcurl,
# OpenSSL, sqlite and nats.c) and hand them to the launchers with --bin-dir. A plain
# `odin build` cannot link the hub there (no ham_nats/nats.c), and the system
# libcurl on macOS is older than MIN_CURL_VERSION.
native_build() {
  local bin native="$LR_ROOT/native-libs" odin_dir
  bin="$(lr_state_root)/bin/$NAME"
  for tool in cmake perl make cc; do
    command -v "$tool" >/dev/null || lr_die "building without nix needs $tool (macOS: brew install $tool)"
  done
  lr_log "native libraries (pinned; cached in $native)"
  "$SCRIPTS/unix/build-native-libs.sh" "$native" | sed "s/^/[$LR_TAG] /"
  # Pinned Odin with ci/pins.json odin.patches applied; an install that
  # predates a patch change is replaced (install-odin.sh's .pinned-sha256).
  odin_dir="$("$SCRIPTS/ci/install-odin.sh" "$CI_CACHE/odin" | tail -n 1)"
  export PATH="$odin_dir:$PATH"
  lr_log "building ham-hub ham-bridge ham-ctl into $bin"
  # The bridge keeps its vault key in 0600 files (src/bridge/keystore_file.odin): a
  # rebuilt, ad-hoc signed bridge would otherwise block on a macOS Keychain prompt.
  HAM_KEYSTORE_FILE=1 "$SCRIPTS/unix/build-binaries.sh" "$native" "$bin" ham-hub ham-bridge ham-ctl | sed "s/^/[$LR_TAG] /"
  export HEIMDALL_LOCAL_KEYSTORE=file
  # ham-dev-proxy is pure Odin (no native libraries).
  (cd "$LR_ROOT" && odin build src/dev_proxy -collection:odin_test=src -out:"$bin/ham-dev-proxy") || lr_die "odin build ham-dev-proxy failed"
  BIN_DIR="$bin"
}

# toolchain: choose how binaries are obtained, and make the hub's private NATS work.
toolchain() {
  if [ -z "$BIN_DIR" ]; then
    if [ -z "$BUILD" ]; then
      if command -v nix >/dev/null && ! lr_nix_portable; then BUILD=nix; else BUILD=native; fi
    fi
    [ "$BUILD" = native ] && native_build
  fi
  if ! command -v nats-server >/dev/null && [ -z "${HEIMDALL_E2E_NATS_BIN:-}" ]; then
    [ -x "$CI_CACHE/nats-server/nats-server" ] || { lr_log "installing the pinned nats-server into $CI_CACHE/nats-server"; "$SCRIPTS/ci/install-nats-server.sh" "$CI_CACHE/nats-server" >/dev/null; }
    export HEIMDALL_E2E_NATS_BIN="$CI_CACHE/nats-server/nats-server"
  fi
}

# The ham-pty-host the bridge runs agents with: nix builds it; otherwise take it from
# --bin-dir, PATH or an installed Heimdall bridge (building it needs the pinned Rust).
pty_host_args() {
  [ -n "$BIN_DIR" ] || return 0
  [ -x "$BIN_DIR/ham-pty-host" ] && return 0
  local p
  for p in "$(command -v ham-pty-host || true)" "$HOME"/.local/share/heimdall/bridges/*/bin/ham-pty-host; do
    if [ -n "$p" ] && [ -x "$p" ]; then printf '%s\n' --pty-host-bin "$p"; return 0; fi
  done
  lr_die "no ham-pty-host in $BIN_DIR, on PATH or in an installed Heimdall bridge"
}

build_args() { if [ -n "$BIN_DIR" ]; then printf '%s\n' --bin-dir "$BIN_DIR"; else printf '%s\n' --build "$BUILD"; fi; }

up() {
  toolchain
  local args=() line
  while IFS= read -r line; do args+=("$line"); done < <(build_args)

  if lr_owned_pid "$HUB_DIR" hub >/dev/null; then
    lr_log "hub '$NAME' already running"
  else
    local hub_args=(start --name "$NAME" --plan "$PLAN" "${args[@]}" ${HUB_PORTS[@]+"${HUB_PORTS[@]}"})
    [ -n "$PUBLIC_ORIGIN" ] && hub_args+=(--public-origin "$PUBLIC_ORIGIN")
    "$SCRIPTS/local-hub.sh" "${hub_args[@]}"
  fi

  # Without a seed approver nothing can enroll the bridge or pair the browser
  # headlessly (a browser rooted this hub's vault first, or it was seeded with
  # --no-seed). Say so instead of silently waiting for a manual approval.
  local approver; approver="$(lr_env_get "$HUB_DIR/instance.env" APPROVER_KEY)"
  if [ -z "$approver" ] || [ ! -s "$approver" ]; then
    lr_die "hub '$NAME' has no seed approver, so the bridge and browser cannot be approved automatically.
  Reset this local hub (its local data is lost) and start again:
    $0 down --name $NAME && rm -rf '$HUB_DIR' '$BRIDGE_DIR' && $0 up --name $NAME"
  fi

  if lr_owned_pid "$BRIDGE_DIR" bridge >/dev/null; then
    lr_log "bridge '$NAME' already running"
  else
    local pty=()
    while IFS= read -r line; do pty+=("$line"); done < <(pty_host_args)
    "$SCRIPTS/local-bridge.sh" start --name "$NAME" --hub "$NAME" --auto-enroll "${args[@]}" ${BRIDGE_PORTS[@]+"${BRIDGE_PORTS[@]}"} ${pty[@]+"${pty[@]}"}
  fi

  if [ "$PREVIEW" = 1 ]; then
    HEIMDALL_PREVIEW_UPSTREAM="$(lr_env_get "$HUB_DIR/instance.env" PROXY_URL)" \
    HEIMDALL_LOCAL_AUTO_PAIR_HUB_DIR="$HUB_DIR" \
      bash -c 'cd "$1" && exec "$1/scripts/dev-preview.sh"' _ "$LR_ROOT"
    # The browser pairs against the page's origin, and the local hub accepts only the
    # pairing origins it was started with (local-hub.sh --public-origin adds one).
    local preview_url preview_origin
    preview_url="$(cat "$LR_ROOT/.dev-preview-url" 2>/dev/null || true)"
    preview_origin="$(printf '%s' "$preview_url" | sed -nE 's#^(https?://[^/]+).*#\1#p')"
    if [ -n "$preview_origin" ] && [ "$preview_origin" != "$(lr_env_get "$HUB_DIR/instance.env" PUBLIC_ORIGIN)" ]; then
      lr_log "WARN: hub '$NAME' does not accept pairing from the preview origin $preview_origin; for the preview to pair your browser run:"
      lr_log "  $0 down --name $NAME && $0 up --name $NAME --preview --public-origin $preview_origin"
    fi
  fi

  echo
  lr_log "ready: open $(lr_env_get "$HUB_DIR/instance.env" UI_URL) (this browser is paired automatically)"
}

down() {
  if [ -f "$LR_ROOT/.dev-preview-session" ]; then (cd "$LR_ROOT" && "$SCRIPTS/dev-preview.sh" --stop) || true; fi
  "$SCRIPTS/local-bridge.sh" stop --name "$NAME"
  "$SCRIPTS/local-hub.sh" stop --name "$NAME"
}

status() {
  "$SCRIPTS/local-hub.sh" status --name "$NAME" || true
  "$SCRIPTS/local-bridge.sh" status --name "$NAME" || true
}

case "$CMD" in
  up) up ;;
  build) toolchain; lr_log "binaries: ${BIN_DIR:-built by the launchers with --build $BUILD}" ;;
  down) down ;;
  status) status ;;
  help) usage ;;
  *) usage; exit 2 ;;
esac
