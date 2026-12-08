#!/usr/bin/env bash
# Fail when ci/pins.json's Odin tag differs from the Odin the flake builds with
# (pkgs.odin at flake.lock's nixpkgs rev). The Nix-free CI jobs and the flake
# (dawnstar deploys, local dev) must compile with the same Odin.
#
#   scripts/ci/check-pins.sh               check this checkout (needs network)
#   scripts/ci/check-pins.sh --self-test   check the comparison logic offline
set -euo pipefail

root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd -P)

# compare <ci-tag> <flake-tag>: exit 0 when equal, 1 (with a message) when not.
compare() {
	if [[ -z "$1" || -z "$2" ]]; then
		echo "check-pins: empty Odin tag (ci/pins.json '$1', flake '$2')" >&2
		return 1
	fi
	if [[ "$1" != "$2" ]]; then
		echo "check-pins: ci/pins.json pins Odin $1 but the flake builds with $2;" \
			"update ci/pins.json (tag, file names, SHA-256) to $2" >&2
		return 1
	fi
	echo "check-pins: Odin $1 matches the flake"
}

# flake_odin_version <package.nix text on stdin>: print its version string.
flake_odin_version() {
	sed -nE 's/^[[:space:]]*version[[:space:]]*=[[:space:]]*"([^"]+)";.*/\1/p' | head -n 1
}

if [[ "${1:-}" == "--self-test" ]]; then
	v=$(printf '  pname = "odin";\n  version = "dev-2026-07a";\n' | flake_odin_version)
	[[ "$v" == dev-2026-07a ]] || { echo "self-test: parse got '$v'" >&2; exit 1; }
	compare dev-2026-07a dev-2026-07a >/dev/null || { echo "self-test: equal tags rejected" >&2; exit 1; }
	if compare dev-2026-09 dev-2026-07a 2>/dev/null; then echo "self-test: differing tags accepted" >&2; exit 1; fi
	if compare "" dev-2026-07a 2>/dev/null; then echo "self-test: empty tag accepted" >&2; exit 1; fi
	echo "check-pins self-test: ok"
	exit 0
fi

ci_tag=$(python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))["odin"]["tag"])' "$root/ci/pins.json")
rev=$(python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))["nodes"]["nixpkgs"]["locked"]["rev"])' "$root/flake.lock")
# The flake's mkOdin uses pkgs.odin (x86_64-darwin builds the same recipe from
# this nixpkgs), so the recipe at the locked rev is the flake's Odin version.
flake_tag=$(curl -fsSL --retry 3 --retry-all-errors \
	"https://raw.githubusercontent.com/NixOS/nixpkgs/$rev/pkgs/by-name/od/odin/package.nix" | flake_odin_version)
compare "$ci_tag" "$flake_tag"
