#!/usr/bin/env bash
# Make sure a macOS link against scripts/unix/build-native-libs.sh's archives
# cannot pick up a Homebrew copy of the same library.
#
# Odin's Darwin linker line puts -L/usr/local/lib and -L/opt/homebrew/lib
# (when they exist) AHEAD of -extra-linker-flags, so `-lssl -lcrypto` resolve
# there first. GitHub's macos-15 images link openssl@3 into /opt/homebrew/lib,
# whose libcrypto lacks the ENGINE API our libcurl.a uses: the link failed
# with "Undefined symbols: _ENGINE_by_id". (Nix builds never saw this: the cc
# wrapper puts its -L paths first.)
#
# On a GitHub-hosted runner the owning Homebrew formulas are unlinked (the
# runner is discarded afterwards). Anywhere else (a self-hosted runner, a
# developer Mac) nothing is changed: the script lists the files and fails.
#
#   scripts/ci/unshadow-native-libs.sh
set -euo pipefail

names=(curl ssl crypto z sqlite3 nats nats_static ham_nats)
dirs=(/usr/local/lib /opt/homebrew/lib)

shadowing() {
	local d n f
	for d in "${dirs[@]}"; do
		for n in "${names[@]}"; do
			for f in "$d/lib$n.a" "$d/lib$n.dylib" "$d/lib$n.tbd" "$d/lib$n".*.dylib; do
				if [[ -e $f || -L $f ]]; then echo "$f"; fi
			done
		done
	done
}

found=$(shadowing)
[[ -z $found ]] && { echo "unshadow-native-libs: no shadowing libraries"; exit 0; }

if [[ ${RUNNER_ENVIRONMENT:-} == github-hosted ]] && command -v brew >/dev/null; then
	formulas=$(while IFS= read -r f; do
		readlink "$f" 2>/dev/null | sed -nE 's#.*/Cellar/([^/]+)/.*#\1#p'
	done <<< "$found" | sort -u)
	for formula in $formulas; do
		echo "unshadow-native-libs: brew unlink $formula"
		brew unlink "$formula" >/dev/null
	done
	found=$(shadowing)
	[[ -z $found ]] && { echo "unshadow-native-libs: no shadowing libraries"; exit 0; }
fi

echo "unshadow-native-libs: these would be linked instead of the pinned static archives:" >&2
echo "$found" >&2
echo "unshadow-native-libs: unlink them (e.g. brew unlink <formula>) before linking" >&2
exit 1
