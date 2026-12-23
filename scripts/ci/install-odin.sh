#!/usr/bin/env bash
# Install the Odin compiler pinned in ci/pins.json (SHA-256 verified) for the
# Linux and macOS CI jobs. It is the bash twin of the Windows jobs' "Install
# Odin (pinned, SHA-256 verified)" step and replaces `nix develop -c odin`.
#
#   scripts/ci/install-odin.sh [install-dir]
#
# install-dir defaults to $RUNNER_TEMP/odin (or ~/.cache/heimdall-ci/odin).
# The directory is printed last, so a caller can put it on PATH; under GitHub
# Actions it is also appended to $GITHUB_PATH.
#
# The release tarball is then patched with ci/pins.json odin.patches (the
# same files flake.nix mkOdin applies), in order, with `patch -p1`: Odin
# compiles core: from source, so patching the extracted core/ fixes every
# binary the toolchain builds. The patches only touch POSIX-only core:os files,
# which is why the Windows jobs' zip is installed unpatched. The install is
# stamped with the tarball's and each patch's SHA-256 (.pinned-sha256), so a
# changed patch set re-installs from a fresh tarball rather than patching twice.
#
# Local dev: scripts/local-dev.sh runs this for ~/.cache/heimdall-ci/odin, so
# an unpatched local toolchain is replaced by a patched one on its next native
# build; to refresh it by hand, run scripts/ci/install-odin.sh with no argument
# (outside a GitHub runner). To test a patch without touching that shared
# toolchain, pass a scratch dir, e.g. $HOME/.cache/heimdall-tests/odin.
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

sha256_of() {
	if command -v sha256sum >/dev/null; then
		sha256sum "$1" | cut -d' ' -f1
	else
		shasum -a 256 "$1" | cut -d' ' -f1
	fi
}

read -r tag file sha < <(python3 -I - "$pins" "$target" <<'PY'
import json, sys
pins = json.load(open(sys.argv[1]))["odin"]
asset = pins["assets"].get(sys.argv[2])
if asset is None:
    sys.exit(f"install-odin: no Odin asset pinned for {sys.argv[2]}")
print(pins["tag"], asset["file"], asset["sha256"].lower())
PY
)

# Patch paths, relative to the repo root (bash 3.2 on macOS: no mapfile).
patches=()
while IFS= read -r p; do
	[[ -n "$p" ]] && patches+=("$p")
done < <(python3 -I -c 'import json, sys; print("\n".join(json.load(open(sys.argv[1]))["odin"].get("patches", [])))' "$pins")

stamp=$sha
for p in ${patches[@]+"${patches[@]}"}; do
	if [[ ! -f "$root/$p" ]]; then
		echo "install-odin: patch $p (ci/pins.json odin.patches) does not exist" >&2
		exit 1
	fi
	stamp="$stamp $(sha256_of "$root/$p")"
done

dest=${1:-"${RUNNER_TEMP:-$HOME/.cache/heimdall-ci}/odin"}
if [[ -x "$dest/odin" && "$(cat "$dest/.pinned-sha256" 2>/dev/null)" == "$stamp" ]]; then
	echo "install-odin: $tag already installed in $dest"
else
	tmp=$(mktemp -d)
	trap 'rm -rf "$tmp"' EXIT
	url="https://github.com/odin-lang/Odin/releases/download/$tag/$file"
	curl -fsSL --retry 3 --retry-all-errors -o "$tmp/$file" "$url"
	got=$(sha256_of "$tmp/$file")
	if [[ "$got" != "$sha" ]]; then
		echo "install-odin: SHA-256 mismatch for $file: got $got, pinned $sha" >&2
		exit 1
	fi
	# Extract and patch in a staging directory, so a failed patch never
	# leaves a half-patched toolchain at $dest.
	mkdir -p "$tmp/odin"
	tar -xzf "$tmp/$file" -C "$tmp/odin" --strip-components=1
	for p in ${patches[@]+"${patches[@]}"}; do
		echo "install-odin: applying $p"
		patch -p1 --forward --batch -d "$tmp/odin" < "$root/$p"
	done
	printf '%s\n' "$stamp" > "$tmp/odin/.pinned-sha256"
	rm -rf "$dest"
	mkdir -p "$(dirname -- "$dest")"
	mv "$tmp/odin" "$dest"
fi

"$dest/odin" version
if [[ -n "${GITHUB_PATH:-}" ]]; then
	echo "$dest" >> "$GITHUB_PATH"
fi
echo "$dest"
