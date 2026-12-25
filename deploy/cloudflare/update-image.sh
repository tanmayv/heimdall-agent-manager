#!/bin/sh
# Move a deployed remote-bridge Worker to the cloud bridge image of one release.
#
#   ./update-image.sh --version X.Y.Z --account <id> --probe-owner <owner id> \
#     [--hub-key-file ~/heimdall-secrets/prod/hub.key] [--name heimdall-remote-bridge] \
#     [--repo tanmayv/heimdall-agent-manager] [--work-dir <empty dir>] [--confirm <account id>] [--dry-run]
#
# 1. Finds the successful "Remote bridge image" run for the commit of tag vX.Y.Z
#    (every v* tag builds one), downloads its artifact into a new directory, checks
#    SHA256SUMS and that the image was built from that commit (/opt/heimdall/BUNDLE).
# 2. Reads the live Worker's settings (HUB_URL, WORKER_ORIGIN, UI_ORIGINS, ticket key,
#    timeouts) and image, so nothing is retyped and nothing else changes.
# 3. Pushes the image as <name>:X.Y.Z, runs deploy.sh --dry-run, then deploy.sh
#    --keep-secrets (the Worker keeps its HUB_KEY and STATE_KEY).
# 4. Probes the Worker: 401 without a credential, 200 with the hub key, and checks the
#    container application now runs the new image with the same settings.
#
# --dry-run stops after the deploy.sh dry run: the image is downloaded and checked but
# not pushed, and the Worker is untouched. Roll back by running again with the
# previous version. Any failure stops before the deploy.
set -eu
cd "$(dirname "$0")"
die() { echo "update-image.sh: $*" >&2; exit 2; }
say() { echo "update-image.sh: $*"; }
VERSION=""; ACCOUNT=""; PROBE_OWNER=""; HUB_KEY_FILE="$HOME/heimdall-secrets/prod/hub.key"
NAME="heimdall-remote-bridge"; REPO="tanmayv/heimdall-agent-manager"; WORK_DIR=""; CONFIRM=""; DRY_RUN=0
WORKFLOW="remote-bridge-image.yml"; ARTIFACT="remote-bridge-image-linux-amd64"
while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run) DRY_RUN=1; shift; continue ;;
  esac
  [ $# -ge 2 ] || die "$1 needs a value"
  case "$1" in
    --version) VERSION="${2#v}" ;;
    --account) ACCOUNT="$2" ;;
    --probe-owner) PROBE_OWNER="$2" ;;
    --hub-key-file) HUB_KEY_FILE="$2" ;;
    --name) NAME="$2" ;;
    --repo) REPO="$2" ;;
    --work-dir) WORK_DIR="$2" ;;
    --confirm) CONFIRM="$2" ;;
    *) die "unknown argument: $1" ;;
  esac
  shift 2
done

matches() { printf '%s\n' "$2" | grep -Eqx "$1" && [ "$(printf '%s\n' "$2" | wc -l | tr -d ' ')" = 1 ]; }
matches '[0-9]+\.[0-9]+\.[0-9]+' "$VERSION" || die "--version must be X.Y.Z (the release tag vX.Y.Z)"
matches '[0-9a-fA-F]{32}|[A-Za-z0-9_-]{1,64}' "$ACCOUNT" || die "--account <cloudflare account id> is required"
matches '[A-Za-z0-9_.-]{1,128}' "$PROBE_OWNER" || die "--probe-owner <owner id> is required (used for the read-only status probe)"
matches '[a-z0-9]([a-z0-9-]{0,52}[a-z0-9])?' "$NAME" || die "--name must be lower-case letters, digits and dashes"
matches '[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+' "$REPO" || die "--repo must be owner/name"
[ -f "$HUB_KEY_FILE" ] || die "--hub-key-file must name a file (the hub key, for the probe)"
for t in gh npx node curl; do command -v "$t" >/dev/null 2>&1 || die "$t is required"; done
if command -v docker >/dev/null 2>&1; then CTR=docker
elif command -v podman >/dev/null 2>&1; then CTR=podman
  # wrangler runs `docker login/push`: use the podman shim (README "The image").
  WRANGLER_DOCKER_BIN="$(pwd)/scripts/docker-podman"; export WRANGLER_DOCKER_BIN
