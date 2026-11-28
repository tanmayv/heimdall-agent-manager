#!/usr/bin/env bash
# Provider/transport branch lint (G9 in docs/adding-a-provider.md).
#
# Shared code must not branch on a provider name or a runtime transport name.
# Provider differences are descriptor data (src/contracts/provider_descriptor.odin,
# src/contracts/acp_provider.odin) or adapter methods (Agent_Runtime,
# ACP_Protocol_Driver, Hook_Adapter); transport differences are
# Runtime_Transport_Capabilities (Odin) or the transport traits in
# src/ui/api/runtimeTransport.ts (UI).
#
# Rules (comment-only lines are ignored):
#   provider-name   a string literal that is a registered provider id, alias,
#                   default binary or ACP runtime id, used in a comparison
#                   (== != === !==), a `case` label, a prefix/suffix/contains test
#                   (has_prefix, contains, startsWith, includes, ...) or a literal
#                   array tested with .includes/.indexOf. The names are read from
#                   the registry itself, so a new provider is covered at once.
#   transport-name  the literal "acp" or "pty" in the same positions: a
#                   comparison, a `case` label, a prefix/suffix/contains test
#                   (slice.contains, has_prefix, startsWith, includes, ...) or a
#                   literal array tested with .includes/.indexOf.
#
# Scope: Odin under src/ (not *_test.odin) and TypeScript under src/ui (not
# *.test.ts[x]). tests/ is out of scope.
#
# Blind spots (a line-based grep cannot see them; reviewers still apply G9, and
# --self-test pins each one so a change in coverage is noticed):
#   - a name behind a named constant: provider == CODEX_PROVIDER;
#   - a comparison split across lines: provider ==<newline>"codex";
#   - map, Record or Set lookups: {codex: x}[provider], new Set(['codex']).has(p);
#   - regex literals: /^claude/.test(provider);
#   - case-insensitive compares with a differently cased literal:
#     strings.equal_fold(provider, "Codex"), or toLowerCase() against a cased literal;
#   - inside a known-exception file, replacing one branch by another keeps the
#     count, so the swap passes (counts are per file, not per line).
#
# Where a match is allowed:
#   scripts/provider-branches.allow       adapter files: rule|file|reason (a
#                                         directory ends in /); an entry that
#                                         exempts no match fails
#   scripts/provider-branches.exceptions  known leaks still to fix:
#                                         rule|file|count|follow-up
#     A known exception pins the exact number of matches in that file. More
#     matches fail (a new branch); fewer fail too (lower the count, or drop the
#     entry once the follow-up is done), so the list only ever shrinks.
#
# Usage: scripts/check-provider-branches.sh [repo-root]
#        scripts/check-provider-branches.sh --self-test [repo-root]
set -euo pipefail

ALLOW_FILE=scripts/provider-branches.allow
EXCEPTIONS_FILE=scripts/provider-branches.exceptions
Q="[\"'\`]"

# provider_names prints the registry's provider ids, aliases, default binaries
# and ACP runtime ids as an ERE alternation.
provider_names() {
	local descriptors=src/contracts/provider_descriptor.odin acp=src/contracts/acp_provider.odin
	{
		grep -oE '(provider|binary)[[:space:]]*=[[:space:]]*"[^"]+"' "$descriptors" | grep -oE '"[^"]+"'
		grep -oE 'aliases[[:space:]]*=[[:space:]]*\{[^}]*\}' "$descriptors" | grep -oE '"[^"]+"'
		[[ -f $acp ]] && grep -oE '(^|[^a-z_])id[[:space:]]*=[[:space:]]*"[^"]+"' "$acp" | grep -oE '"[^"]+"'
	} | tr -d '"' | grep -E '^[a-z0-9][a-z0-9._-]*$' | sort -u | sed 's/\./\\./g' | paste -sd'|' -
}

