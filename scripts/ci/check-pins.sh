#!/usr/bin/env bash
# One toolchain and one set of native libraries for every build path: the
# flake (dawnstar deploys, local dev), the Nix-free Linux/macOS CI jobs and the
# Windows builds. Fails when any of them drift:
#   - flake.nix takes its Odin from ci/pins.json (mkOdin's odinPin), and the
#     Windows jobs' ODIN_TAG equals that pin;
#   - the flake and scripts/ci/install-odin.sh both apply ci/pins.json
#     odin.patches (nix/patches/odin-*.patch), and those files exist;
#   - OpenSSL and nats.c in nix/nats-windows-pin.json, and sqlite in
#     ci/pins.json, equal what the flake links (nixpkgs at flake.lock's rev:
#     pkgs.openssl, pkgs.libnats-c, pkgs.sqlite). libcurl and zlib need no
#     check: the flake itself reads nix/libcurl-pin.json;
#   - the e2e/release tools in ci/pins.json: rust (pkgs.rustc, tools/pty_host),
#     nats_server (pkgs.nats-server) and llama_cpp (nix/ham-embedding.nix's
#     llamaSource rev).
#
#   scripts/ci/check-pins.sh               check this checkout (needs network)
#   scripts/ci/check-pins.sh --self-test   check the comparison logic offline
set -euo pipefail

root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd -P)
failed=0

# compare <what> <ours> <theirs> <where-theirs>: report, and record a failure.
compare() {
	if [[ -z "$2" || -z "$3" ]]; then
		echo "check-pins: $1: empty version (ours '$2', $4 '$3')" >&2
		failed=1
	elif [[ "$2" != "$3" ]]; then
		echo "check-pins: $1: pinned $2 but $4 has $3" >&2
		failed=1
	else
		echo "check-pins: $1 $2 matches $4"
	fi
}

# nix_version <text on stdin>: the first `version = "...";` value.
nix_version() {
	sed -nE 's/^[[:space:]]*version[[:space:]]*=[[:space:]]*"([^"]+)";.*/\1/p' | head -n 1
}

# openssl_version <default.nix> <attr>: the version of `<attr> = common {`.
openssl_version() {
	awk -v attr="$2" '
		$1 == attr && $2 == "=" { inblock = 1; next }
		inblock && match($0, /version = "[^"]+"/) {
			v = substr($0, RSTART + 11, RLENGTH - 12); print v; exit
		}' "$1"
}

# workflow_odin_tags: every ODIN_TAG value in the workflows, one per line.
workflow_odin_tags() {
	grep -hoE 'ODIN_TAG:[[:space:]]*[^[:space:]#]+' "$1"/*.yml | sed -E 's/ODIN_TAG:[[:space:]]*//' | sort -u
}

if [[ "${1:-}" == "--self-test" ]]; then
	t=$(mktemp -d)
	trap 'rm -rf "$t"' EXIT
	v=$(printf '  pname = "odin";\n  version = "dev-2026-09";\n' | nix_version)
	[[ $v == dev-2026-09 ]] || { echo "self-test: nix_version got '$v'" >&2; exit 1; }
	printf '  openssl_3 = common {\n    version = "3.0.22";\n  };\n  openssl_3_6 = common {\n    version = "3.6.4";\n' > "$t/o.nix"
	v=$(openssl_version "$t/o.nix" openssl_3_6)
	[[ $v == 3.6.4 ]] || { echo "self-test: openssl_version got '$v'" >&2; exit 1; }
	mkdir "$t/wf"
	printf 'env:\n  ODIN_TAG: dev-2026-09\n' > "$t/wf/a.yml"
	printf 'env:\n      ODIN_TAG: dev-2026-09 # x\n' > "$t/wf/b.yml"
	v=$(workflow_odin_tags "$t/wf")
	[[ $v == dev-2026-09 ]] || { echo "self-test: workflow_odin_tags got '$v'" >&2; exit 1; }
	failed=0; compare x 1.0 1.0 y >/dev/null
	[[ $failed == 0 ]] || { echo "self-test: equal versions rejected" >&2; exit 1; }
	compare x 1.0 1.1 y 2>/dev/null
	[[ $failed == 1 ]] || { echo "self-test: differing versions accepted" >&2; exit 1; }
	failed=0; compare x "" 1.0 y 2>/dev/null
	[[ $failed == 1 ]] || { echo "self-test: empty version accepted" >&2; exit 1; }
	echo "check-pins self-test: ok"
	exit 0
