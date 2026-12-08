#!/usr/bin/env bash
# CI builds and tests never use Nix: no workflow may install it, cache its
# store, invoke a nix command or reach into /nix/store. The flake stays for
# local development and the dawnstar deploys; CI builds from ci/pins.json and
# the pin files under nix/ (reading those files is not using Nix).
#
#   scripts/ci/check-no-nix-in-workflows.sh [workflows-dir]
#   scripts/ci/check-no-nix-in-workflows.sh --self-test
set -euo pipefail

pattern='install-nix-action|cache-nix-action|magic-nix-cache|nix-installer|DeterminateSystems/|cachix/|(^|[^-/.[:alnum:]_])nix-(build|shell|env|store|instantiate)([^-[:alnum:]_]|$)|(^|[^-/.[:alnum:]_])nix[[:space:]]+(build|develop|eval|run|shell|flake|profile|store|path-info|copy)([^-[:alnum:]_]|$)|nixpkgs#|/nix/store|experimental-features'

# scan <dir>: print offending lines; exit 1 when there are any.
scan() {
	! grep -rnEi --include='*.yml' --include='*.yaml' "$pattern" "$1"
}

# shellcheck disable=SC2016 # the self-test writes literal workflow text
if [[ ${1:-} == --self-test ]]; then
	t=$(mktemp -d)
	trap 'rm -rf "$t"' EXIT
	printf 'steps:\n  - run: scripts/unix/build-native-libs.sh\n    key: ${{ hashFiles('"'"'nix/libcurl-pin.json'"'"') }}\n  - run: echo unix nixie\n' > "$t/ok.yml"
	scan "$t" >/dev/null || { echo "self-test: clean workflow rejected" >&2; exit 1; }
	for bad in 'uses: cachix/install-nix-action@v31' 'run: nix build .#ham-ctl' \
		'run: nix develop -c make' 'run: x=$(nix eval --raw .#v)' 'run: ls /nix/store' \
		'run: nix-shell -p hello --run hello' 'uses: nix-community/cache-nix-action@v7' \
		'run: nix build --inputs-from . nixpkgs#qemu-user'; do
		rm -f "$t"/*.yml
		printf 'steps:\n  - %s\n' "$bad" > "$t/bad.yml"
		if scan "$t" >/dev/null; then echo "self-test: accepted '$bad'" >&2; exit 1; fi
	done
	echo "check-no-nix-in-workflows self-test: ok"
	exit 0
fi

root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd -P)
dir=${1:-"$root/.github/workflows"}
if ! scan "$dir"; then
	echo "check-no-nix-in-workflows: the lines above use Nix; CI must build from ci/pins.json (scripts/unix, scripts/ci)" >&2
	exit 1
fi
echo "check-no-nix-in-workflows: no workflow uses Nix"