# scan prints "file:line:code" for every candidate match of the rule.
scan() { # rule names
	local rule=$1 names=$2
	local -a res
	case $rule in
	provider-name)
		res=(
			-e "(==|!=)=?[[:space:]]*$Q($names)$Q"
			-e "$Q($names)$Q[[:space:]]*(==|!=)"
			-e "(^|[^A-Za-z0-9_])case[[:space:]][^:]*$Q($names)$Q"
			-e "(has_prefix|has_suffix|contains|contains_any|equal_fold|index|startsWith|endsWith|includes|indexOf|match)\([^)]*$Q($names)([^A-Za-z0-9_]|$Q)"
			-e "\[[^]]*$Q($names)$Q[^]]*\]\.(includes|indexOf)\("
		)
		;;
	transport-name)
		res=(
			-e "(==|!=)=?[[:space:]]*${Q}(acp|pty)${Q}"
			-e "${Q}(acp|pty)${Q}[[:space:]]*(==|!=)"
			-e "(^|[^A-Za-z0-9_])case[[:space:]][^:]*${Q}(acp|pty)${Q}"
			-e "(has_prefix|has_suffix|contains|contains_any|equal_fold|index|startsWith|endsWith|includes|indexOf|match)\([^)]*${Q}(acp|pty)${Q}"
			-e "\[[^]]*${Q}(acp|pty)${Q}[^]]*\]\.(includes|indexOf)\("
		)
		;;
	esac
	{
		grep -rnE --include='*.odin' "${res[@]}" src 2>/dev/null | grep -vE '^[^:]*_test\.odin:' || true
		[[ -d src/ui ]] && { grep -rnE --include='*.ts' --include='*.tsx' "${res[@]}" src/ui 2>/dev/null |
			grep -vE '^[^:]*\.(test|spec)\.tsx?:|^[^:]*\.d\.ts:' || true; }
	} | awk -F: '{ code = $0; sub(/^[^:]*:[^:]*:/, "", code); if (code ~ /^[[:space:]]*(\/\/|\/\*|\*|\{\/\*)/) next; print }'
}

# data_lines prints the non-comment, non-blank lines of a data file.
data_lines() { [[ -f $1 ]] && grep -vE '^[[:space:]]*(#|$)' "$1" || true; }

