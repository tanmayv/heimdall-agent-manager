#!/bin/sh
# Remove the Heimdall remote-bridge Worker from ONE explicit Cloudflare account: the
# Worker (with its Durable Objects and secrets), its container application and its
# pushed images. Refuses without --account and a typed confirmation.
#
#   ./teardown.sh --account <id> [--name heimdall-remote-bridge] [--confirm <account id>]
#
# Safe to re-run after a partial failure: a Worker that is already gone does not stop
# the container and image cleanup. Exits non-zero if any step failed.
# Selection is by exact name: the container application named <name> (wrangler.jsonc
# names it after the Worker) and the image repository <name>. Nothing else is touched.
set -eu
cd "$(dirname "$0")"
die() { echo "teardown.sh: $*" >&2; exit 2; }
ACCOUNT=""; NAME="heimdall-remote-bridge"; CONFIRM=""
while [ $# -gt 0 ]; do
  [ $# -ge 2 ] || die "$1 needs a value"
  case "$1" in
    --account) ACCOUNT="$2" ;;
    --name) NAME="$2" ;;
    --confirm) CONFIRM="$2" ;;
    *) die "unknown argument: $1" ;;
  esac
  shift 2
done
matches() { printf '%s\n' "$2" | grep -Eqx "$1" && [ "$(printf '%s\n' "$2" | wc -l | tr -d ' ')" = 1 ]; }
[ -n "$ACCOUNT" ] || die "--account <cloudflare account id> is required"
matches '[0-9a-fA-F]{32}|[A-Za-z0-9_-]{1,64}' "$ACCOUNT" || die "--account must be a Cloudflare account id"
matches '[a-z0-9]([a-z0-9-]{0,52}[a-z0-9])?' "$NAME" || die "--name must be lower-case letters, digits and dashes"
if [ -z "$CONFIRM" ]; then
  ( : < /dev/tty ) 2>/dev/null || die "no terminal for the confirmation; pass --confirm <account id>"
  printf 'DELETE %s (all remote bridges and their state) from account %s. Type the account id to continue: ' "$NAME" "$ACCOUNT" > /dev/tty
  read -r CONFIRM < /dev/tty
fi
[ "$CONFIRM" = "$ACCOUNT" ] || die "confirmation does not match the account id; nothing was deleted"
export CLOUDFLARE_ACCOUNT_ID="$ACCOUNT"
FAILED=""
fail() { echo "teardown.sh: $2" >&2; FAILED="$FAILED $1"; }

# 1. The Worker. Already gone is fine (re-run after a partial failure).
OUT=$(npx wrangler delete --name "$NAME" --force 2>&1) && echo "$OUT" || {
  echo "$OUT" >&2
  case "$OUT" in
    *"does not exist"*|*"not found"*|*"10007"*|*"10090"*) echo "teardown.sh: the Worker $NAME is already gone" ;;
    *) fail worker "deleting the Worker failed" ;;
  esac
}

# 2. Its container application, by exact name. Deleting the Worker leaves it (C0).
if APPS=$(npx wrangler containers list --json); then
  IDS=$(printf '%s' "$APPS" | NAME="$NAME" node -e '
    let s = ""; process.stdin.on("data", (d) => (s += d)).on("end", () => {
      const apps = JSON.parse(s.slice(Math.max(0, s.search(/^\[/m)))); // wrangler may print a progress line first
      if (!Array.isArray(apps)) throw new Error("unexpected containers list output");
      for (const a of apps) if (a.name === process.env.NAME) console.log(a.id);
    });') || { fail apps "could not read the containers list"; IDS=""; }
  for id in $IDS; do
    npx wrangler containers delete "$id" || fail apps "deleting container application $id failed"
  done
else
  fail apps "listing container applications failed"
fi

# 3. Its pushed images: every tag of the repository named exactly <name>.
if IMGS=$(npx wrangler containers images list --json); then
  REFS=$(printf '%s' "$IMGS" | NAME="$NAME" node -e '
    let s = ""; process.stdin.on("data", (d) => (s += d)).on("end", () => {
      const repos = JSON.parse(s.slice(Math.max(0, s.search(/^\[/m)))); // wrangler may print a progress line first
      if (!Array.isArray(repos)) throw new Error("unexpected images list output");
      for (const r of repos) if (r.name === process.env.NAME) for (const t of r.tags ?? []) console.log(`${r.name}:${t}`);
    });') || { fail images "could not read the images list"; REFS=""; }
  for ref in $REFS; do
    npx wrangler containers images delete "$ref" || fail images "deleting image $ref failed"
  done
else
  fail images "listing images failed"
fi

[ -z "$FAILED" ] || die "teardown incomplete (failed:$FAILED); fix the cause and re-run"
echo "removed $NAME from account $ACCOUNT"
