#!/usr/bin/env bash
# Install the Odin compiler pinned in ci/pins.json (SHA-256 verified) for the
# Linux and macOS CI jobs. It is the bash twin of the Windows jobs' "Install
# Odin (pinned, SHA-256 verified)" step and replaces `nix develop -c odin`.
#
#   scripts/ci/install-odin.sh [install-dir]
#
# install-dir defaults to $RUNNER_TEMP/odin (or ~/.cache/heimdall-ci/odin).
# Under GitHub Actions the directory is appended to $GITHUB_PATH; otherwise
# the script prints it so a caller can put it on PATH.
set -euo pipefail

root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd -P)
pins="$root/ci/pins.json"

case "$(uname -s)" in
	Linux) os=linux ;;
	Darwin) os=darwin ;;
	*) echo "install-odin: unsupported OS $(uname -s)" >&2; exit 1 ;;
esac
case "$(uname -m)" in
	x86_64 | amd64) arch=amd64 ;;
	arm64 | aarch64) arch=arm64 ;;
	*) echo "install-odin: unsupported arch $(uname -m)" >&2; exit 1 ;;
esac
target="$os-$arch"

read -r tag file sha < <(python3 -I - "$pins" "$target" <<'PY'
import json, sys
pins = json.load(open(sys.argv[1]))["odin"]
asset = pins["assets"].get(sys.argv[2])
if asset is None:
    sys.exit(f"install-odin: no Odin asset pinned for {sys.argv[2]}")
print(pins["tag"], asset["file"], asset["sha256"].lower())
PY
)

dest=${1:-"${RUNNER_TEMP:-$HOME/.cache/heimdall-ci}/odin"}
if [[ -x "$dest/odin" && "$(cat "$dest/.pinned-sha256" 2>/dev/null)" == "$sha" ]]; then
	echo "install-odin: $tag already installed in $dest"
else
	tmp=$(mktemp -d)
	trap 'rm -rf "$tmp"' EXIT
	url="https://github.com/odin-lang/Odin/releases/download/$tag/$file"
	curl -fsSL --retry 3 --retry-all-errors -o "$tmp/$file" "$url"
	if command -v sha256sum >/dev/null; then
		got=$(sha256sum "$tmp/$file" | cut -d' ' -f1)
	else
		got=$(shasum -a 256 "$tmp/$file" | cut -d' ' -f1)
	fi
	if [[ "$got" != "$sha" ]]; then
		echo "install-odin: SHA-256 mismatch for $file: got $got, pinned $sha" >&2
		exit 1
	fi
	rm -rf "$dest"
	mkdir -p "$dest"
	tar -xzf "$tmp/$file" -C "$dest" --strip-components=1
	printf '%s\n' "$sha" > "$dest/.pinned-sha256"
fi

"$dest/odin" version
if [[ -n "${GITHUB_PATH:-}" ]]; then
	echo "$dest" >> "$GITHUB_PATH"
else
	echo "$dest"
fi
