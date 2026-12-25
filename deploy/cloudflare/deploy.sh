#!/bin/sh
# Deploy the Heimdall remote-bridge Worker to ONE explicit Cloudflare account.
# Refuses to run without every required argument and a typed confirmation of the
# account id. Secrets are read from files and passed to wrangler on stdin only.
#
#   ./deploy.sh --account <id> (--image <registry tag> | --image-dir <dir with Dockerfile>) \
#     --hub-url <https://hub> --worker-origin <https://worker> --ui-origins <https://app[,..]> \
#     --ticket-public-key <b64url P-256 point> (--hub-key-file <path> --state-key-file <path> | --keep-secrets) \
#     [--name heimdall-remote-bridge] [--hub-silence-limit-ms <ms>] [--confirm <account id>] [--dry-run]
#
# --keep-secrets updates an existing Worker (for example to a new image) and leaves
# its HUB_KEY and STATE_KEY as they are: no key files are read or uploaded.
#
# --dry-run validates everything, writes the pinned config and runs
# `wrangler deploy --dry-run` against it: no confirmation, no upload, no secrets.
set -eu
cd "$(dirname "$0")"
die() { echo "deploy.sh: $*" >&2; exit 2; }
ACCOUNT=""; IMAGE=""; IMAGE_DIR=""; HUB_URL=""; WORKER_ORIGIN=""; UI_ORIGINS=""; TICKET_KEY=""
HUB_KEY_FILE=""; STATE_KEY_FILE=""; NAME="heimdall-remote-bridge"; CONFIRM=""; SILENCE_MS=""; DRY_RUN=0; KEEP_SECRETS=0
while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run) DRY_RUN=1; shift; continue ;;
    --keep-secrets) KEEP_SECRETS=1; shift; continue ;;
  esac
  [ $# -ge 2 ] || die "$1 needs a value"
  case "$1" in
    --account) ACCOUNT="$2" ;;
    --image) IMAGE="$2" ;;
    --image-dir) IMAGE_DIR="$2" ;;
    --hub-url) HUB_URL="$2" ;;
    --worker-origin) WORKER_ORIGIN="$2" ;;
    --ui-origins) UI_ORIGINS="$2" ;;
    --ticket-public-key) TICKET_KEY="$2" ;;
    --hub-key-file) HUB_KEY_FILE="$2" ;;
    --state-key-file) STATE_KEY_FILE="$2" ;;
    --name) NAME="$2" ;;
    --hub-silence-limit-ms) SILENCE_MS="$2" ;;
    --confirm) CONFIRM="$2" ;;
    *) die "unknown argument: $1" ;;
  esac
  shift 2
done

# Each value is matched whole (grep -x) and may not contain whitespace, quotes or
# sed/regex metacharacters: they end up in wrangler arguments and the generated config.
matches() { printf '%s\n' "$2" | grep -Eqx "$1" && [ "$(printf '%s\n' "$2" | wc -l | tr -d ' ')" = 1 ]; }
ORIGIN_RE='https://[A-Za-z0-9.-]+(:[0-9]+)?|http://(localhost|127\.0\.0\.1)(:[0-9]+)?'
[ -n "$ACCOUNT" ] || die "--account <cloudflare account id> is required"
matches '[0-9a-fA-F]{32}|[A-Za-z0-9_-]{1,64}' "$ACCOUNT" || die "--account must be a Cloudflare account id"
matches '[a-z0-9]([a-z0-9-]{0,52}[a-z0-9])?' "$NAME" || die "--name must be lower-case letters, digits and dashes"
[ -n "$IMAGE" ] || [ -n "$IMAGE_DIR" ] || die "--image <registry tag> or --image-dir <dir> is required"
[ -z "$IMAGE" ] || [ -z "$IMAGE_DIR" ] || die "give --image or --image-dir, not both"
[ -z "$IMAGE" ] || matches 'registry\.cloudflare\.com/[A-Za-z0-9_./-]+:[A-Za-z0-9_.-]+' "$IMAGE" \
  || die "--image must be a registry.cloudflare.com/<account>/<repo>:<tag> reference"
[ -z "$IMAGE_DIR" ] || [ -f "$IMAGE_DIR/Dockerfile" ] || die "--image-dir must be a directory with a Dockerfile"
matches 'https://[A-Za-z0-9.-]+(:[0-9]+)?' "$HUB_URL" || die "--hub-url must be an https origin (https://host[:port])"
matches 'https://[A-Za-z0-9.-]+(:[0-9]+)?' "$WORKER_ORIGIN" || die "--worker-origin must be an https origin (https://host[:port])"
matches "($ORIGIN_RE)(,($ORIGIN_RE))*" "$UI_ORIGINS" \
  || die "--ui-origins must be comma-separated https origins (http only for localhost)"
matches '[A-Za-z0-9_-]{80,100}' "$TICKET_KEY" || die "--ticket-public-key must be the base64url P-256 point"
[ -z "$SILENCE_MS" ] || matches '[1-9][0-9]{4,8}' "$SILENCE_MS" \
  || die "--hub-silence-limit-ms must be whole milliseconds, 10000 or more"
