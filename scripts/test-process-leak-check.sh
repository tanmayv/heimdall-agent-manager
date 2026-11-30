#!/usr/bin/env bash
# Run a command (usually a test suite) and report ham-hub / ham-bridge /
# ham-pty-host processes that it left running (REQ-TF-6).
#
#   scripts/test-process-leak-check.sh scripts/dev-odin.sh test src/bridge
#
# Processes are identified by pid and start time, so a pid reused during the
# run is still reported. Exit status: the command's own status when nothing
# leaked, 3 when new processes remain (they are listed, never killed: a live
# bridge's daemons must not be touched by tooling).
set -uo pipefail

if [[ $# -lt 1 ]]; then
  echo 'Usage: scripts/test-process-leak-check.sh <command> [args...]' >&2
  exit 2
fi

snapshot() {
  # pid, start time (seconds since boot, from /proc), full args.
  local pid stat start args argv0
  for dir in /proc/[0-9]*; do
    pid=${dir#/proc/}
    [[ -r "$dir/cmdline" ]] || continue
    # Match the program (argv[0]) only: a shell whose command text mentions a
    # ham-* binary is not one.
    argv0=$(tr '\0' '\n' <"$dir/cmdline" 2>/dev/null | head -n 1) || continue
    case "$(basename -- "$argv0" 2>/dev/null)" in
      ham-hub|ham-bridge|ham-pty-host) ;;
      *) continue ;;
    esac
    args=$(tr '\0' ' ' <"$dir/cmdline" 2>/dev/null) || continue
    [[ "$(stat -c %u "$dir" 2>/dev/null)" == "$(id -u)" ]] || continue
    stat=$(cat "$dir/stat" 2>/dev/null) || continue
    # Field 22 (starttime) follows the ")"-terminated comm field.
    start=$(awk '{print $20}' <<<"${stat##*) }")
    printf '%s %s %s\n' "$pid" "$start" "$args"
  done | sort
}

before=$(mktemp)
after=$(mktemp)
trap 'rm -f "$before" "$after"' EXIT

snapshot >"$before"
"$@"
status=$?
# Give detached children a moment to show up (or exit) after the suite ends.
sleep 1
snapshot >"$after"

leaked=$(comm -13 <(cut -d' ' -f1,2 "$before") <(cut -d' ' -f1,2 "$after"))
if [[ -z "$leaked" ]]; then
  echo "process-leak-check: no new ham-hub/ham-bridge/ham-pty-host processes"
  exit "$status"
fi
echo "process-leak-check: new processes left running after: $*" >&2
while read -r pid start; do
  grep -E "^$pid $start " "$after" >&2
done <<<"$leaked"
exit 3
