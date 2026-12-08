#!/usr/bin/env bash
# Install the nats-server release binary pinned in ci/pins.json (SHA-256
# verified) for the Linux and macOS e2e jobs; replaces
# `nix build --inputs-from . nixpkgs#nats-server` (same version, check-pins.sh).
#
#   scripts/ci/install-nats-server.sh [install-dir]
#
# install-dir defaults to $RUNNER_TEMP/nats-server (or
# ~/.cache/heimdall-ci/nats-server). Prints the nats-server path last; under
# GitHub Actions it is also exported as HEIMDALL_E2E_NATS_BIN.
set -euo pipefail

root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd -P)
pins="$root/ci/pins.json"

case "$(uname -s)" in
	Linux) os=linux ;;
	Darwin) os=darwin ;;
	*) echo "install-nats-server: unsupported OS $(uname -s)" >&2; exit 1 ;;
esac
case "$(uname -m)" in
	x86_64 | amd64) arch=amd64 ;;
	arm64 | aarch64) arch=arm64 ;;
	*) echo "install-nats-server: unsupported arch $(uname -m)" >&2; exit 1 ;;
esac

read -r version file sha < <(python3 -I - "$pins" "$os-$arch" <<'PY'
import json, sys
pins = json.load(open(sys.argv[1]))["nats_server"]
asset = pins["assets"].get(sys.argv[2])
if asset is None:
    sys.exit(f"install-nats-server: no nats-server asset pinned for {sys.argv[2]}")
print(pins["version"], asset["file"], asset["sha256"].lower())
PY
)

dest=${1:-"${RUNNER_TEMP:-$HOME/.cache/heimdall-ci}/nats-server"}
if [[ -x "$dest/nats-server" && "$(cat "$dest/.pinned-sha256" 2>/dev/null)" == "$sha" ]]; then
	echo "install-nats-server: $version already installed in $dest" >&2
else
	tmp=$(mktemp -d)
	trap 'rm -rf "$tmp"' EXIT
	url="https://github.com/nats-io/nats-server/releases/download/v$version/$file"
	curl -fsSL --retry 3 --retry-all-errors -o "$tmp/$file" "$url"
	if command -v sha256sum >/dev/null; then
		got=$(sha256sum "$tmp/$file" | cut -d' ' -f1)
	else
		got=$(shasum -a 256 "$tmp/$file" | cut -d' ' -f1)
	fi
	if [[ "$got" != "$sha" ]]; then
		echo "install-nats-server: SHA-256 mismatch for $file: got $got, pinned $sha" >&2
		exit 1
	fi
	rm -rf "$dest"
	mkdir -p "$dest"
	tar -xzf "$tmp/$file" -C "$dest" --strip-components=1
	printf '%s\n' "$sha" > "$dest/.pinned-sha256"
fi

"$dest/nats-server" --version >&2
if [[ -n ${GITHUB_ENV:-} ]]; then
	echo "HEIMDALL_E2E_NATS_BIN=$dest/nats-server" >> "$GITHUB_ENV"
fi
echo "$dest/nats-server"
