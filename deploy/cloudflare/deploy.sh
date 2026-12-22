#!/bin/sh
# Deploy the Heimdall remote-bridge Worker to ONE explicit Cloudflare account.
# Refuses to run without every required argument and a typed confirmation of the
# account id. Secrets are read from files and passed to wrangler on stdin only.
#
#   ./deploy.sh --account <id> (--image <registry tag> | --image-dir <dir with Dockerfile>) \
#     --hub-url <https://hub> --worker-origin <https://worker> --ui-origins <https://app[,..]> \
#     --ticket-public-key <b64url P-256 point> --hub-key-file <path> --state-key-file <path> \
#     [--name heimdall-remote-bridge] [--confirm <account id>]
set -eu
cd "$(dirname "$0")"
die() { echo "deploy.sh: $*" >&2; exit 2; }
ACCOUNT=""; IMAGE=""; IMAGE_DIR=""; HUB_URL=""; WORKER_ORIGIN=""; UI_ORIGINS=""; TICKET_KEY=""
HUB_KEY_FILE=""; STATE_KEY_FILE=""; NAME="heimdall-remote-bridge"; CONFIRM=""
while [ $# -gt 0 ]; do
  case "$1" in
    --account) ACCOUNT="${2:-}"; shift 2 ;;
    --image) IMAGE="${2:-}"; shift 2 ;;
    --image-dir) IMAGE_DIR="${2:-}"; shift 2 ;;
    --hub-url) HUB_URL="${2:-}"; shift 2 ;;
    --worker-origin) WORKER_ORIGIN="${2:-}"; shift 2 ;;
    --ui-origins) UI_ORIGINS="${2:-}"; shift 2 ;;
    --ticket-public-key) TICKET_KEY="${2:-}"; shift 2 ;;
    --hub-key-file) HUB_KEY_FILE="${2:-}"; shift 2 ;;
    --state-key-file) STATE_KEY_FILE="${2:-}"; shift 2 ;;
    --name) NAME="${2:-}"; shift 2 ;;
    --confirm) CONFIRM="${2:-}"; shift 2 ;;
    *) die "unknown argument: $1" ;;
  esac
done
[ -n "$ACCOUNT" ] || die "--account <cloudflare account id> is required"
[ -n "$IMAGE" ] || [ -n "$IMAGE_DIR" ] || die "--image <registry tag> or --image-dir <dir> is required"
[ -z "$IMAGE" ] || [ -z "$IMAGE_DIR" ] || die "give --image or --image-dir, not both"
case "$HUB_URL" in https://*) ;; *) die "--hub-url must be an https URL" ;; esac
case "$WORKER_ORIGIN" in https://*) ;; *) die "--worker-origin must be an https URL" ;; esac
[ -n "$UI_ORIGINS" ] || die "--ui-origins is required"
[ -n "$TICKET_KEY" ] || die "--ticket-public-key is required"
[ -f "$HUB_KEY_FILE" ] || die "--hub-key-file must name a file"
[ -f "$STATE_KEY_FILE" ] || die "--state-key-file must name a file"
[ "$(wc -c < "$HUB_KEY_FILE" | tr -d ' ')" -ge 32 ] || die "the hub key must be at least 32 characters"
grep -Eq '^[0-9a-fA-F]{64}$' "$STATE_KEY_FILE" || die "the state key must be 64 hex characters"
if [ -z "$CONFIRM" ]; then
  ( : < /dev/tty ) 2>/dev/null || die "no terminal for the confirmation; pass --confirm <account id>"
  printf 'Deploy %s to Cloudflare account %s. Type the account id to continue: ' "$NAME" "$ACCOUNT" > /dev/tty
  read -r CONFIRM < /dev/tty
fi
[ "$CONFIRM" = "$ACCOUNT" ] || die "confirmation does not match the account id; nothing was deployed"
export CLOUDFLARE_ACCOUNT_ID="$ACCOUNT"
VARS="--var HUB_URL:$HUB_URL --var WORKER_ORIGIN:$WORKER_ORIGIN --var UI_ORIGINS:$UI_ORIGINS --var HUB_TICKET_PUBLIC_KEY:$TICKET_KEY"
CFG=$(mktemp "${TMPDIR:-/tmp}/heimdall-wrangler.XXXXXX.jsonc")
trap 'rm -f "$CFG"' EXIT
pin_image() { sed -E "s#\"image\": \"[^\"]+\"#\"image\": \"$1\"#; s#\"name\": \"heimdall-remote-bridge\"#\"name\": \"$NAME\"#" wrangler.jsonc > "$CFG"; }
if [ -n "$IMAGE_DIR" ]; then
  # Build and push through wrangler (podman via the shim when docker is absent), then
  # pin the pushed registry tag: podman's local digest differs from the pushed one.
  if ! command -v docker >/dev/null 2>&1 && command -v podman >/dev/null 2>&1; then
    export WRANGLER_DOCKER_BIN="$(pwd)/scripts/docker-podman"
  fi
  pin_image "$(cd "$IMAGE_DIR" && pwd)/Dockerfile"
  LOG=$(mktemp "${TMPDIR:-/tmp}/heimdall-deploy.XXXXXX.log")
  # shellcheck disable=SC2086
  npx wrangler deploy --config "$CFG" $VARS > "$LOG" 2>&1 || true
  IMAGE=$(grep -o 'pushing: registry.cloudflare.com/[^ ]*' "$LOG" | tail -1 | sed 's/pushing: //')
  rm -f "$LOG"
  [ -n "$IMAGE" ] || die "the image push did not report a registry tag"
fi
pin_image "$IMAGE"
# shellcheck disable=SC2086
npx wrangler deploy --config "$CFG" $VARS
npx wrangler secret put HUB_KEY --config "$CFG" < "$HUB_KEY_FILE"
npx wrangler secret put STATE_KEY --config "$CFG" < "$STATE_KEY_FILE"
echo "deployed $NAME to account $ACCOUNT with image $IMAGE"