else die "docker or podman is required"; fi
if command -v sha256sum >/dev/null 2>&1; then SHACHECK="sha256sum -c"; else SHACHECK="shasum -a 256 -c"; fi
export CLOUDFLARE_ACCOUNT_ID="$ACCOUNT"
TARGET="registry.cloudflare.com/$ACCOUNT/$NAME:$VERSION"

# JSON field extraction with node (wrangler already needs it). $1 = JS expression on `d`.
js() { node -e 'let s="";process.stdin.on("data",c=>s+=c).on("end",()=>{const d=JSON.parse(s.slice(s.search(/[[{]/)));const v=('"$1"');if(v===undefined||v===null)process.exit(3);process.stdout.write(String(v))})'; }

# --- 1. The release commit and its image build -------------------------------------
SHA=$(gh api "repos/$REPO/commits/v$VERSION" --jq .sha 2>/dev/null) || die "tag v$VERSION not found in $REPO"
matches '[0-9a-f]{40}' "$SHA" || die "could not resolve v$VERSION to a commit"
RUN_ID=$(gh run list -R "$REPO" --workflow "$WORKFLOW" --commit "$SHA" --status success --limit 1 --json databaseId --jq '.[0].databaseId // empty')
[ -n "$RUN_ID" ] || die "no successful '$WORKFLOW' run for v$VERSION ($SHA). Start one: gh workflow run $WORKFLOW -R $REPO --ref v$VERSION"
say "v$VERSION = $SHA, image build run $RUN_ID"

# --- 2. The live Worker ------------------------------------------------------------
APPS=$(npx wrangler containers list --json 2>/dev/null) || die "wrangler containers list failed (logged in to $ACCOUNT? npx wrangler login)"
BEFORE=$(printf '%s' "$APPS" | js "(d.find(a=>a.name===\"$NAME\")||{}).image") || die "no container application named $NAME on $ACCOUNT"
LIVE_VERSION=$(npx wrangler deployments status --name "$NAME" --json 2>/dev/null | js 'd.versions.length===1&&d.versions[0].percentage===100?d.versions[0].version_id:null') \
  || die "could not read $NAME's deployment (it must serve one version at 100%)"
BINDINGS=$(npx wrangler versions view "$LIVE_VERSION" --name "$NAME" --json 2>/dev/null) || die "could not read version $LIVE_VERSION"
var() { printf '%s' "$BINDINGS" | js "(d.resources.bindings.find(b=>b.name===\"$1\"&&b.type===\"plain_text\")||{}).text" || die "the live Worker has no $1"; }
HUB_URL=$(var HUB_URL); WORKER_ORIGIN=$(var WORKER_ORIGIN); UI_ORIGINS=$(var UI_ORIGINS)
TICKET_KEY=$(var HUB_TICKET_PUBLIC_KEY); SILENCE_MS=$(var HUB_SILENCE_LIMIT_MS); DRAIN_MS=$(var DRAIN_DEADLINE_MS)
for s in HUB_KEY STATE_KEY; do
  printf '%s' "$BINDINGS" | js "d.resources.bindings.some(b=>b.name===\"$s\"&&b.type===\"secret_text\")||null" >/dev/null \
    || die "the live Worker has no $s secret: use deploy.sh with key files"
done
# deploy.sh sets DRAIN_DEADLINE_MS from wrangler.jsonc only: refuse to change it silently.
DEFAULT_DRAIN=$(sed -n 's/.*"DRAIN_DEADLINE_MS": "\([0-9]*\)".*/\1/p' wrangler.jsonc)
[ "$DRAIN_MS" = "$DEFAULT_DRAIN" ] || die "the live DRAIN_DEADLINE_MS ($DRAIN_MS) differs from wrangler.jsonc ($DEFAULT_DRAIN); update it with deploy.sh"
say "live: version $LIVE_VERSION, image $BEFORE"
say "live: HUB_URL=$HUB_URL WORKER_ORIGIN=$WORKER_ORIGIN UI_ORIGINS=$UI_ORIGINS HUB_SILENCE_LIMIT_MS=$SILENCE_MS"

# --- 3. Download and check the image -----------------------------------------------
# The artifact is ~400 MB (plus as much again while gh unzips it): a directory this
# script creates is removed on exit; a --work-dir you give is kept.
if [ -z "$WORK_DIR" ]; then
  WORK_DIR=$(mktemp -d "${TMPDIR:-/tmp}/remote-bridge-image-$VERSION.XXXXXX")
  trap 'rm -rf "$WORK_DIR"' EXIT
