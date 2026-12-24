#!/usr/bin/env bash
# Build Heimdall's Linux/macOS binaries without Nix, the way the flake's
# release recipes do (mkReleaseOdinPackage, mkReleasePtyHost,
# nix/ham-embedding.nix):
#
#   scripts/unix/build-binaries.sh <native-libs-dir> <out-dir> <component>...
#
# <native-libs-dir> is scripts/unix/build-native-libs.sh's output. Components:
#   ham-ctl ham-hub ham-bridge ham-launcher ham-supervisor  Odin, static libcurl
#                       (+ OpenSSL, zlib, sqlite, nats.c) from <native-libs-dir>
#   ham-pty-host        tools/pty_host, Rust (ci/pins.json rust.version)
#   ham-embedding       tools/bridge_embedding + llama.cpp (ci/pins.json
#                       llama_cpp.rev); on linux x86_64 also the -baseline and
#                       -avx2 workers behind the dispatching launcher
#
# Linux builds must run on musl (an Alpine container): every binary is fully
# static, as the release ones are. macOS binaries load only system libraries.
#
# Needs: odin (Odin components), cargo for the pinned Rust (ham-pty-host),
# cmake, c++ and git (ham-embedding), python3.
# Optional environment: HAM_APP_VERSION, HEIMDALL_E2E_RELEASE_PUBKEY (e2e only). Linux Odin binaries embed the
# Mozilla CA bundle pinned in ci/pins.json (ca_bundle) as their last-resort
# trust store, as the flake embeds nixpkgs' cacert.
set -euo pipefail

