#!/usr/bin/env bash
# C3.5 local harness: the remote-bridge image in podman against a local hub and a fake
# Worker state server, started the way the Worker's Durable Object starts it
# (deploy/cloudflare/src/core/bridge.ts containerEnv: HEIMDALL_* only, remote-entry as
# PID 1 and root, a fresh state token / boot token / start id per start, the per-owner
# state secret, HEIMDALL_PAIR_* on the enrolment start only).
#
#   scripts/remote-bridge/local-run.sh <command>
#
#   build      build-bundle.sh --harness, then the image (localhost/heimdall-remote-bridge:c35)
#   up         start the local hub (scripts/local-hub.sh --name c35, seed approver, no UI)
#              and the fake state server (fake-worker-state.mjs)
#   enrol      first start: draw S like the browser, start the container with PAIR_*,
#              approve and pin with the seed approver (remote-approver.mjs), wait for
#              the hello of the re-executed bridge
#   start      a later start (no PAIR_*): restore + vault-wrap unlock, no device online
#   stop       pm stop (SIGTERM, 30 s like the DO's drain deadline): drain, save, exit
#   test       the plan 3.5 named tests in order (fresh state); writes .run/results.json
#   down       stop the container, the state server and the hub
#
# Needs podman (machine started), node, python3, the Odin toolchain for build, and the
# hub binaries in .run/bin (ham-hub, ham-dev-proxy, built for this host). Everything it
# writes is under scripts/remote-bridge/.run (gitignored). The container reaches the
# hub and the state server through host.containers.internal.
#
# The kernel keyring (the bridge keeps the unlocked vault keyring in @u, as uid 1000):
#   - podman's default seccomp profile refuses add_key (ENOSYS), so the container runs
#     with that profile plus add_key (.run/seccomp-keyring.json);
#   - with SELinux (Fedora CoreOS in the podman machine), every container gets its own
#     MCS label, and the per-uid user keyring is a kernel object that outlives the
#     container: the first container to touch _uid.1000 labels it, and every later one
#     gets ENOKEY on @u. The harness runs with --security-opt label=disable.
# C35_PODMAN_CONNECTION picks a podman connection (default: the default one).
set -euo pipefail
here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
root=$(cd -- "$here/../.." && pwd -P)
run=$here/.run
mkdir -p "$run"
IMAGE=${C35_IMAGE:-localhost/heimdall-remote-bridge:c35}
CTR=c35-bridge
HUB_PORT=18381 PROXY_PORT=18380 OIDC_PORT=18390 STATE_PORT=18391
HOST=host.containers.internal
export HEIMDALL_LOCAL_STATE_ROOT=$run/local-state
export PATH=$HOME/.cache/heimdall-ci/nats-server:$HOME/.cache/heimdall-ci/odin:$PATH
hubdir=$HEIMDALL_LOCAL_STATE_ROOT/hubs/c35
pm() { if [[ -n ${C35_PODMAN_CONNECTION:-} ]]; then podman -c "$C35_PODMAN_CONNECTION" "$@"; else podman "$@"; fi; }
log() { printf '[local-run %s] %s\n' "$(date +%H:%M:%S)" "$*" >&2; }
die() { log "ERROR: $*"; exit 1; }
now_ms() { python3 -c 'import time; print(int(time.time()*1000))'; }
node_ts() { (cd "$root" && node --import ./tests/helpers/vaultEndpointHarness.ts "$@"); }

seccomp() {
	[[ -s $run/seccomp-keyring.json ]] && return 0
	if podman machine inspect >/dev/null 2>&1; then
		podman machine ssh cat /usr/share/containers/seccomp.json > "$run/seccomp-default.json"
	else
		cp /usr/share/containers/seccomp.json "$run/seccomp-default.json"
	fi
	python3 -I -c 'import json,sys
d=json.load(open(sys.argv[1]))
d["syscalls"].append({"names":["add_key"],"action":"SCMP_ACT_ALLOW","args":[],"comment":"heimdall: the vault keyring lives in the kernel user keyring"})
json.dump(d,open(sys.argv[2],"w"))' "$run/seccomp-default.json" "$run/seccomp-keyring.json"
}

cmd_build() {
	bash "$here/build-bundle.sh" --harness
	pm build -t "$IMAGE" "$here"
}

