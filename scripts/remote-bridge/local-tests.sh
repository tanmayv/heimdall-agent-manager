#!/usr/bin/env bash
# The plan 3.5 named tests against the local harness (local-run.sh), from a fresh hub
# and empty state, in order. Results in .run/results.json (and on stdout).
#
#   cold boot to hello in a local container      a later start: podman run -> the bridge's
#                                                hello accepted ("bridge hub runtime ready")
#   stop/start unlocks with no device online     after the drain, a new start (new state
#                                                token, boot token, start id; no browser, the
#                                                approver is not running) restores and
#                                                unlocks from the standing wrap; the hub
#                                                shows the bridge online and unlocked
#   clone a test repo on the first lease         image-tests.sh (in the image, see there)
#   podman stop drains, saves and exits 0 inside the deadline
#                                                exit code 0, the drain line, a new
#                                                generation saved, under 30 s
#   blob size recorded                           the bytes of every PUT the state server took
set -euo pipefail
here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
run=$here/.run
lr() { bash "$here/local-run.sh" "$@"; }
pass=() fail=()
ok() { pass+=("$1"); echo "PASS: $1"; }
ko() { fail+=("$1"); echo "FAIL: $1"; }
db() { sqlite3 -readonly "$run/local-state/hubs/c35/hub.db" "$1"; }
puts() { python3 -I -c 'import json,sys; print(sum(1 for l in open(sys.argv[1]) if json.loads(l)["op"]=="put" and json.loads(l)["status"]==200))' "$run/state/events.jsonl"; }

lr down >/dev/null 2>&1 || true
rm -rf "$run/local-state" "$run/state" "$run/owner"
lr up >/dev/null
enrol_ms=$(lr enrol)
before=$(puts)
read -r code1 stop1_ms < <(lr stop)
drain1=$(podman logs c35-bridge 2>&1 | grep -o 'drained in [0-9.]* s.*' | tail -1)
after=$(puts)
if [[ $code1 == 0 && $stop1_ms -lt 30000 && $after -gt $before && $drain1 == *"state saved true"* ]]; then ok "podman stop drains, saves and exits 0 inside the deadline (enrolled start)"; else ko "podman stop (enrolled start): exit $code1, ${stop1_ms} ms, puts $before->$after, $drain1"; fi

boots=() stops=() drains=()
for i in 1 2 3; do
	ms=$(lr start); boots+=("$ms")
	logs=$(podman logs c35-bridge 2>&1)
	vault=$(db "select status||'/'||vault_status from bridges")
	if [[ $logs == *"vault unlocked from the standing wrap"* && $logs != *keystore_unavailable* && $vault == "online/unlocked" ]]; then
		ok "stop/start unlocks with no device online (start $i: ${ms} ms to hello, hub $vault)"
	else
		ko "stop/start unlock (start $i): hub $vault"
	fi
	before=$(puts)
	read -r code ms2 < <(lr stop); stops+=("$ms2")
	d=$(podman logs c35-bridge 2>&1 | grep -o 'drained in [0-9.]* s' | tail -1); drains+=("${d#drained in }")
	after=$(puts)
	if [[ $code == 0 && $ms2 -lt 30000 && $after -gt $before ]]; then ok "podman stop drains, saves and exits 0 inside the deadline (start $i: ${ms2} ms, $d)"; else ko "podman stop (start $i): exit $code, ${ms2} ms"; fi
done
ok "cold boot to hello in a local container: ${boots[*]} ms (enrolment start incl. approval: ${enrol_ms} ms)"

if out=$(bash "$here/image-tests.sh" 2>&1) && [[ $out == *"The test was successful"* ]]; then
	ok "clone a test repo on the first lease ($(grep -o 'clone on first lease: [0-9.]* s' <<< "$out"))"
else
	ko "clone a test repo on the first lease"; echo "$out" | tail -20
fi

sizes=$(python3 -I -c 'import json,sys; print(" ".join(str(json.loads(l)["bytes"]) for l in open(sys.argv[1]) if json.loads(l)["op"]=="put" and json.loads(l)["status"]==200))' "$run/state/events.jsonl")
ok "blob size recorded: PUT bytes in order: $sizes"
python3 -I - "$run/results.json" "$enrol_ms" "${boots[*]}" "${stops[*]}" "${drains[*]}" "$sizes" "${#fail[@]}" <<'EOF'
import json,sys
out,enrol,boots,stops,drains,sizes,fails=sys.argv[1:]
json.dump({"enrol_start_to_hello_ms":int(enrol),"cold_boot_to_hello_ms":[int(x) for x in boots.split()],
  "podman_stop_ms":[int(x) for x in stops.split()],"bridge_drain":drains.split("s")[:-1] if drains else [],
  "blob_put_bytes":[int(x) for x in sizes.split()],"failures":int(fails)},open(out,"w"),indent=1)
EOF
lr down >/dev/null 2>&1 || true
echo "passed ${#pass[@]}, failed ${#fail[@]}"
[[ ${#fail[@]} == 0 ]]
