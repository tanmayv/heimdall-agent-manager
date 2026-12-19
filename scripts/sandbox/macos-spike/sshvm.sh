#!/bin/bash
# Direct ssh into the Podman VM with a real PTY (-tt). `podman machine ssh` gives
# no PTY for a command and leaves the remote process running when it is killed.
set -euo pipefail
VM=${HEIMDALL_PODMAN_MACHINE:-podman-machine-default}
read -r PORT USER_ ID < <(podman machine inspect "$VM" --format '{{.SSHConfig.Port}} {{.SSHConfig.RemoteUsername}} {{.SSHConfig.IdentityPath}}')
exec ssh -i "$ID" -p "$PORT" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -tt "$USER_@127.0.0.1" "$@"
