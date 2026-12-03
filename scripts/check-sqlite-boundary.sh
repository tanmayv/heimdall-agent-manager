#!/usr/bin/env bash
# The Hub's app DB must go through the routing and telemetry wrappers.
set -euo pipefail

check() {
	local root="$1"
	local file line body matches failed=0
	matches=$(
		cd -- "$root" || exit 2
		grep -nRE --include='*.odin' '(^|[^[:alnum:]_])sqlite3_(open(_v2)?|prepare_v2|exec|step|finalize|reset|mutex_enter)_raw([^[:alnum:]_]|$)|link_name[[:space:]]*=[[:space:]]*"sqlite3_(open(_v2)?|prepare_v2|exec|step|finalize|reset|mutex_enter)"' src/hub tests
	) || { [[ $? -eq 1 ]] && return 0; return 2; }
	while IFS=: read -r file line body; do
		case "$file" in
			src/hub/repository/sqlite/conn.odin|src/hub/repository/sqlite/sqlite_metrics.odin|src/hub/repository/sqlite/db_telemetry.odin)
				continue ;;
		esac
		printf '%s:%s: use the SQLite wrapper, not a raw binding\n' "$file" "$line" >&2
		failed=1
	done <<< "$matches"
	return "$failed"
}

if [[ ${1:-} == --self-test ]]; then
	fixture=$(mktemp -d)
	trap 'rm -rf -- "$fixture"' EXIT
	mkdir -p "$fixture/src/hub/repository/sqlite" "$fixture/tests"
	printf 'sqlite3_prepare_v2_raw(db, sql, -1, &stmt, nil)\n' > "$fixture/src/hub/repository/sqlite/sqlite_metrics.odin"
	check "$fixture"
	for name in sqlite3_open_raw sqlite3_prepare_v2_raw sqlite3_exec_raw sqlite3_mutex_enter_raw; do
		printf '%s()\n' "$name" > "$fixture/src/hub/repository/sqlite/deliberate_bypass.odin"
		if check "$fixture"; then
			printf 'check-sqlite-boundary: missed %s\n' "$name" >&2
			exit 1
		fi
	done
	printf 'check-sqlite-boundary: all 4 deliberate bypasses detected\n'
else
	check "${1:-$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)}"
	printf 'check-sqlite-boundary: OK\n'
fi
