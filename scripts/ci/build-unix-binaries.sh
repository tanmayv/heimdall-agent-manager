#!/usr/bin/env bash
# CI entry point for Nix-free Linux/macOS binaries: the pinned static native
# libraries (scripts/unix/build-native-libs.sh, into ./native-libs, which the
# workflows cache) and then scripts/unix/build-binaries.sh.
#
#   scripts/ci/build-unix-binaries.sh <out-dir> <component>...
#
# Linux: everything is built in an Alpine (musl) container, so the binaries
# are fully static like the release ones and run on any Linux runner. Needs
# docker. macOS: built on the runner with the pinned Odin and Rust.
set -euo pipefail

root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd -P)
out=${1:?usage: build-unix-binaries.sh <out-dir> <component>...}
shift
mkdir -p "$out"
out=$(cd -- "$out" && pwd -P)
rust=$(python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))["rust"]["version"])' "$root/ci/pins.json")
need_rust=0
for c in "$@"; do [[ $c == ham-pty-host ]] && need_rust=1; done

case "$(uname -s)" in
	Linux)
		image=${ALPINE_IMAGE:-alpine:3.22}
		docker run --rm -v "$root:/w" -v "$out:/out" -w /w \
			-e NEED_RUST="$need_rust" -e RUST_VERSION="$rust" -e HOST_IDS="$(id -u):$(id -g)" \
			-e HAM_APP_VERSION="${HAM_APP_VERSION:-}" \
			-e HEIMDALL_E2E_RELEASE_PUBKEY="${HEIMDALL_E2E_RELEASE_PUBKEY:-}" \
			"$image" sh -euc '
				apk add -q bash build-base clang cmake curl file git linux-headers patch perl python3
				if [ "$NEED_RUST" = 1 ]; then
					apk add -q rustup
					rustup-init -y -q --profile minimal --default-toolchain "$RUST_VERSION" >/dev/null
					export PATH="$HOME/.cargo/bin:$PATH"
				fi
				bash scripts/unix/build-native-libs.sh native-libs
				export PATH="$(bash scripts/ci/install-odin.sh /tmp/odin | tail -n 1):$PATH"
				status=0
				bash scripts/unix/build-binaries.sh native-libs /out "$@" || status=$?
				chown -R "$HOST_IDS" /out native-libs
				exit $status
			' sh "$@"
		;;
	Darwin)
		if ((need_rust)); then
			rustup toolchain install "$rust" --profile minimal >/dev/null
			export RUSTUP_TOOLCHAIN=$rust
		fi
		"$root/scripts/unix/build-native-libs.sh" "$root/native-libs"
		PATH="$("$root/scripts/ci/install-odin.sh" | tail -n 1):$PATH"
		export PATH
		"$root/scripts/unix/build-binaries.sh" "$root/native-libs" "$out" "$@"
		;;
	*)
		echo "build-unix-binaries: unsupported OS $(uname -s)" >&2
		exit 1
		;;
esac
