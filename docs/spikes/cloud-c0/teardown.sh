#!/bin/sh
# C0 spike teardown: destroy running containers, delete the Worker (and its DO
# namespace, container application and secrets) and the pushed images.
set -u
CTL=${CTL:-$HOME/c0-bin/ctl.sh}  # spike control helper: curl with x-spike-key to /b/<id>/<op>
cd "$(dirname "$0")/worker"
# destroy + wipe (also deletes the stored provider token) each spike DO via the hub-only control route
for id in ${SPIKE_IDS:-u1 u2 u3 u4 r1 r2}; do "$CTL" "$id" destroy '{}' >/dev/null 2>&1; "$CTL" "$id" wipe '{}' >/dev/null 2>&1; done
npx wrangler delete --name ham-c0-spike --force 2>&1 | tail -3
# Deleting the Worker leaves the container application behind; delete it explicitly.
for app in $(npx wrangler containers list 2>/dev/null | awk '/ham-c0-spike/ {print $2}'); do npx wrangler containers delete "$app" 2>&1 | tail -1; done
npx wrangler containers list 2>&1 | tail -3
for img in $(npx wrangler containers images list 2>/dev/null | awk '/ham-c0-spike/ {print $1":"$2}'); do
  npx wrangler containers images delete "$img" 2>&1 | tail -1
done
npx wrangler containers images list 2>&1 | tail -5
