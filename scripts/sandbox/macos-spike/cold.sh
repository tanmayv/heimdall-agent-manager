#!/bin/bash
# Cold timings under the launchd supervisor: VM stopped -> job submitted ->
# first successful ssh -> first hardened box start+exit after boot.
set -u
D=$(cd "$(dirname "$0")" && pwd); LABEL=ai.heimdall.spike.podman-vm
IMAGE=${SPIKE_IMAGE:-localhost/ham-sandbox:m15r1}
ms() { python3 -c 'import time;print(int(time.time()*1000))'; }
launchctl remove $LABEL 2>/dev/null; podman machine stop >/dev/null 2>&1
# A start issued while the previous gvproxy/krunkit are still exiting fails
# ("unable to clean up gvproxy: process has not ended") and rolls back, so
# wait for both to be gone first (MR2 supervisor rule).
w0=$(ms); while pgrep -f "gvproxy|krunkit" >/dev/null; do sleep 0.2; done
echo "helpers gone after stop: $(( $(ms)-w0 )) ms"
echo "state before: $(podman machine inspect --format '{{.State}}')"
t0=$(ms); launchctl submit -l $LABEL -- /bin/bash "$D/vm-supervise.sh"
deadline=$((t0+120000))
until "$D/sshvm.sh" true >/dev/null 2>&1; do
  [ "$(ms)" -gt "$deadline" ] && { echo "FAIL: no ssh within 120 s"; exit 1; }
  sleep 0.2
done; t1=$(ms)
"$D/sshvm.sh" "podman run --rm --network none --read-only --cap-drop=all --security-opt no-new-privileges --userns=keep-id $IMAGE true" >/dev/null 2>&1; rc=$?; t2=$(ms)
echo "submit -> first ssh ok: $((t1-t0)) ms"
echo "first box after boot (ssh + podman run hardened, exit $rc): $((t2-t1)) ms"
echo "submit -> first box done: $((t2-t0)) ms"