cmd_up() {
	[[ -x $run/bin/ham-hub && -x $run/bin/ham-dev-proxy ]] || die "build ham-hub and ham-dev-proxy into $run/bin first"
	"$root/scripts/local-hub.sh" start --name c35 --bin-dir "$run/bin" --no-ui \
		--hub-port $HUB_PORT --proxy-port $PROXY_PORT --oidc-port $OIDC_PORT --plan hobbyist
	owner=$(HEIMDALL_LOCAL_UI_ORIGIN=http://127.0.0.1:15173 node_ts "$here/remote-approver.mjs" owner --api http://127.0.0.1:$PROXY_PORT)
	echo "$owner" > "$run/owner"
	[[ -s $run/state-secret ]] || (umask 077; openssl rand -hex 32 > "$run/state-secret")
	(umask 077; openssl rand -hex 32 > "$run/state-token")
	if ! curl -s -o /dev/null "http://127.0.0.1:$STATE_PORT/"; then
		nohup node "$here/fake-worker-state.mjs" --port $STATE_PORT --owner "$owner" --token-file "$run/state-token" \
			--dir "$run/state" > "$run/state-server.log" 2>&1 &
		echo $! > "$run/state-server.pid"
		for _ in $(seq 50); do curl -s -o /dev/null "http://127.0.0.1:$STATE_PORT/" && break; sleep 0.1; done
	fi
	log "hub up (owner $owner), state server on :$STATE_PORT"
}

# container_start [pairing.json]: one start, as the DO does it. Prints the start time (ms).
container_start() {
	local pairing=${1:-} owner env
	owner=$(cat "$run/owner")
	pm rm -f "$CTR" >/dev/null 2>&1 || true
	(umask 077; openssl rand -hex 32 > "$run/state-token")
	env=$run/start.env
	(umask 077; {
		echo "HEIMDALL_REMOTE_OWNER=$owner"
		echo "HEIMDALL_HUB_URL=http://$HOST:$HUB_PORT"
		echo "HEIMDALL_STATE_URL=http://$HOST:$STATE_PORT/v1/c/$owner/state"
		echo "HEIMDALL_STATE_TOKEN=$(cat "$run/state-token")"
		echo "HEIMDALL_BOOT_TOKEN=$(openssl rand -hex 32)"
		echo "HEIMDALL_START_ID=$(openssl rand -hex 16)"
		echo "HEIMDALL_STATE_SECRET=$(cat "$run/state-secret")"
		if [[ -n $pairing ]]; then
			python3 -I -c 'import json,sys; p=json.load(open(sys.argv[1])); print("HEIMDALL_PAIR_CODE="+p["code"]); print("HEIMDALL_PAIR_SALT="+p["pairSalt"])' "$pairing"
		fi
	} > "$env")
	seccomp
	local t0; t0=$(now_ms)
	pm run -d --name "$CTR" --security-opt "seccomp=$run/seccomp-keyring.json" --security-opt label=disable --stop-timeout 30 \
		--env-file "$env" "$IMAGE" >/dev/null
	rm -f "$env"
	echo "$t0"
}

# wait_ready <t0> <timeout s> [n]: until the bridge has said n times (default 1) that its
# hub runtime is ready (hello accepted); prints the elapsed ms. An enrolment start says
# it twice: the enrol-only runtime, then the re-executed bridge after its restore.
wait_ready() {
	local t0=$1 limit=$2 n=${3:-1} start; start=$(date +%s)
	until (( $(pm logs "$CTR" 2>&1 | grep -c 'bridge hub runtime ready' || true) >= n )); do
		if ! pm container exists "$CTR" || [[ $(pm inspect -f '{{.State.Running}}' "$CTR") != true ]]; then
			pm logs "$CTR" 2>&1 | tail -30 >&2; die "the container exited before its hello"
		fi
		(( $(date +%s) - start > limit )) && { pm logs "$CTR" 2>&1 | tail -30 >&2; die "no hello within ${limit}s"; }
		sleep 0.1
	done
	echo $(( $(now_ms) - t0 ))
}

cmd_enrol() {
	node_ts "$here/remote-approver.mjs" draw --hub-origin "http://$HOST:$HUB_PORT" --out "$run/pairing.json" >&2
	local t0; t0=$(container_start "$run/pairing.json")
	HEIMDALL_LOCAL_UI_ORIGIN=http://127.0.0.1:15173 node_ts "$here/remote-approver.mjs" approve \
		--api "http://127.0.0.1:$PROXY_PORT" --key "$hubdir/approver/device.json" --pairing "$run/pairing.json" --label c35-cloud >&2
	rm -f "$run/pairing.json"
	local ms; ms=$(wait_ready "$t0" 180 2)
	log "enrolment start: hello after ${ms} ms (includes the approval)"
	echo "$ms"
}

cmd_start() {
	local t0 ms; t0=$(container_start)
	ms=$(wait_ready "$t0" 120)
	log "start: hello after ${ms} ms"
	echo "$ms"
}

cmd_stop() {
	local t0 code; t0=$(now_ms)
	pm stop -t 30 "$CTR" >/dev/null
	code=$(pm inspect -f '{{.State.ExitCode}}' "$CTR")
	local ms=$(( $(now_ms) - t0 ))
	log "stop: exit $code after ${ms} ms"
	echo "$code $ms"
}

cmd_down() {
	pm rm -f "$CTR" >/dev/null 2>&1 || true
	[[ -s $run/state-server.pid ]] && kill "$(cat "$run/state-server.pid")" 2>/dev/null || true
	rm -f "$run/state-server.pid"
	"$root/scripts/local-hub.sh" stop --name c35 || true
}

case ${1:-} in
	build) cmd_build ;;
	up) cmd_up ;;
	enrol) cmd_enrol ;;
	start) cmd_start ;;
	stop) cmd_stop ;;
	down) cmd_down ;;
	test) bash "$here/local-tests.sh" ;;
	*) sed -n '2,30p' "${BASH_SOURCE[0]}"; exit 2 ;;
esac
