#!/usr/bin/env bash
# C3.5 local harness: the remote-bridge image in podman against a local hub and a fake
# Worker state server, started the way the Worker's Durable Object starts it
# (deploy/cloudflare/src/core/bridge.ts containerEnv: HEIMDALL_* only, remote-entry as
# PID 1 and root, a fresh state token / boot token / start id per start, the per-owner
# state secret, HEIMDALL_PAIR_* on the enrolment start only).
#
#   scripts/remote-bridge/local-run.sh <command>
#
#   build      build-bundle.sh, then the image (localhost/heimdall-remote-bridge:c35) for the
#              podman machine's own architecture (C35_PLATFORM=linux/amd64 to override)
#   up         start the local hub (scripts/local-hub.sh --name c35, seed approver, no UI)
#              and the fake state server (fake-worker-state.mjs)
#   enrol      first start: draw S like the browser, start the container with PAIR_*,
#              approve and pin with the seed approver (remote-approver.mjs), wait for
#              the hello of the re-executed bridge
#   start      a later start (no PAIR_*): restore + vault-wrap unlock, no device online
#   stop       pm stop (SIGTERM, 30 s like the DO's drain deadline): drain, save, exit
#   test       the plan 3.5 named tests in order (fresh state); writes .run/results.json
#   test-repeat N   `test` N times in a row (default 5), each from a fresh hub; prints one
#              line per run and exits non-zero if any run failed (.run/repeat-<i>.log)
#   models     the UI's model refresh on the running bridge (provider_models_discover)
#   ceremony   C6.2: a fresh hub with a throwaway enrol-ticket key (.run/ticket-key.pem)
#              and the REAL Worker code under node (local-worker.mjs, podman as the
#              container), then the Enable ceremony tests (ceremony-e2e.mjs: the panel's
#              own ceremony code as the browser), then down. Results in
#              .run/ceremony-results.json, panel states in .run/ceremony-states.json
#   down       stop the container, the state server, the local Worker and the hub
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
# shellcheck source=lib.sh
source "$here/lib.sh"
root=$(cd -- "$here/../.." && pwd -P)
run=$here/.run
mkdir -p "$run"
IMAGE=${C35_IMAGE:-localhost/heimdall-remote-bridge:c35}
CTR=c35-bridge
HUB_PORT=18381 PROXY_PORT=18380 OIDC_PORT=18390 STATE_PORT=18391 WORKER_PORT=18392
UI_ORIGIN=http://127.0.0.1:15173
HOST=host.containers.internal
export HEIMDALL_LOCAL_STATE_ROOT=$run/local-state
export PATH=$HOME/.cache/heimdall-ci/nats-server:$HOME/.cache/heimdall-ci/odin:$PATH
hubdir=$HEIMDALL_LOCAL_STATE_ROOT/hubs/c35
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
	bash "$here/build-bundle.sh"
	local platform; platform=$(c35_platform)
	log "building $IMAGE for $platform"
	pm build --platform "$platform" -t "$IMAGE" "$here"
	local arch; arch=$(pm image inspect "$IMAGE" --format '{{.Os}}/{{.Architecture}}')
	[[ $arch == "$platform" ]] || die "built $IMAGE as $arch, expected $platform"
}

# remote_keys: throwaway keys of this local run (gitignored .run, 0600): the hub's
# enrol-ticket signing key (PKCS#8 PEM), the hub's Worker key, the Worker's STATE_KEY.
remote_keys() {
	(umask 077
	[[ -s $run/ticket-key.pem ]] || openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 -out "$run/ticket-key.pem" 2>/dev/null
	[[ -s $run/worker-key ]] || openssl rand -hex 32 > "$run/worker-key"
	[[ -s $run/worker-state-key ]] || openssl rand -hex 32 > "$run/worker-state-key")
}