root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd -P)
libs=$(cd -- "${1:?usage: build-binaries.sh <native-libs-dir> <out-dir> <component>...}" && pwd -P)
mkdir -p "${2:?usage: build-binaries.sh <native-libs-dir> <out-dir> <component>...}"
out=$(cd -- "$2" && pwd -P)
shift 2
(($# > 0)) || { echo "build-binaries: no components named" >&2; exit 2; }

pin() { python3 -I -c "import json,sys; d=json.load(open(sys.argv[1])); print($2)" "$1"; }
os=$(uname -s)
arch=$(uname -m)
jobs=$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 4)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

if [[ $os == Linux ]]; then
	if ! ls /lib/ld-musl-* >/dev/null 2>&1; then
		echo "build-binaries: Linux builds must run on musl (an Alpine container)" >&2
		exit 1
	fi
elif [[ $os == Darwin ]]; then
	# Odin's Darwin link line searches Homebrew's lib dirs before ours.
	export ODIN_CLANG_PATH="$root/scripts/unix/darwin-clang.sh"
else
	echo "build-binaries: unsupported OS $os" >&2
	exit 1
fi

# ca_bundle: the pinned Mozilla CA bundle (SHA-256 verified), fetched once.
ca_bundle() {
	local f="$work/cacert.pem" sha got
	if [[ ! -s $f ]]; then
		sha=$(pin "$root/ci/pins.json" 'd["ca_bundle"]["sha256"]')
		curl -fsSL --retry 3 --retry-all-errors -o "$f" "$(pin "$root/ci/pins.json" 'd["ca_bundle"]["url"]')"
		got=$(sha256sum "$f" | cut -d' ' -f1)
		[[ $got == "$sha" ]] || { echo "build-binaries: CA bundle SHA-256 $got, pinned $sha" >&2; exit 1; }
	fi
	echo "$f"
}

odin_component() {
	local name=$1 src=$2 defs flags
	defs=(-define:HAM_CURL_VERSION="$(pin "$root/nix/libcurl-pin.json" 'd["curl"]["version"]')" -define:HAM_CURL_STATIC=true)
	[[ -n ${HAM_APP_VERSION:-} ]] && defs+=(-define:HAM_APP_VERSION="$HAM_APP_VERSION")
	# Sandboxed agents (docs/specs/sandboxed-agents.md §5.9): the release's pinned
	# ham-sandbox image (repo:ver@sha256:...), recorded by .github/workflows/sandbox-image.yml.
	# The bridge only launches this digest; it refuses anything not digest-pinned.
	if [[ -n ${HAM_SANDBOX_IMAGE:-} && $name == ham-bridge ]]; then
		[[ $HAM_SANDBOX_IMAGE =~ ^[a-z0-9./_-]+(:[A-Za-z0-9._-]+)?@sha256:[0-9a-f]{64}$ ]] || { echo "build-binaries: HAM_SANDBOX_IMAGE must be repo[:tag]@sha256:<64 hex>" >&2; exit 1; }
		defs+=(-define:HAM_SANDBOX_IMAGE="$HAM_SANDBOX_IMAGE")
	fi
	# Local development only (scripts/local-dev.sh): vault keys in 0600 files, not the
	# OS keystore (src/bridge/keystore_file.odin). Release workflows never set it.
	[[ ${HAM_KEYSTORE_FILE:-} == 1 && $name == ham-bridge ]] && defs+=(-define:HAM_KEYSTORE_FILE=true)
	# Bridge lifecycle e2e only: pin an ephemeral release-signing key next to the
	# release keys (tests/e2e/releaseSigning.mjs). Never with a release version.
	if [[ -n ${HEIMDALL_E2E_RELEASE_PUBKEY:-} && $name == ham-bridge ]]; then
		[[ -z ${HAM_APP_VERSION:-} ]] || { echo "build-binaries: HEIMDALL_E2E_RELEASE_PUBKEY is for e2e builds, not release $HAM_APP_VERSION" >&2; exit 1; }
		defs+=(-define:HEIMDALL_E2E_RELEASE_PUBKEY="$HEIMDALL_E2E_RELEASE_PUBKEY")
	fi
	if [[ $os == Linux ]]; then
		defs+=(-define:HAM_LIBC_MUSL=true)
		local cab
		cab=$(ca_bundle)
		defs+=(-define:HAM_CA_BUNDLE="$cab")
		# -z stack-size: musl's default thread stack is 128 KiB (flake.nix
		# mkStaticLinuxOdin explains why 8 MiB is recorded in PT_GNU_STACK).
		flags="-static -no-pie -Wl,-z,stack-size=8388608 -L$libs/lib"
	else
		flags="-L$libs/lib"
	fi
	(cd "$root" && odin build "$src" -collection:odin_test=src "${defs[@]}" \
		-out:"$out/$name" -extra-linker-flags:"$flags")
}

pty_host() {
	local want have
	want=$(pin "$root/ci/pins.json" 'd["rust"]["version"]')
	have=$(rustc --version | cut -d' ' -f2)
	[[ $have == "$want" ]] || { echo "build-binaries: rustc $have, pinned $want" >&2; exit 1; }
	# On Linux the host target is *-linux-musl, which links static (crt-static)
	# by default: the same static binary as flake.nix mkReleasePtyHost's
	# +crt-static cross build. (RUSTFLAGS=+crt-static would also hit the host
	# proc-macros, which musl cannot build as dylibs.)
	CARGO_TARGET_DIR="$work/cargo" cargo build --release --locked \
		--manifest-path "$root/tools/pty_host/Cargo.toml"
	install -m 755 "$work/cargo/release/ham-pty-host" "$out/ham-pty-host"
}

embedding() {
	local rev llama
	rev=$(pin "$root/ci/pins.json" 'd["llama_cpp"]["rev"]')
	llama="$work/llama.cpp"
	git init -q "$llama"
	git -C "$llama" fetch -q --depth 1 https://github.com/ggml-org/llama.cpp "$rev"
	git -C "$llama" checkout -q --detach FETCH_HEAD
	[[ "$(git -C "$llama" rev-parse HEAD)" == "$rev" ]] || { echo "build-binaries: llama.cpp is not $rev" >&2; exit 1; }

	# worker <name> <ON|OFF avx2> [extra cmake args...]
	worker() {
		local name=$1 avx2=$2 args
		shift 2
		args=(
			-DCMAKE_BUILD_TYPE=Release -DLLAMA_SOURCE="$llama"
			-DHEIMDALL_EMBEDDING_NATIVE=OFF -DHEIMDALL_EMBEDDING_AVX2="$avx2"
			-DGGML_BACKEND_DL=OFF -DGGML_METAL=OFF
			-DOPENSSL_USE_STATIC_LIBS=TRUE -DOPENSSL_ROOT_DIR="$libs"
			-DOPENSSL_INCLUDE_DIR="$libs/include" -DOPENSSL_CRYPTO_LIBRARY="$libs/lib/libcrypto.a"
			"$@"
		)
		if [[ $os == Darwin ]]; then
			args+=(-DGGML_ACCELERATE=ON -DCMAKE_IGNORE_PREFIX_PATH="/opt/homebrew;/usr/local")
		else
			args+=(-DGGML_ACCELERATE=OFF -DCMAKE_EXE_LINKER_FLAGS=-static)
		fi
		cmake -S "$root/tools/bridge_embedding" -B "$work/emb-$name" "${args[@]}" >/dev/null
		cmake --build "$work/emb-$name" --target ham-embedding --parallel "$jobs" >/dev/null
		install -m 755 "$work/emb-$name/ham-embedding" "$out/$name"
	}

	if [[ $os == Linux && $arch == x86_64 ]]; then
		# nix/ham-embedding.nix `dispatch`: a launcher picks the AVX2 or the
		# baseline worker at run time.
		worker ham-embedding-baseline OFF -DCMAKE_C_FLAGS=-march=x86-64 -DCMAKE_CXX_FLAGS=-march=x86-64
		worker ham-embedding-avx2 ON -DCMAKE_C_FLAGS=-march=x86-64 -DCMAKE_CXX_FLAGS=-march=x86-64
		cc -march=x86-64 -O2 -static -Wall -Wextra -Werror "$root/tools/bridge_embedding/launcher.c" -o "$out/ham-embedding"
	else
		worker ham-embedding OFF
	fi
}

for c in "$@"; do
	case $c in
		ham-ctl) odin_component ham-ctl src/ctl ;;
		ham-hub) odin_component ham-hub src/hub ;;
		ham-bridge) odin_component ham-bridge src/bridge ;;
		ham-launcher) odin_component ham-launcher src/launcher ;;
		ham-supervisor) odin_component ham-supervisor src/supervisor ;;
		ham-pty-host) pty_host ;;
		ham-embedding) embedding ;;
		*) echo "build-binaries: unknown component $c" >&2; exit 2 ;;
	esac
	echo "build-binaries: $c"
done

# Only system libraries may be loaded at run time.
for f in "$out"/*; do
	[[ -f $f && -x $f ]] || continue
	if [[ $os == Linux ]]; then
		kind=$(file "$f")
		if ! grep -qE 'statically linked|static-pie linked' <<< "$kind"; then
			echo "build-binaries: $f is not statically linked: $kind" >&2
			exit 1
		fi
	elif otool -L "$f" | tail -n +2 | grep -vE '^[[:space:]]+(/usr/lib/|/System/Library/)'; then
		echo "build-binaries: $f links a non-system dylib" >&2
		exit 1
	fi
done
ls -l "$out"
