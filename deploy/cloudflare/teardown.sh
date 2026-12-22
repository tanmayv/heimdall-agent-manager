#!/bin/sh
# Remove the Heimdall remote-bridge Worker from ONE explicit Cloudflare account: the
# Worker (with its Durable Objects and secrets), its container application and its
# pushed images. Refuses without --account and a typed confirmation.
#
#   ./teardown.sh --account <id> [--name heimdall-remote-bridge] [--confirm <account id>]
set -eu
cd "$(dirname "$0")"
die() { echo "teardown.sh: $*" >&2; exit 2; }
ACCOUNT=""; NAME="heimdall-remote-bridge"; CONFIRM=""
while [ $# -gt 0 ]; do
  case "$1" in
    --account) ACCOUNT="${2:-}"; shift 2 ;;
    --name) NAME="${2:-}"; shift 2 ;;
    --confirm) CONFIRM="${2:-}"; shift 2 ;;
    *) die "unknown argument: $1" ;;
  esac
done
[ -n "$ACCOUNT" ] || die "--account <cloudflare account id> is required"
if [ -z "$CONFIRM" ]; then
  ( : < /dev/tty ) 2>/dev/null || die "no terminal for the confirmation; pass --confirm <account id>"
  printf 'DELETE %s (all remote bridges and their state) from account %s. Type the account id to continue: ' "$NAME" "$ACCOUNT" > /dev/tty
  read -r CONFIRM < /dev/tty
fi
[ "$CONFIRM" = "$ACCOUNT" ] || die "confirmation does not match the account id; nothing was deleted"
export CLOUDFLARE_ACCOUNT_ID="$ACCOUNT"
npx wrangler delete --name "$NAME" --force
# Deleting the Worker leaves the container application and images behind (C0).
for app in $(npx wrangler containers list 2>/dev/null | awk -v n="$NAME" '$0 ~ n {print $2}'); do
  npx wrangler containers delete "$app"
done
for img in $(npx wrangler containers images list 2>/dev/null | awk -v n="$NAME" '$0 ~ n {print $1":"$2}'); do
  npx wrangler containers images delete "$img"
done
echo "removed $NAME from account $ACCOUNT"
