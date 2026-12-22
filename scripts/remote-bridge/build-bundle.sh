#!/usr/bin/env bash
# Put the release bundle the remote-bridge image needs into scripts/remote-bridge/bundle/
# (gitignored): bin/ham-bridge, bin/ham-ctl, bin/ham-pty-host, all fully static Linux
# binaries for the podman machine's architecture. The Dockerfile next to this script
# copies bundle/ as is, so `deploy.sh --image-dir scripts/remote-bridge` builds from the
# same directory.
#
#   scripts/remote-bridge/build-bundle.sh [--from-tarball <heimdall-local-linux-*.tar.gz>]
#
#   (default)        build from this checkout with podman: the Odin binaries in the
#                    builder image (HAM_LINUXTEST_IMAGE, default localhost/ham-linuxtest:1:
#                    alpine with the pinned Odin in /opt/odin and
#                    scripts/unix/build-native-libs.sh output in /opt/native-libs), with
#                    scripts/unix/build-binaries.sh's static musl flags; ham-pty-host in
#                    the official rust:<ci/pins.json rust.version>-alpine image.
#   --from-tarball   use a release tarball's bin/ instead of building.
#
# C35_PLATFORM (lib.sh): linux/<arch> of the binaries and the image; default the podman
# machine's own architecture.
#
# bundle/BUNDLE records where the binaries came from: `source=<commit>` (with `+dirty`
# when the checkout had uncommitted or untracked changes) or `source=<tarball name>`.
# local-tests.sh copies it into its results.
set -euo pipefail
here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
# shellcheck source=lib.sh
source "$here/lib.sh"
root=$(cd -- "$here/../.." && pwd -P)
tarball=""
while [[ $# -gt 0 ]]; do
	case $1 in
		--from-tarball) tarball=$2; shift 2 ;;
		*) echo "build-bundle: unknown argument $1" >&2; exit 2 ;;
	esac
done
out=$here/bundle
rm -rf "$out"
mkdir -p "$out/bin" "$here/.build"

if [[ -n $tarball ]]; then
	t=$(mktemp -d); trap 'rm -rf "$t"' EXIT
	tar xzf "$tarball" -C "$t"
	for b in ham-bridge ham-ctl ham-pty-host; do install -m 755 "$t/bin/$b" "$out/bin/$b"; done
	echo "source=$(basename "$tarball")" > "$out/BUNDLE"
	ls -l "$out/bin"
	exit 0
fi

image=${HAM_LINUXTEST_IMAGE:-localhost/ham-linuxtest:1}
pin() { python3 -I -c "import json,sys; d=json.load(open(sys.argv[1])); print($2)" "$1"; }
curl_version=$(pin "$root/nix/libcurl-pin.json" 'd["curl"]["version"]')
rust_version=$(pin "$root/ci/pins.json" 'd["rust"]["version"]')
defs="-define:HAM_CURL_VERSION=$curl_version -define:HAM_CURL_STATIC=true -define:HAM_LIBC_MUSL=true"
[[ -n ${HAM_APP_VERSION:-} ]] && defs+=" -define:HAM_APP_VERSION=$HAM_APP_VERSION"
flags="-static -no-pie -Wl,-z,stack-size=8388608 -L/opt/native-libs/lib"
# The binaries match the image (lib.sh c35_platform: the podman machine's arch unless
# C35_PLATFORM says otherwise; the builder image must exist for that platform).
platform=$(c35_platform)

# Odin: ham-bridge and ham-ctl (the same flags as build-binaries.sh on Linux; the CA
# bundle fallback is not embedded here: the image has the system trust store).
pm run --rm --platform "$platform" -v "$root:/src:ro" -v "$out/bin:/out" -w /src "$image" sh -c "
	set -e
	odin build /src/src/bridge -collection:odin_test=/src/src $defs -out:/out/ham-bridge '-extra-linker-flags:$flags'
	odin build /src/src/ctl -collection:odin_test=/src/src $defs -out:/out/ham-ctl '-extra-linker-flags:$flags'
"
# ham-pty-host: Rust, the pinned toolchain, static on musl (crt-static is the default
# for *-linux-musl hosts). The cargo target dir is kept in .build/ for rebuilds.
pm run --rm --platform "$platform" -v "$root/tools/pty_host:/pty:ro" -v "$here/.build:/build" -v "$out/bin:/out" \
	"docker.io/library/rust:${rust_version}-alpine" sh -c '
	set -e
	CARGO_HOME=/build/cargo-home CARGO_TARGET_DIR=/build/cargo-target cargo build --release --locked --manifest-path /pty/Cargo.toml
	install -m 755 /build/cargo-target/release/ham-pty-host /out/ham-pty-host
'
for f in "$out"/bin/*; do
	kind=$(file "$f")
	grep -qE 'statically linked|static-pie linked' <<< "$kind" || { echo "build-bundle: $f is not static: $kind" >&2; exit 1; }
done
dirty=""; [[ -n $(git -C "$root" status --porcelain --untracked-files=normal -- . ":!scripts/remote-bridge/RESULTS.md") ]] && dirty=+dirty
echo "source=$(git -C "$root" rev-parse HEAD)$dirty" > "$out/BUNDLE"
ls -l "$out/bin"