fi

pin() { python3 -I -c "import json,sys; d=json.load(open(sys.argv[1])); print($2)" "$1"; }

# --- Odin: one pin for the flake, CI and Windows ---------------------------
odin_tag=$(pin "$root/ci/pins.json" 'd["odin"]["tag"]')
if grep -qF 'odinPin = (nixpkgs.lib.importJSON ./ci/pins.json).odin;' "$root/flake.nix"; then
	echo "check-pins: flake.nix takes Odin from ci/pins.json ($odin_tag)"
else
	echo "check-pins: flake.nix no longer takes its Odin from ci/pins.json (mkOdin odinPin)" >&2
	failed=1
fi
# Both Unix toolchains apply ci/pins.json odin.patches: the flake (mkOdin) and
# scripts/ci/install-odin.sh. The files must exist.
if grep -qF '(odinPin.patches or [ ])' "$root/flake.nix"; then
	echo "check-pins: flake.nix applies ci/pins.json odin.patches"
else
	echo "check-pins: flake.nix no longer applies ci/pins.json odin.patches (mkOdin)" >&2
	failed=1
fi
if ! grep -qF '["odin"].get("patches"' "$root/scripts/ci/install-odin.sh"; then
	echo "check-pins: scripts/ci/install-odin.sh no longer applies ci/pins.json odin.patches" >&2
	failed=1
fi
while IFS= read -r p; do
	[[ -z "$p" ]] && continue
	if [[ -f "$root/$p" ]]; then
		echo "check-pins: Odin patch $p exists"
	else
		echo "check-pins: Odin patch $p (ci/pins.json odin.patches) does not exist" >&2
		failed=1
	fi
done < <(pin "$root/ci/pins.json" '"\n".join(d["odin"].get("patches", []))')
while IFS= read -r tag; do
	compare "Odin (Windows ODIN_TAG)" "$odin_tag" "$tag" ".github/workflows"
done < <(workflow_odin_tags "$root/.github/workflows")

# --- Libraries: equal to what the flake links -------------------------------
rev=$(pin "$root/flake.lock" 'd["nodes"]["nixpkgs"]["locked"]["rev"]')
base="https://raw.githubusercontent.com/NixOS/nixpkgs/$rev/pkgs"
get() { curl -fsSL --retry 3 --retry-all-errors "$base/$1"; }
t=$(mktemp -d)
trap 'rm -rf "$t"' EXIT

get top-level/all-packages.nix > "$t/all.nix"
attr=$(sed -nE 's/^  openssl = (openssl_[0-9_]+);.*/\1/p' "$t/all.nix" | head -n 1)
get development/libraries/openssl/default.nix > "$t/openssl.nix"
compare OpenSSL "$(pin "$root/nix/nats-windows-pin.json" 'd["openssl"]["version"]')" \
	"$(openssl_version "$t/openssl.nix" "$attr")" "nixpkgs $attr"
compare nats.c "$(pin "$root/nix/nats-windows-pin.json" 'd["nats"]["version"]')" \
	"$(get by-name/li/libnats-c/package.nix | nix_version)" "nixpkgs libnats-c"
compare sqlite "$(pin "$root/ci/pins.json" 'd["sqlite"]["version"]')" \
	"$(get development/libraries/sqlite/default.nix | nix_version)" "nixpkgs sqlite"

# --- Tools: Rust, nats-server, llama.cpp ------------------------------------
rust_attr=$(sed -nE 's/^  rust = rust_([0-9_]+);.*/\1/p' "$t/all.nix" | head -n 1)
compare Rust "$(pin "$root/ci/pins.json" 'd["rust"]["version"]')" \
	"$(get "development/compilers/rust/$rust_attr.nix" | sed -nE 's/^[[:space:]]*rustcVersion = "([^"]+)";.*/\1/p' | head -n 1)" "nixpkgs rust_$rust_attr"
compare nats-server "$(pin "$root/ci/pins.json" 'd["nats_server"]["version"]')" \
	"$(get by-name/na/nats-server/package.nix | nix_version)" "nixpkgs nats-server"
compare llama.cpp "$(pin "$root/ci/pins.json" 'd["llama_cpp"]["rev"]')" \
	"$(sed -nE 's/^[[:space:]]*rev = "([0-9a-f]{40})";.*/\1/p' "$root/nix/ham-embedding.nix" | head -n 1)" "nix/ham-embedding.nix"

exit "$failed"
