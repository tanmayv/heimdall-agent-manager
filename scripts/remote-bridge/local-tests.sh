#!/usr/bin/env bash
# The plan 3.5 named tests against the local harness (local-run.sh), from a fresh hub
# and empty state, in order. Results in .run/results.json, on stdout, and in the
# "Latest automated run" section of RESULTS.md (rewritten on every run).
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
#   claude home has onboarding and trust after every boot (plan 3.3; box's home since C3.5)
#                                                every start: no "could not be prepared" in
#                                                the log; /home/box/.claude.json is box's
#                                                (uid 1001), onboarding done, box's home and
#                                                the agents dir trusted; the bridge's
#                                                /home/heimdall/.claude.json does not exist
#
# The image's /opt/heimdall/BUNDLE line (build-bundle.sh: the source commit, +dirty for
# an uncommitted tree) is recorded with the results.
set -euo pipefail
here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
# shellcheck source=lib.sh
source "$here/lib.sh"
run=$here/.run
lr() { bash "$here/local-run.sh" "$@"; }
pass=() fail=()
ok() { pass+=("$1"); echo "PASS: $1"; }
ko() { fail+=("$1"); echo "FAIL: $1"; }
db() { sqlite3 -readonly "$run/local-state/hubs/c35/hub.db" "$1"; }
puts() { python3 -I -c 'import json,sys; print(sum(1 for l in open(sys.argv[1]) if json.loads(l)["op"]=="put" and json.loads(l)["status"]==200))' "$run/state/events.jsonl"; }
# claude_home_ok <start log>: the provider-home chain (helper -> box -> ham-bridge claude-home).
claude_home_ok() {
	[[ $1 != *"could not be prepared"* ]] || return 1
	[[ $(pm exec c35-bridge stat -c %u /home/box/.claude.json) == 1001 ]] || return 1
	! pm exec c35-bridge test -e /home/heimdall/.claude.json || return 1
	pm exec c35-bridge cat /home/box/.claude.json | python3 -I -c '
import json,sys
d=json.load(sys.stdin); p=d.get("projects",{})
sys.exit(0 if d.get("hasCompletedOnboarding") is True and all(p.get(r,{}).get("hasTrustDialogAccepted") is True for r in ("/home/box","/run/heimdall/agents")) else 1)'
}

lr down >/dev/null 2>&1 || true
rm -rf "$run/local-state" "$run/state" "$run/owner"
bundle=$(pm run --rm --entrypoint cat "${C35_IMAGE:-localhost/heimdall-remote-bridge:c35}" /opt/heimdall/BUNDLE)
echo "image bundle: $bundle"
lr up >/dev/null
enrol_ms=$(lr enrol)
before=$(puts)
read -r code1 stop1_ms < <(lr stop)
drain1=$(pm logs c35-bridge 2>&1 | grep -o 'drained in [0-9.]* s.*' | tail -1)
after=$(puts)
if [[ $code1 == 0 && $stop1_ms -lt 30000 && $after -gt $before && $drain1 == *"state saved true"* ]]; then ok "podman stop drains, saves and exits 0 inside the deadline (enrolled start)"; else ko "podman stop (enrolled start): exit $code1, ${stop1_ms} ms, puts $before->$after, $drain1"; fi

boots=() stops=() drains=()
for i in 1 2 3; do
	ms=$(lr start); boots+=("$ms")
	logs=$(pm logs c35-bridge 2>&1)
	vault=$(db "select status||'/'||vault_status from bridges")
	if [[ $logs == *"vault unlocked from the standing wrap"* && $logs != *keystore_unavailable* && $vault == "online/unlocked" ]]; then
		ok "stop/start unlocks with no device online (start $i: ${ms} ms to hello, hub $vault)"
	else
		ko "stop/start unlock (start $i): hub $vault"
	fi
	if (( i == 1 )); then
		# The UI's model refresh (provider_models_discover): under uid separation the
		# bridge runs no provider CLI for it (C3.5b), so the bridge's home stays clean.
		m=$(lr models 2>&1 || true); echo "models refresh: $m"
		logs=$(pm logs c35-bridge 2>&1)
	fi
	if claude_home_ok "$logs"; then
		ok "claude home has onboarding and trust after every boot (start $i: /home/box/.claude.json uid 1001; no /home/heimdall/.claude.json)"
	else
		ko "claude home has onboarding and trust after every boot (start $i)"
	fi
	before=$(puts)
	read -r code ms2 < <(lr stop); stops+=("$ms2")
	d=$(pm logs c35-bridge 2>&1 | grep -o 'drained in [0-9.]* s' | tail -1); drains+=("${d#drained in }")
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
lines=$(printf 'PASS: %s\n' "${pass[@]}"; if ((${#fail[@]})); then printf 'FAIL: %s\n' "${fail[@]}"; fi)
python3 -I "$here/record-results.py" "$run/results.json" "$here/RESULTS.md" "$bundle" "$enrol_ms" "${boots[*]}" "${stops[*]}" "${drains[*]}" "$sizes" "${#pass[@]}" "${#fail[@]}" "$lines"
lr down >/dev/null 2>&1 || true
echo "bundle $bundle: passed ${#pass[@]}, failed ${#fail[@]}"
[[ ${#fail[@]} == 0 ]]