cmd_up() {
	[[ -x $run/bin/ham-hub && -x $run/bin/ham-dev-proxy ]] || die "build ham-hub and ham-dev-proxy into $run/bin first"
	# C6.1: a remote approval commits only inside an Enable (the enrolment marker), and
	# Enable needs a configured Worker: the fake state server answers its destroy.
	remote_keys
	HEIMDALL_LOCAL_REMOTE_WORKER_URL="http://127.0.0.1:$STATE_PORT" HEIMDALL_LOCAL_REMOTE_WORKER_KEY_FILE="$run/worker-key" \
	HEIMDALL_LOCAL_REMOTE_TICKET_KEY_FILE="$run/ticket-key.pem" \
	"$root/scripts/local-hub.sh" start --name c35 --bin-dir "$run/bin" --no-ui \
		--hub-port $HUB_PORT --proxy-port $PROXY_PORT --oidc-port $OIDC_PORT --plan hobbyist
	owner=$(HEIMDALL_LOCAL_UI_ORIGIN=http://127.0.0.1:15173 node_ts "$here/remote-approver.mjs" owner --api http://127.0.0.1:$PROXY_PORT)
	echo "$owner" > "$run/owner"
	# C6.1 (REQ-CLD-13): a cloud bridge is approved only with a current recovery key.
	HEIMDALL_LOCAL_UI_ORIGIN=$UI_ORIGIN node_ts "$here/remote-approver.mjs" recovery --api http://127.0.0.1:$PROXY_PORT --key "$hubdir/approver/device.json" >&2
	[[ -s $run/state-secret ]] || (umask 077; openssl rand -hex 32 > "$run/state-secret")
	(umask 077; openssl rand -hex 32 > "$run/state-token")
	if ! curl -s -o /dev/null "http://127.0.0.1:$STATE_PORT/"; then
		nohup node "$here/fake-worker-state.mjs" --port $STATE_PORT --owner "$owner" --token-file "$run/state-token" \
			--dir "$run/state" --hub-key-file "$run/worker-key" > "$run/state-server.log" 2>&1 &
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
	HEIMDALL_LOCAL_UI_ORIGIN=$UI_ORIGIN node_ts "$here/remote-approver.mjs" enable --api "http://127.0.0.1:$PROXY_PORT" >&2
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

# C6.2: the hub with a cloud bridge service, and the Worker's own code serving it.
cmd_ceremony_up() {
	[[ -x $run/bin/ham-hub && -x $run/bin/ham-dev-proxy ]] || die "build ham-hub and ham-dev-proxy into $run/bin first"
	remote_keys
	seccomp
	: > "$run/worker-events.jsonl"
	nohup node --import "$root/tests/helpers/vaultEndpointHarness.ts" "$here/local-worker.mjs" --port $WORKER_PORT \
		--worker-origin "http://127.0.0.1:$WORKER_PORT" --container-origin "http://$HOST:$WORKER_PORT" --hub-url "http://$HOST:$HUB_PORT" \
		--hub-key-file "$run/worker-key" --state-key-file "$run/worker-state-key" --ticket-key-file "$run/ticket-key.pem" \
		--ui-origins "$UI_ORIGIN" --image "$IMAGE" --name "$CTR" --seccomp "$run/seccomp-keyring.json" --run-dir "$run" \
		--log "$run/worker-events.jsonl" > "$run/worker.log" 2>&1 &
	echo $! > "$run/worker.pid"
	for _ in $(seq 100); do curl -s -o /dev/null "http://127.0.0.1:$WORKER_PORT/" && break; sleep 0.1; done
	HEIMDALL_LOCAL_REMOTE_WORKER_URL="http://127.0.0.1:$WORKER_PORT" HEIMDALL_LOCAL_REMOTE_WORKER_KEY_FILE="$run/worker-key" \
	HEIMDALL_LOCAL_REMOTE_TICKET_KEY_FILE="$run/ticket-key.pem" \
		"$root/scripts/local-hub.sh" start --name c35 --bin-dir "$run/bin" --no-ui \
		--hub-port $HUB_PORT --proxy-port $PROXY_PORT --oidc-port $OIDC_PORT --plan hobbyist
	HEIMDALL_LOCAL_UI_ORIGIN=$UI_ORIGIN node_ts "$here/remote-approver.mjs" recovery --api http://127.0.0.1:$PROXY_PORT --key "$hubdir/approver/device.json" >&2
	log "hub up with the local Worker on :$WORKER_PORT"
}

cmd_ceremony() {
	cmd_down >/dev/null 2>&1 || true
	rm -rf "$run/local-state" "$run/ceremony-states.json" "$run/ceremony-results.json"
	cmd_ceremony_up
	local rc=0
	(cd "$root" && C62_API="http://127.0.0.1:$PROXY_PORT" C62_UI_ORIGIN="$UI_ORIGIN" C62_WORKER="http://127.0.0.1:$WORKER_PORT" \
		C62_HUB_ORIGIN="http://$HOST:$HUB_PORT" C62_RUN="$run" C62_APPROVER_KEY="$hubdir/approver/device.json" C62_HUB_DIR="$hubdir" \
		C62_CONTAINER="$CTR" HEIMDALL_LOCAL_UI_ORIGIN="$UI_ORIGIN" \
		node --import ./tests/helpers/vaultEndpointHarness.ts --test --test-concurrency=1 "$here/ceremony-e2e.mjs") || rc=$?
	cmd_down >/dev/null 2>&1 || true
	return $rc
}

cmd_down() {
	pm rm -f "$CTR" >/dev/null 2>&1 || true
	[[ -s $run/state-server.pid ]] && kill "$(cat "$run/state-server.pid")" 2>/dev/null || true
	rm -f "$run/state-server.pid"
	[[ -s $run/worker.pid ]] && kill "$(cat "$run/worker.pid")" 2>/dev/null || true
	rm -f "$run/worker.pid"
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
	test-repeat)
		n=${2:-5} failed=0
		for i in $(seq 1 "$n"); do
			if bash "$here/local-tests.sh" > "$run/repeat-$i.log" 2>&1; then r=ok; else r=FAILED; failed=1; fi
			echo "run $i/$n $r: $(grep -E '^bundle ' "$run/repeat-$i.log" | tail -1)"
		done
		exit $failed ;;
	models) HEIMDALL_LOCAL_UI_ORIGIN=${UI_ORIGIN:-http://127.0.0.1:15173} node_ts "$here/remote-approver.mjs" models --api "http://127.0.0.1:$PROXY_PORT" ;;
	ceremony) cmd_ceremony ;;
	*) sed -n '2,38p' "${BASH_SOURCE[0]}"; exit 2 ;;
esac
