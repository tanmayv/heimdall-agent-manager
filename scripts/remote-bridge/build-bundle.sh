#!/usr/bin/env bash
# Put the release bundle the remote-bridge image needs into scripts/remote-bridge/bundle/
# (gitignored): bin/ham-bridge, bin/ham-ctl, bin/ham-pty-host, all fully static Linux
# binaries for the podman machine's architecture. The Dockerfile next to this script
# copies bundle/ as is, so `deploy.sh --image-dir scripts/remote-bridge` builds from the
# same directory.
#
#   scripts/remote-bridge/build-bundle.sh [--harness] [--from-tarball <heimdall-local-linux-*.tar.gz>]
#
#   (default)        build from this checkout with podman: the Odin binaries in the
#                    builder image (HAM_LINUXTEST_IMAGE, default localhost/ham-linuxtest:1:
#                    alpine with the pinned Odin in /opt/odin and
#                    scripts/unix/build-native-libs.sh output in /opt/native-libs), with
#                    scripts/unix/build-binaries.sh's static musl flags; ham-pty-host in
#                    the official rust:<ci/pins.json rust.version>-alpine image.
#   --harness        LOCAL HARNESS ONLY: the bridge also accepts a local repository
#                    (absolute path / file://) as a project origin, reached without a
#                    token (-define:HAM_REMOTE_HARNESS_LOCAL_GIT=true), so the
#                    clone-on-first-lease test needs no GitHub. Never for an image that
#                    is deployed.
#   --from-tarball   use a release tarball's bin/ instead of building (no --harness).
set -euo pipefail
here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
root=$(cd -- "$here/../.." && pwd -P)
harness=0 tarball=""
while [[ $# -gt 0 ]]; do
	case $1 in
		--harness) harness=1; shift ;;
		--from-tarball) tarball=$2; shift 2 ;;
		*) echo "build-bundle: unknown argument $1" >&2; exit 2 ;;
	esac
done
out=$here/bundle
rm -rf "$out"
mkdir -p "$out/bin" "$here/.build"

if [[ -n $tarball ]]; then
	[[ $harness == 0 ]] || { echo "build-bundle: --harness needs a source build" >&2; exit 2; }
	t=$(mktemp -d); trap 'rm -rf "$t"' EXIT
	tar xzf "$tarball" -C "$t"
	for b in ham-bridge ham-ctl ham-pty-host; do install -m 755 "$t/bin/$b" "$out/bin/$b"; done
	echo "harness=0 source=$(basename "$tarball")" > "$out/BUNDLE"
	ls -l "$out/bin"
	exit 0
fi

image=${HAM_LINUXTEST_IMAGE:-localhost/ham-linuxtest:1}
pin() { python3 -I -c "import json,sys; d=json.load(open(sys.argv[1])); print($2)" "$1"; }
curl_version=$(pin "$root/nix/libcurl-pin.json" 'd["curl"]["version"]')
rust_version=$(pin "$root/ci/pins.json" 'd["rust"]["version"]')
defs="-define:HAM_CURL_VERSION=$curl_version -define:HAM_CURL_STATIC=true -define:HAM_LIBC_MUSL=true"
[[ -n ${HAM_APP_VERSION:-} ]] && defs+=" -define:HAM_APP_VERSION=$HAM_APP_VERSION"
bridge_defs=$defs
[[ $harness == 1 ]] && bridge_defs+=" -define:HAM_REMOTE_HARNESS_LOCAL_GIT=true"
flags="-static -no-pie -Wl,-z,stack-size=8388608 -L/opt/native-libs/lib"

# Odin: ham-bridge and ham-ctl (the same flags as build-binaries.sh on Linux; the CA
# bundle fallback is not embedded here: the image has the system trust store).
podman run --rm -v "$root:/src:ro" -v "$out/bin:/out" -w /src "$image" sh -c "
	set -e
	odin build /src/src/bridge -collection:odin_test=/src/src $bridge_defs -out:/out/ham-bridge '-extra-linker-flags:$flags'
	odin build /src/src/ctl -collection:odin_test=/src/src $defs -out:/out/ham-ctl '-extra-linker-flags:$flags'
"
# ham-pty-host: Rust, the pinned toolchain, static on musl (crt-static is the default
# for *-linux-musl hosts). The cargo target dir is kept in .build/ for rebuilds.
podman run --rm -v "$root/tools/pty_host:/pty:ro" -v "$here/.build:/build" -v "$out/bin:/out" \
	"docker.io/library/rust:${rust_version}-alpine" sh -c '
	set -e
	CARGO_HOME=/build/cargo-home CARGO_TARGET_DIR=/build/cargo-target cargo build --release --locked --manifest-path /pty/Cargo.toml
	install -m 755 /build/cargo-target/release/ham-pty-host /out/ham-pty-host
'
for f in "$out"/bin/*; do
	kind=$(file "$f")
	grep -qE 'statically linked|static-pie linked' <<< "$kind" || { echo "build-bundle: $f is not static: $kind" >&2; exit 1; }
done
echo "harness=$harness source=$(git -C "$root" rev-parse --short HEAD)$(git -C "$root" diff --quiet || echo +dirty)" > "$out/BUNDLE"
ls -l "$out/bin"
