#!/bin/sh
# Heartbeat every BEAT_S seconds to $BEAT_URL/beat/$SPIKE_ID with the per-start token.
BOOT=$(date +%s)
# PID 1 ignores SIGTERM unless trapped; a remote bridge must exit on stop (probe 2 run 1 finding).
trap 'echo "SIGTERM after $(( $(date +%s) - BOOT ))s"; exit 0' TERM
N=0
while true; do
  N=$((N+1))
  UP=$(( $(date +%s) - BOOT ))
  MEM=$(awk '/MemAvailable/ {print $2}' /proc/meminfo)
  curl -s -m 5 -X POST -H "x-spike-token: $SPIKE_TOKEN" -H 'content-type: application/json' \
    -d "{\"n\":$N,\"uptime_s\":$UP,\"mem_avail_kb\":$MEM}" "$BEAT_URL/beat/$SPIKE_ID" >/dev/null || echo "beat $N failed"
  sleep "${BEAT_S:-5}" &
  wait $!
done
