#!/bin/bash
# Direct ssh into the Podman VM with a real PTY (-tt). `podman machine ssh` gives
# no PTY for a command and leaves the remote process running when it is killed.
# SPIKE ONLY: host-key checking is off here. The product launch path carries a
# per-launch secret over this connection, so MR2 must pin the VM host key in a
# bridge-owned known_hosts and must not copy these options.
set -euo pipefail
VM=${HEIMDALL_PODMAN_MACHINE:-podman-machine-default}
read -r PORT USER_ ID < <(podman machine inspect "$VM" --format '{{.SSHConfig.Port}} {{.SSHConfig.RemoteUsername}} {{.SSHConfig.IdentityPath}}')
exec ssh -i "$ID" -p "$PORT" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -tt "$USER_@127.0.0.1" "$@"