if [ "$KEEP_SECRETS" = 1 ]; then
  [ -z "$HUB_KEY_FILE$STATE_KEY_FILE" ] || die "--keep-secrets leaves the secrets as they are: drop --hub-key-file and --state-key-file"
else
  [ -f "$HUB_KEY_FILE" ] || die "--hub-key-file must name a file (or pass --keep-secrets to keep the Worker's secrets)"
  [ -f "$STATE_KEY_FILE" ] || die "--state-key-file must name a file"
  # wrangler trims surrounding whitespace from a secret read on stdin: count without it.
  HUB_KEY_LEN=$(tr -d ' \t\r\n' < "$HUB_KEY_FILE" | wc -c | tr -d ' ')
  [ "$HUB_KEY_LEN" -ge 32 ] || die "the hub key must be at least 32 characters"
  grep -Eqx '[0-9a-fA-F]{64}' "$STATE_KEY_FILE" && [ "$(wc -l < "$STATE_KEY_FILE" | tr -d ' ')" -le 1 ] \
    || die "the state key must be 64 hex characters"
fi

if [ "$DRY_RUN" = 0 ]; then
  if [ -z "$CONFIRM" ]; then
    ( : < /dev/tty ) 2>/dev/null || die "no terminal for the confirmation; pass --confirm <account id>"
    printf 'Deploy %s to Cloudflare account %s. Type the account id to continue: ' "$NAME" "$ACCOUNT" > /dev/tty
    read -r CONFIRM < /dev/tty
  fi
  [ "$CONFIRM" = "$ACCOUNT" ] || die "confirmation does not match the account id; nothing was deployed"
fi
export CLOUDFLARE_ACCOUNT_ID="$ACCOUNT"

# The generated config must sit next to wrangler.jsonc: wrangler resolves `main`
# (src/index.ts) relative to the config file. Gitignored; removed on exit.
CFG=".wrangler-deploy.$$.jsonc"
LOG=".wrangler-deploy.$$.log"
trap 'rm -f "$CFG" "$LOG"' EXIT
[ ! -e "$CFG" ] || die "$CFG already exists"
pin() {
  sed -E "s#\"image\": \"[^\"]+\"#\"image\": \"$1\"#; s#\"name\": \"heimdall-remote-bridge\"#\"name\": \"$NAME\"#" wrangler.jsonc > "$CFG"
}
wrangler_deploy() {
  # Without the flag the wrangler.jsonc default (6 h) applies.
  [ -z "$SILENCE_MS" ] || set -- --var "HUB_SILENCE_LIMIT_MS:$SILENCE_MS" "$@"
  npx wrangler deploy --config "$CFG" \
    --var "HUB_URL:$HUB_URL" --var "WORKER_ORIGIN:$WORKER_ORIGIN" \
    --var "UI_ORIGINS:$UI_ORIGINS" --var "HUB_TICKET_PUBLIC_KEY:$TICKET_KEY" "$@"
}

if [ "$DRY_RUN" = 1 ]; then
  pin "${IMAGE:-registry.cloudflare.com/$ACCOUNT/$NAME:dry-run}"
  wrangler_deploy --dry-run --outdir .wrangler-dry-run
  echo "dry run: $NAME builds with the generated config; nothing was uploaded"
  exit 0
fi

if [ -n "$IMAGE_DIR" ]; then
  # Build and push through wrangler (podman via the shim when docker is absent), then
  # pin the pushed registry tag: podman's local digest differs from the pushed one.
  if ! command -v docker >/dev/null 2>&1 && command -v podman >/dev/null 2>&1; then
    WRANGLER_DOCKER_BIN="$(pwd)/scripts/docker-podman"
    export WRANGLER_DOCKER_BIN
  fi
  pin "$(cd "$IMAGE_DIR" && pwd)/Dockerfile"
  if ! wrangler_deploy > "$LOG" 2>&1; then
    cat "$LOG" >&2
    die "the build and push step failed (output above); nothing else was changed"
  fi
  # wrangler 4.176 logs "Image does not exist remotely, pushing: <registry tag>".
  IMAGE=$(sed -n 's#.*pushing: \(registry\.cloudflare\.com/[A-Za-z0-9_./-]*:[A-Za-z0-9_.-]*\).*#\1#p' "$LOG" | tail -1)
  if [ -z "$IMAGE" ]; then
    cat "$LOG" >&2
    die "the image push did not report a registry tag (output above); if the image was already pushed, re-run with --image <that tag>"
  fi
fi
pin "$IMAGE"
wrangler_deploy
if [ "$KEEP_SECRETS" = 1 ]; then
  # wrangler deploy keeps a Worker's existing secrets.
  echo "deployed $NAME to account $ACCOUNT with image $IMAGE (secrets unchanged)"
  exit 0
fi
# The Worker refuses every control call (401) and every container start (no state
# key) until both secrets exist. If a step below fails, re-run deploy.sh.
npx wrangler secret put HUB_KEY --config "$CFG" < "$HUB_KEY_FILE"
npx wrangler secret put STATE_KEY --config "$CFG" < "$STATE_KEY_FILE"
echo "deployed $NAME to account $ACCOUNT with image $IMAGE"
