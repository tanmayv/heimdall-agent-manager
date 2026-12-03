#!/usr/bin/env bash
# The Hub's app DB must go through the routing and telemetry wrappers.
set -euo pipefail

check_raw_bindings() {
	local root="$1"
	local file line body matches failed=0
	matches=$(
		cd -- "$root" || exit 2
		grep -nRE --include='*.odin' '(^|[^[:alnum:]_])sqlite3_(open(_v2)?|prepare_v2|exec|step|finalize|reset|mutex_enter)_raw([^[:alnum:]_]|$)|link_name[[:space:]]*=[[:space:]]*"sqlite3_(open(_v2)?|prepare_v2|exec|step|finalize|reset|mutex_enter)"' src/hub tests
	) || { [[ $? -eq 1 ]] || return 2; }
	[[ -n $matches ]] || return 0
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

# Repositories use top-level named proc declarations. Scan whole procedures so
# formatting and helper names do not affect detection. Do not scan comments,
# SQL strings, or the deliberately synthetic scopes in Odin tests.
check_repository_lock_order() (
	cd -- "$1" || exit 2
	shopt -s nullglob
	local file
	local -a sources=()
	for file in src/hub/repository/sqlite/*.odin; do
		[[ $file == *_test.odin ]] || sources+=("$file")
	done
	(("${#sources[@]}")) || exit 2
	awk '
	function code_only(line,    i, c, pair, out) {
		for (i = 1; i <= length(line); i++) {
			c = substr(line, i, 1)
			pair = substr(line, i, 2)
			if (quote != "") {
				if (quote != "\x60" && c == "\\") i++
				else if (c == quote) quote = ""
			} else if (pair == "/*") {
				block++
				out = out " "
				i++
			} else if (block) {
				if (pair == "*/") { block--; i++ }
			} else if (pair == "//") {
				break
			} else if (c == "\"" || c == "\x27" || c == "\x60") {
				quote = c
				out = out " "
			} else {
				out = out c
			}
		}
		return out
	}
	function finish(    enter, guard, lock_at, message) {
		if (!name || !match(body, /(^|[^[:alnum:]_])(sync[[:space:]]*\.[[:space:]]*(mutex_lock|mutex_try_lock|lock|try_lock)|dbt[[:space:]]*\.[[:space:]]*timed_lock)[[:space:]]*\(/)) return
		lock_at = RSTART
		enter = "(^|[^[:alnum:]_])tx_repository_enter[[:space:]]*\\("
		if (!match(body, enter)) return
		guard = substr(body, RSTART + RLENGTH)
		# Textual order cannot tell which scope is active across branches.
		if (guard ~ enter) {
			message = "must use a single tx_repository_enter(.Write) scope when locking a repository mutex"
		} else if (RSTART >= lock_at || guard !~ /^[[:space:]]*\.Write[[:space:]]*[,)]/) {
			message = "must call tx_repository_enter(.Write) before locking a repository mutex"
		} else {
			return
		}
		printf "%s:%d: %s %s\n", file, start, name, message > "/dev/stderr"
		bad = 1
	}
	FNR == 1 {
		finish()
		file = FILENAME
		name = body = quote = ""
		block = 0
	}
	{
		line = code_only($0)
		if (line ~ /^[[:alpha:]_][[:alnum:]_]*[[:blank:]]*::[[:blank:]]*proc([^[:alnum:]_]|$)/) {
			finish()
			match(line, /^[[:alpha:]_][[:alnum:]_]*/)
			name = substr(line, RSTART, RLENGTH)
			start = FNR
			body = ""
		}
		if (name) body = body "\n" line
	}
	END { finish(); exit bad }
	' "${sources[@]}"
)

check_all() {
	local result=0 status=0
	check_raw_bindings "$1" || result=$?
	check_repository_lock_order "$1" || status=$?
	if (( status > result )); then result=$status; fi
	return "$result"
}

expect_violation() {
	local status=0
	check_all "$1" || status=$?
	if [[ $status -ne 1 ]]; then
		printf 'check-sqlite-boundary: expected violation for %s, got status %s\n' "$2" "$status" >&2
		exit 1
	fi
}

if [[ ${1:-} == --self-test ]]; then
	fixture=$(mktemp -d)
	trap 'rm -rf -- "$fixture"' EXIT
	repo="$fixture/src/hub/repository/sqlite"
	mkdir -p "$repo" "$fixture/tests"
	printf 'sqlite3_prepare_v2_raw(db, sql, -1, &stmt, nil)\n' > "$repo/sqlite_metrics.odin"
	cat > "$repo/good.odin" <<'EOF'
ok_writer :: proc() {
	guard := tx_repository_enter(.Write)
	defer tx_repository_leave(guard)
	sync.lock(&impl.mutex)
}
ok_dedicated :: proc() {
	sync.mutex_lock(&repo_mutex)
}
ok_read :: proc() {
	guard := tx_repository_enter()
	// sync.lock(&ignored)
	sql := `
sync.lock(&ignored)
`
}
EOF
	check_all "$fixture"
	probe="$repo/deliberate_bypass.odin"
	for name in sqlite3_open_raw sqlite3_prepare_v2_raw sqlite3_exec_raw sqlite3_mutex_enter_raw; do
		printf '%s()\n' "$name" > "$probe"
		expect_violation "$fixture" "$name"
	done
	for lock in 'sync.mutex_lock(&impl.mutex)' 'sync.lock(&package_repo_mutex)' 'dbt.timed_lock(&impl.mutex, .Vault)' 'dbt.timed_lock(&impl.commit.mutex, .Enroll)'; do
		cat > "$probe" <<EOF
bad_writer :: proc() {
	// tx_repository_enter(.Write)
	guard := tx_repository_enter(
	)
	defer tx_repository_leave(guard)
	$lock
}
EOF
		expect_violation "$fixture" "$lock"
	done
	cat > "$probe" <<'EOF'
wrong_order :: proc() {
	sync.mutex_lock(&repo_mutex)
	guard := tx_repository_enter(.Write)
}
EOF
	expect_violation "$fixture" 'gate acquired after repository mutex'
	cat > "$probe" <<'EOF'
branch_writer :: proc(skip: bool) {
	if skip {
		guard := tx_repository_enter(.Write)
		defer tx_repository_leave(guard)
		return
	}
	guard := tx_repository_enter()
	defer tx_repository_leave(guard)
	sync.mutex_lock(&impl.mutex)
}
EOF
	expect_violation "$fixture" 'automatic scope after a returning .Write branch'
	printf 'check-sqlite-boundary: all 4 raw bypasses and 6 lock-order violations detected\n'
else
	check_all "${1:-$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)}"
	printf 'check-sqlite-boundary: OK\n'
fi
