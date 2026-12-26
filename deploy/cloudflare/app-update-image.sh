#!/bin/sh
# Apps & Scripts entry for update-image.sh (.ninjy/apps/cloud-bridge.json, script
# update-image). Inputs arrive as INPUT_* and the hub key as the stored secret
# CLOUD_BRIDGE_HUB_KEY; nothing is prompted. The run itself is the confirmation, and
# dry_run defaults to true.
set -eu
cd "$(dirname "$0")"
die() { echo "app-update-image.sh: $*" >&2; exit 2; }
# A bridge service may start with a minimal PATH: add the usual tool locations.
for d in /opt/homebrew/bin /usr/local/bin; do [ -d "$d" ] && PATH="$d:$PATH"; done
export PATH
VERSION="${INPUT_VERSION:-}"; ACCOUNT="${INPUT_ACCOUNT:-}"; OWNER="${INPUT_PROBE_OWNER:-}"
NAME="${INPUT_WORKER_NAME:-heimdall-remote-bridge}"; DRY="${INPUT_DRY_RUN:-true}"
[ -n "$VERSION" ] || die "input version is required"
[ -n "$ACCOUNT" ] || die "input account is required"
[ -n "$OWNER" ] || die "input probe_owner is required"
[ -n "${CLOUD_BRIDGE_HUB_KEY:-}" ] || die "stored secret CLOUD_BRIDGE_HUB_KEY is not set (ham-ctl app secret set <app> CLOUD_BRIDGE_HUB_KEY --value-file <hub.key>)"
case "$DRY" in true|false) ;; *) die "input dry_run must be true or false" ;; esac

# The hub key goes to update-image.sh as a file readable only by us, removed on exit.
KEYDIR=$(mktemp -d "${TMPDIR:-/tmp}/cloud-bridge-key.XXXXXX")
trap 'rm -rf "$KEYDIR"' EXIT
( umask 077; printf '%s\n' "$CLOUD_BRIDGE_HUB_KEY" > "$KEYDIR/hub.key" )

set -- --version "$VERSION" --account "$ACCOUNT" --probe-owner "$OWNER" --name "$NAME" --hub-key-file "$KEYDIR/hub.key"
if [ "$DRY" = true ]; then ./update-image.sh "$@" --dry-run
else ./update-image.sh "$@" --confirm "$ACCOUNT"; fi