else mkdir -p "$WORK_DIR"; [ -z "$(ls -A "$WORK_DIR")" ] || die "--work-dir must be empty"; fi
gh run download "$RUN_ID" -R "$REPO" -n "$ARTIFACT" -D "$WORK_DIR" \
  || die "could not download $ARTIFACT from run $RUN_ID (expired? re-run: gh workflow run $WORKFLOW -R $REPO --ref v$VERSION)"
(cd "$WORK_DIR" && $SHACHECK SHA256SUMS) || die "SHA256SUMS does not match in $WORK_DIR"
LOADED=$($CTR load -i "$WORK_DIR/remote-bridge-image.tar.gz" | sed -n 's/^Loaded image: //p' | tail -1)
case "$LOADED" in *"heimdall-remote-bridge:$SHA") ;; *) die "the artifact holds '$LOADED', not heimdall-remote-bridge:$SHA" ;; esac
BUNDLE=$($CTR run --rm --network none --entrypoint cat "$LOADED" /opt/heimdall/BUNDLE) || die "could not read the image's BUNDLE"
[ "$BUNDLE" = "source=$SHA" ] || die "the image was built from '$BUNDLE', not source=$SHA"
$CTR tag "$LOADED" "$NAME:$VERSION"
say "image checked: SHA256SUMS OK, built from $SHA, tagged $NAME:$VERSION"

DEPLOY_ARGS="--account $ACCOUNT --name $NAME --image $TARGET --hub-url $HUB_URL --worker-origin $WORKER_ORIGIN --ui-origins $UI_ORIGINS --ticket-public-key $TICKET_KEY --hub-silence-limit-ms $SILENCE_MS --keep-secrets"
# shellcheck disable=SC2086 # every value was validated by deploy.sh's rules: no spaces
./deploy.sh $DEPLOY_ARGS --dry-run
if [ "$DRY_RUN" = 1 ]; then
  say "dry run: would move $NAME from $BEFORE to $TARGET; nothing was pushed or deployed"
  exit 0
fi

# --- 4. Push, deploy, verify -------------------------------------------------------
npx wrangler containers push "$NAME:$VERSION" || die "the push failed; nothing was deployed"
# shellcheck disable=SC2086
./deploy.sh $DEPLOY_ARGS ${CONFIRM:+--confirm "$CONFIRM"}

# The hub key goes to curl on stdin (-K -), never in argv.
probe() { curl -s -o /dev/null -w '%{http_code}' --max-time 20 -K - "$WORKER_ORIGIN/v1/u/$PROBE_OWNER/status"; }
CODE=$(probe < /dev/null) ; [ "$CODE" = 401 ] || die "probe without a credential got $CODE, want 401"
CODE=$(printf 'header = "Authorization: Bearer %s"\n' "$(tr -d ' \t\r\n' < "$HUB_KEY_FILE")" | probe)
[ "$CODE" = 200 ] || die "probe with the hub key got $CODE, want 200"
AFTER=$(npx wrangler containers list --json 2>/dev/null | js "(d.find(a=>a.name===\"$NAME\")||{}).image") || AFTER="?"
[ "$AFTER" = "$TARGET" ] || die "the container application reports image $AFTER, want $TARGET"
NEW_VERSION=$(npx wrangler deployments status --name "$NAME" --json 2>/dev/null | js 'd.versions[0].version_id') || NEW_VERSION="?"
NEW=$(npx wrangler versions view "$NEW_VERSION" --name "$NAME" --json 2>/dev/null) || die "could not read the new version $NEW_VERSION"
for v in HUB_URL WORKER_ORIGIN UI_ORIGINS HUB_TICKET_PUBLIC_KEY HUB_SILENCE_LIMIT_MS DRAIN_DEADLINE_MS; do
  a=$(var "$v"); b=$(printf '%s' "$NEW" | js "(d.resources.bindings.find(b=>b.name===\"$v\")||{}).text") || b=""
  [ "$a" = "$b" ] || die "$v changed from '$a' to '$b'"
done
say "done: $NAME now runs $TARGET (was $BEFORE); Worker version $NEW_VERSION; probes 401/200; settings unchanged"
say "rollback: ./update-image.sh --version <previous X.Y.Z> --account $ACCOUNT --probe-owner $PROBE_OWNER"