check() {
	local root=$1 failures=0
	cd "$root"
	local names
	names=$(provider_names 2>/dev/null || true)
	if [[ -z $names ]]; then
		echo "FAIL: no provider names found in src/contracts/provider_descriptor.odin; the lint cannot run" >&2
		return 1
	fi
	local -a allow_rule=() allow_path=() allow_used=() exc_rule=() exc_file=() exc_count=() exc_note=()
	local rule path reason count note
	while IFS='|' read -r rule path reason; do
		allow_rule+=("$rule"); allow_path+=("$path")
		[[ -n $reason ]] || { echo "FAIL: $ALLOW_FILE: $path has no reason" >&2; failures=$((failures + 1)); }
		allow_used+=(0)
	done < <(data_lines "$ALLOW_FILE")
	while IFS='|' read -r rule path count note; do
		exc_rule+=("$rule"); exc_file+=("$path"); exc_count+=("$count"); exc_note+=("$note")
		[[ $count =~ ^[1-9][0-9]*$ && -n $note ]] || { echo "FAIL: $EXCEPTIONS_FILE: $path needs a positive count and a follow-up" >&2; failures=$((failures + 1)); }
	done < <(data_lines "$EXCEPTIONS_FILE")

	# Plain indexed arrays and strings only: CI runs this on macOS, whose
	# /bin/bash is 3.2 (no associative arrays, and an empty "${a[@]}" trips set -u).
	local r line file i allowed hits known count_now
	for r in provider-name transport-name; do
		hits=""
		while IFS= read -r line; do
			file=${line%%:*}
			allowed=0
			for ((i = 0; i < ${#allow_rule[@]}; i++)); do
				[[ ${allow_rule[$i]} == "$r" || ${allow_rule[$i]} == '*' ]] || continue
				# An exact file, or every file under a directory written with a trailing /.
				if [[ $file == "${allow_path[$i]}" || (${allow_path[$i]} == */ && $file == "${allow_path[$i]}"*) ]]; then
					allowed=1; allow_used[i]=1; break
				fi
			done
			((allowed)) && continue
			hits+="$line"$'\n'
		done < <(scan "$r" "$names")
		# known: newline-framed list of exception files whose count matched (or
		# is stale); their lines are not reported one by one.
		known=$'\n'
		for ((i = 0; i < ${#exc_rule[@]}; i++)); do
			[[ ${exc_rule[$i]} == "$r" ]] || continue
			file=${exc_file[$i]}
			count_now=$(printf '%s' "$hits" | awk -F: -v f="$file" '$1 == f { n++ } END { print n + 0 }')
			if ((count_now == exc_count[i])); then
				known+="$file"$'\n'
			elif ((count_now < exc_count[i])); then
				echo "FAIL: $EXCEPTIONS_FILE: $r $file lists ${exc_count[$i]} known match(es) but $count_now remain; lower the count (or drop the entry)" >&2
				failures=$((failures + 1))
				known+="$file"$'\n'
			else
				echo "FAIL: $file has $count_now $r match(es), more than the ${exc_count[$i]} known exception(s) ($EXCEPTIONS_FILE); all are listed:" >&2
			fi
		done
		while IFS= read -r line; do
			[[ -n $line ]] || continue
			local loc=${line%%:*} rest=${line#*:}
			case $known in *$'\n'"$loc"$'\n'*) continue ;; esac
			local lno=${rest%%:*} code=${rest#*:}
			code=${code#"${code%%[![:space:]]*}"}
			echo "$loc:$lno: [$r] ${code:0:160}" >&2
			failures=$((failures + 1))
		done <<<"$hits"
	done

	# Like a stale exception count, an allow entry that no longer exempts a match
	# fails: the allowlist names exactly the adapter files that need it.
	for ((i = 0; i < ${#allow_rule[@]}; i++)); do
		((allow_used[i])) && continue
		echo "FAIL: $ALLOW_FILE: ${allow_rule[$i]}|${allow_path[$i]} exempts no match; remove it" >&2
		failures=$((failures + 1))
	done

	if ((failures > 0)); then
		echo "check-provider-branches: $failures problem(s). Shared code must not compare provider or transport names (G9):" >&2
		echo "  use descriptor data or an adapter/runtime method (docs/adding-a-provider.md), or, for a real" >&2
		echo "  adapter file, add it to $ALLOW_FILE with a reason." >&2
		return 1
	fi
	echo "check-provider-branches: OK"
}

# self_test copies the checked tree, proves it passes, then plants one
# violation at a time in shared files and expects each to fail.
self_test() {
	local src_root=$1 tmp
	tmp=$(mktemp -d)
	trap 'rm -rf "$tmp"' RETURN
	mkdir -p "$tmp/scripts"
	cp -R "$src_root/src" "$tmp/src"
	chmod -R u+w "$tmp/src" # a Nix store source is read-only
	cp "$src_root/$ALLOW_FILE" "$src_root/$EXCEPTIONS_FILE" "$tmp/scripts/" 2>/dev/null || true
	chmod -R u+w "$tmp/scripts"
	check "$tmp" >/dev/null 2>&1 || { echo "self-test: the unmodified tree was rejected" >&2; check "$tmp" >&2 || true; return 1; }

	local -a cases=(
		'src/hub/service/zz_planted.odin|	if provider == "claude" do return'
		'src/hub/service/zz_planted.odin|	if "codex" != p.provider { return }'
		'src/bridge/zz_planted.odin|	case "claude", "claude-code": x = 1'
		'src/bridge/zz_planted.odin|	if strings.has_prefix(model, "claude-") do return'
		'src/bridge/zz_planted.odin|	if d.id == "kiro-acp" do return'
		'src/hub/service/zz_planted.odin|	if inst.runtime_transport == "acp" do return'
		'src/ctl/zz_planted.odin|	case "pty":'
		'src/ui/components/zz_planted.tsx|  if (provider === '"'"'codex'"'"') return null;'
		'src/ui/components/zz_planted.tsx|  const claude = provider.includes('"'"'claude'"'"');'
		'src/ui/components/zz_planted.tsx|  const known = ['"'"'antigravity'"'"', '"'"'pi'"'"'].includes(provider);'
		'src/ui/components/zz_planted.ts|  return transport !== '"'"'pty'"'"';'
		'src/ui/components/zz_planted.ts|    case '"'"'acp'"'"': return 1;'
		'src/bridge/zz_planted.odin|	if slice.contains([]string{"acp", "pty"}, t) do return'
		'src/bridge/zz_planted.odin|	if strings.has_prefix(t, "acp") do return'
		'src/hub/service/zz_planted.odin|	ok := strings.contains(transport, "pty")'
		'src/ui/components/zz_planted.ts|  const acp = ['"'"'acp'"'"'].includes(t);'
		'src/ui/components/zz_planted.ts|  if (t.startsWith('"'"'acp'"'"')) return 1;'
		'src/ui/components/zz_planted.ts|  if (row.transports.includes('"'"'acp'"'"')) return 1;'
	)
	local entry rel content
	for entry in "${cases[@]}"; do
		rel=${entry%%|*}
		content=${entry#*|}
		printf '%s\n' "$content" >"$tmp/$rel"
		if check "$tmp" >/dev/null 2>&1; then
			echo "self-test: violation not detected: $rel: $content" >&2
			return 1
		fi
		rm -f "$tmp/$rel"
	done

	# Not violations: comments, non-provider words, adapter files.
	local -a clean=(
		'src/hub/service/zz_clean.odin|	// if provider == "claude" (comment)'
		'src/hub/service/zz_clean.odin|	if name == "pipeline" do return'
		'src/hub/service/zz_clean.odin|	if strings.has_prefix(cmd, "pip") do return'
		'src/bridge/zz_clean.odin|	if strings.has_prefix(info.name, "pty-host-") do return'
		'src/ui/components/zz_clean.tsx|   * `runtime_transport === '"'"'acp'"'"'` (JSDoc)'
	)
	for entry in "${clean[@]}"; do
		rel=${entry%%|*}
		content=${entry#*|}
		printf '%s\n' "$content" >"$tmp/$rel"
		if ! check "$tmp" >/dev/null 2>&1; then
			echo "self-test: false positive: $rel: $content" >&2
			return 1
		fi
		rm -f "$tmp/$rel"
	done

	# Documented blind spots (header): these pass today. If one starts failing,
	# coverage improved: move it to the cases above and update the header.
	local -a blind=(
		'src/hub/service/zz_blind.odin|	if provider == CODEX_PROVIDER do return'
		'src/hub/service/zz_blind.odin|	if strings.equal_fold(provider, "Codex") do return'
		'src/ui/components/zz_blind.ts|  const x = ({ codex: 1 } as any)[provider];'
		'src/ui/components/zz_blind.ts|  const y = new Set(['"'"'codex'"'"']).has(provider);'
		'src/ui/components/zz_blind.ts|  const z = /^claude/.test(provider);'
	)
	for entry in "${blind[@]}"; do
		rel=${entry%%|*}
		content=${entry#*|}
		printf '%s\n' "$content" >"$tmp/$rel"
		if ! check "$tmp" >/dev/null 2>&1; then
			echo "self-test: documented blind spot is now detected (update the header): $content" >&2
			return 1
		fi
		rm -f "$tmp/$rel"
	done
	printf '%s\n' '	if provider ==' '		"codex" do return' >"$tmp/src/hub/service/zz_blind.odin"
	check "$tmp" >/dev/null 2>&1 || { echo "self-test: a multi-line compare is now detected (update the header)" >&2; return 1; }
	rm -f "$tmp/src/hub/service/zz_blind.odin"

	# Allowlist: an exact file is exempt (another match there passes); a
	# directory entry ends in / and covers only files under it; an entry that
	# exempts nothing fails.
	local allowed_file
	allowed_file=$(data_lines "$tmp/$ALLOW_FILE" | head -n1 | cut -d'|' -f2)
	cp "$tmp/$allowed_file" "$tmp/zz_saved"
	printf '%s\n' '	if x == "acp" do return' >>"$tmp/$allowed_file"
	check "$tmp" >/dev/null 2>&1 || { echo "self-test: a match in allowlisted $allowed_file was rejected" >&2; return 1; }
	cp "$tmp/zz_saved" "$tmp/$allowed_file"
	cp "$tmp/$ALLOW_FILE" "$tmp/zz_allow"
	printf '%s\n' 'transport-name|src/zz_dir/|self-test adapter directory' >>"$tmp/$ALLOW_FILE"
	mkdir -p "$tmp/src/zz_dir"
	printf '%s\n' '	if t == "pty" do return' >"$tmp/src/zz_dir/a.odin"
	check "$tmp" >/dev/null 2>&1 || { echo "self-test: a directory allow entry did not cover a file under it" >&2; return 1; }
	printf '%s\n' '	if t == "pty" do return' >"$tmp/src/zz_dir.odin"
	if check "$tmp" >/dev/null 2>&1; then echo "self-test: a directory allow entry covered a sibling file" >&2; return 1; fi
	rm -rf "$tmp/src/zz_dir" "$tmp/src/zz_dir.odin"
	if check "$tmp" >/dev/null 2>&1; then echo "self-test: an allow entry that exempts nothing was accepted" >&2; return 1; fi
	cp "$tmp/zz_allow" "$tmp/$ALLOW_FILE"
	printf '%s\n' 'provider-name|src/contracts/provider_descriptor.odin|names providers but compares none' >>"$tmp/$ALLOW_FILE"
	if check "$tmp" >/dev/null 2>&1; then echo "self-test: a dead provider-name allow entry was accepted" >&2; return 1; fi
	cp "$tmp/zz_allow" "$tmp/$ALLOW_FILE"

	# A known exception's count is exact: one more match fails, and so does a
	# stale (too high) count. With no real exception left, plant one so the
	# mechanism stays covered.
	local first
	first=$(data_lines "$tmp/$EXCEPTIONS_FILE" | head -n1)
	if [[ -z $first ]]; then
		printf '%s\n' '	if t == "pty" do return' >"$tmp/src/zz_known.odin"
		first='transport-name|src/zz_known.odin|1|self-test known exception'
		printf '%s\n' "$first" >>"$tmp/$EXCEPTIONS_FILE"
		check "$tmp" >/dev/null 2>&1 || { echo "self-test: a planted known exception was rejected" >&2; return 1; }
	fi
	if [[ -n $first ]]; then
		local erule efile
		IFS='|' read -r erule efile _ <<<"$first"
		cp "$tmp/$efile" "$tmp/zz_saved"
		if [[ $erule == transport-name ]]; then
			printf '%s\n' '	if x == "acp" do return' >>"$tmp/$efile"
		else
			printf '%s\n' '	if x == "codex" do return' >>"$tmp/$efile"
		fi
		if check "$tmp" >/dev/null 2>&1; then
			echo "self-test: an extra match in known-exception file $efile was not detected" >&2
			return 1
		fi
		cp "$tmp/zz_saved" "$tmp/$efile"
		# Blind spot (header): swapping one branch for another at the same count passes.
		local lno
		lno=$(grep -nE '"(acp|pty|codex|claude)"' "$tmp/$efile" | head -n1 | cut -d: -f1)
		awk -v n="$lno" 'NR == n { print "	if swapped == \"pty\" do return"; next } { print }' "$tmp/zz_saved" >"$tmp/$efile"
		check "$tmp" >/dev/null 2>&1 || { echo "self-test: a same-count swap in $efile is now detected (update the header)" >&2; return 1; }
		cp "$tmp/zz_saved" "$tmp/$efile"
		awk -F'|' -v OFS='|' -v f="$efile" '!done && $2 == f { $3 = $3 + 1; done = 1 } { print }' \
			"$tmp/$EXCEPTIONS_FILE" >"$tmp/zz_exc" && cp "$tmp/zz_exc" "$tmp/$EXCEPTIONS_FILE"
		if check "$tmp" >/dev/null 2>&1; then
			echo "self-test: a stale known-exception count for $efile was not detected" >&2
			return 1
		fi
	fi
	echo "check-provider-branches self-test: OK (${#cases[@]} violations detected, ${#clean[@]} clean lines accepted, $((${#blind[@]} + 2)) documented blind spots pinned)"
}

default_root() { cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd; }

if [[ ${1:-} == --self-test ]]; then
	self_test "${2:-$(default_root)}"
else
	check "${1:-$(default_root)}"
fi
