#!/bin/bash
# Spike-only VM supervisor: keep podman-machine-default's processes in a long-lived job.
export PATH=/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin
mkdir -p "$HOME/.cache/macos-spike"
podman machine start podman-machine-default --no-info >>"$HOME/.cache/macos-spike/vm.log" 2>&1
while [ "$(podman machine inspect --format '{{.State}}' podman-machine-default 2>/dev/null)" = "running" ]; do sleep 20; done
echo "$(date) vm no longer running" >>"$HOME/.cache/macos-spike/vm.log"
