#!/usr/bin/env bash
# Build the pinned native libraries Heimdall's Odin binaries link, as static
# archives, without Nix: the Linux (musl, run it in an Alpine container) and
# macOS twin of scripts/windows/build-libcurl.ps1 + build-nats.ps1, and of the
# flake's nix/libcurl.nix (linuxStatic / darwinStatic) and nix/nats.nix.
#
#   scripts/unix/build-native-libs.sh <out-dir>
#
# <out-dir>/lib then holds ONLY .a archives, so `-L<out-dir>/lib -lcurl -lssl
# -lcrypto -lz -lsqlite3 -lnats_static -lham_nats` cannot pick a shared one:
#   libz.a        zlib        nix/libcurl-pin.json
#   libssl.a      OpenSSL 3   nix/nats-windows-pin.json
#   libcrypto.a
#   libcurl.a     libcurl     nix/libcurl-pin.json (+ its patches), same feature
#                             set as nix/libcurl.nix; Apple SecTrust on macOS
#   libsqlite3.a  sqlite      ci/pins.json, nixpkgs' compile options
#   libnats_static.a, libham_nats.a   nats.c (nix/nats-windows-pin.json, its
#                             patch) and src/lib/nats/adapter.c
# <out-dir>/include holds their headers. A <out-dir>/.pins-sha256 stamp records
# the pin and script inputs; a rerun with the same inputs does nothing (CI
# caches <out-dir> keyed on the same files).
#
# Needs: cc, ar, make, cmake, perl, patch, curl, python3, tar.
set -euo pipefail

root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd -P)
out=${1:?usage: build-native-libs.sh <out-dir>}
mkdir -p "$out"
out=$(cd -- "$out" && pwd -P)

sha256_of() {
	if command -v sha256sum >/dev/null; then sha256sum "$1" | cut -d' ' -f1
	else shasum -a 256 "$1" | cut -d' ' -f1; fi
}

inputs=(
	"$root/nix/libcurl-pin.json" "$root/nix/nats-windows-pin.json" "$root/ci/pins.json"
	"$root"/nix/patches/*.patch "$root/src/lib/nats/adapter.c" "${BASH_SOURCE[0]}"
)
stamp_file=$(mktemp)
for f in "${inputs[@]}"; do sha256_of "$f"; done > "$stamp_file"
stamp=$(sha256_of "$stamp_file")
rm -f "$stamp_file"
stamp="$stamp $(uname -s)-$(uname -m)"
if [[ "$(cat "$out/.pins-sha256" 2>/dev/null)" == "$stamp" ]]; then
	echo "build-native-libs: $out is current"
	exit 0
fi
rm -rf "${out:?}/lib" "$out/include" "$out/.pins-sha256"
mkdir -p "$out/lib" "$out/include"

# pin <file> <python-expr over d>: print one field of a pin file.
pin() { python3 -I -c "import json,sys; d=json.load(open(sys.argv[1])); print($2)" "$1"; }

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# fetch <name> <sha256> <url>...: download the first URL whose bytes match.
fetch() {
	local name=$1 sha=$2 url
	shift 2
	for url in "$@"; do
		if curl -fsSL --retry 3 --retry-all-errors -o "$work/$name" "$url" &&
			[[ "$(sha256_of "$work/$name")" == "$sha" ]]; then
			return 0
		fi
		echo "build-native-libs: $url did not produce $name with SHA-256 $sha" >&2
	done
	echo "build-native-libs: no URL produced $name with SHA-256 $sha" >&2
	return 1
}

unpack() { mkdir -p "$work/$2"; tar -xzf "$work/$1" -C "$work/$2" --strip-components=1; }

os=$(uname -s)
jobs=$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 4)
export CFLAGS="${CFLAGS:-} -O2 -fPIC"
if [[ $os == Darwin ]]; then
	# The release binaries' floor; matches the SDK default on the CI runners.
	export MACOSX_DEPLOYMENT_TARGET=${MACOSX_DEPLOYMENT_TARGET:-12.0}
fi
lcp="$root/nix/libcurl-pin.json"
nwp="$root/nix/nats-windows-pin.json"
cip="$root/ci/pins.json"

# --- zlib ------------------------------------------------------------------
zv=$(pin "$lcp" 'd["zlib"]["version"]')
read -r -a zurls <<< "$(pin "$lcp" '" ".join(d["zlib"]["urls"])')"
fetch zlib.tar.gz "$(pin "$lcp" 'd["zlib"]["sha256"]')" "${zurls[@]}"
unpack zlib.tar.gz zlib
(cd "$work/zlib" && ./configure --static --prefix="$out" >/dev/null && make -j"$jobs" >/dev/null && make install >/dev/null)
echo "build-native-libs: zlib $zv"

# --- OpenSSL 3 -------------------------------------------------------------
ov=$(pin "$nwp" 'd["openssl"]["version"]')
fetch openssl.tar.gz "$(pin "$nwp" 'd["openssl"]["sha256"]')" "$(pin "$nwp" 'd["openssl"]["url"]')"
unpack openssl.tar.gz openssl
case "$os-$(uname -m)" in
	Linux-x86_64) ossl_target=linux-x86_64 ;;
	Linux-aarch64 | Linux-arm64) ossl_target=linux-aarch64 ;;
	Darwin-arm64) ossl_target=darwin64-arm64-cc ;;
	Darwin-x86_64) ossl_target=darwin64-x86_64-cc ;;
	*) echo "build-native-libs: no OpenSSL target for $os-$(uname -m)" >&2; exit 1 ;;
esac
# OPENSSLDIR is a neutral system path: nothing is loaded from it (libcurl is
# built with --disable-openssl-auto-load-config equivalent below) and httpc
# chooses the trust anchors at run time (src/lib/httpc/ca.odin).
(cd "$work/openssl" && perl ./Configure "$ossl_target" no-shared no-tests no-docs no-apps \
	--prefix="$out" --libdir=lib --openssldir=/etc/ssl >/dev/null &&
	make -j"$jobs" build_libs >/dev/null && make install_dev >/dev/null)
echo "build-native-libs: OpenSSL $ov"

# --- libcurl ---------------------------------------------------------------
cv=$(pin "$lcp" 'd["curl"]["version"]')
read -r -a curls <<< "$(pin "$lcp" '" ".join(d["curl"]["urls"])')"
fetch curl.tar.gz "$(pin "$lcp" 'd["curl"]["sha256"]')" "${curls[@]}"
unpack curl.tar.gz curl
while IFS= read -r p; do
	[[ -n $p ]] && patch -d "$work/curl" -p1 --forward --quiet < "$root/nix/$p"
done < <(pin "$lcp" '"\n".join(d["curl"].get("patches", []))')
# Name our OpenSSL explicitly: a runner's Homebrew/system OpenSSL must never
# supply the headers or libraries (macOS images ship openssl@3).
ossl_args=(
	-DOPENSSL_ROOT_DIR="$out" -DOPENSSL_USE_STATIC_LIBS=ON
	-DOPENSSL_INCLUDE_DIR="$out/include"
	-DOPENSSL_SSL_LIBRARY="$out/lib/libssl.a" -DOPENSSL_CRYPTO_LIBRARY="$out/lib/libcrypto.a"
	-DCMAKE_IGNORE_PREFIX_PATH="/opt/homebrew;/usr/local"
)
curl_args=(
	-DCMAKE_BUILD_TYPE=Release -DCMAKE_INSTALL_PREFIX="$out" -DCMAKE_INSTALL_LIBDIR=lib
	-DCMAKE_PREFIX_PATH="$out" -DCMAKE_FIND_ROOT_PATH="$out"
	-DBUILD_SHARED_LIBS=OFF -DBUILD_STATIC_LIBS=ON -DBUILD_CURL_EXE=OFF -DBUILD_TESTING=OFF
	-DBUILD_EXAMPLES=OFF -DBUILD_LIBCURL_DOCS=OFF -DBUILD_MISC_DOCS=OFF -DENABLE_CURL_MANUAL=OFF
	-DCURL_USE_PKGCONFIG=OFF
	-DCURL_ENABLE_SSL=ON -DCURL_USE_OPENSSL=ON "${ossl_args[@]}"
	-DCURL_ZLIB=ON -DZLIB_INCLUDE_DIR="$out/include" -DZLIB_LIBRARY="$out/lib/libz.a"
	-DUSE_NGHTTP2=OFF -DUSE_NGTCP2=OFF -DUSE_QUICHE=OFF -DUSE_LIBIDN2=OFF -DCURL_USE_LIBPSL=OFF
	-DCURL_USE_LIBSSH2=OFF -DCURL_USE_LIBSSH=OFF -DCURL_USE_GSSAPI=OFF -DCURL_BROTLI=OFF -DCURL_ZSTD=OFF
	-DENABLE_THREADED_RESOLVER=ON -DENABLE_UNIX_SOCKETS=OFF -DCURL_DISABLE_WEBSOCKETS=OFF
	-DCURL_DISABLE_DICT=ON -DCURL_DISABLE_FILE=ON -DCURL_DISABLE_FTP=ON -DCURL_DISABLE_GOPHER=ON
	-DCURL_DISABLE_IMAP=ON -DCURL_DISABLE_LDAP=ON -DCURL_DISABLE_LDAPS=ON -DCURL_DISABLE_MQTT=ON
	-DCURL_DISABLE_POP3=ON -DCURL_DISABLE_RTSP=ON -DCURL_DISABLE_SMTP=ON
	-DCURL_DISABLE_TELNET=ON -DCURL_DISABLE_TFTP=ON -DCURL_DISABLE_IPFS=ON
	-DCURL_ENABLE_NTLM=OFF -DCURL_DISABLE_KERBEROS_AUTH=ON -DCURL_DISABLE_NEGOTIATE_AUTH=ON
	-DCURL_DISABLE_AWS=ON -DCURL_DISABLE_COOKIES=ON -DCURL_DISABLE_NETRC=ON -DCURL_DISABLE_ALTSVC=ON
	-DCURL_DISABLE_HSTS=ON -DCURL_DISABLE_MIME=ON -DCURL_DISABLE_FORM_API=ON
	-DCURL_DISABLE_LIBCURL_OPTION=ON
	-DCURL_CA_BUNDLE=none -DCURL_CA_PATH=none -DCURL_CA_FALLBACK=OFF
	-DCURL_DISABLE_OPENSSL_AUTO_LOAD_CONFIG=ON
)
if [[ $os == Darwin ]]; then
	# As nix/libcurl.nix --with-apple-sectrust: the system trust store verifies
	# the chain whenever no CA file/path is configured.
	curl_args+=(-DUSE_APPLE_SECTRUST=ON)
fi
cmake -S "$work/curl" -B "$work/curl-build" "${curl_args[@]}" >/dev/null
cmake --build "$work/curl-build" --parallel "$jobs" >/dev/null
cmake --install "$work/curl-build" >/dev/null
for v in OPENSSL_INCLUDE_DIR OPENSSL_CRYPTO_LIBRARY OPENSSL_SSL_LIBRARY; do
	val=$(sed -nE "s/^$v:[A-Z]+=(.*)/\\1/p" "$work/curl-build/CMakeCache.txt")
	# Compare real paths: CMake may report /tmp for macOS's /private/tmp.
	real=$(python3 -I -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$val")
	[[ $real == "$out"/* ]] || { echo "build-native-libs: curl used $v=$val, not $out" >&2; exit 1; }
done
echo "build-native-libs: libcurl $cv"

# --- sqlite (amalgamation, nixpkgs' pkgs.sqlite compile options) -----------
sv=$(pin "$cip" 'd["sqlite"]["version"]')
fetch sqlite.tar.gz "$(pin "$cip" 'd["sqlite"]["sha256"]')" "$(pin "$cip" 'd["sqlite"]["url"]')"
unpack sqlite.tar.gz sqlite
sqlite_defs=(
	-DSQLITE_ENABLE_COLUMN_METADATA -DSQLITE_ENABLE_DBSTAT_VTAB -DSQLITE_ENABLE_JSON1
	-DSQLITE_ENABLE_FTS3 -DSQLITE_ENABLE_FTS3_PARENTHESIS -DSQLITE_ENABLE_FTS3_TOKENIZER
	-DSQLITE_ENABLE_FTS4 -DSQLITE_ENABLE_FTS5 -DSQLITE_ENABLE_GEOPOLY -DSQLITE_ENABLE_MATH_FUNCTIONS
	-DSQLITE_ENABLE_PERCENTILE -DSQLITE_ENABLE_PREUPDATE_HOOK -DSQLITE_ENABLE_RBU -DSQLITE_ENABLE_RTREE
	-DSQLITE_ENABLE_SESSION -DSQLITE_ENABLE_STMT_SCANSTATUS -DSQLITE_ENABLE_UNLOCK_NOTIFY
	-DSQLITE_SOUNDEX -DSQLITE_SECURE_DELETE -DSQLITE_MAX_VARIABLE_NUMBER=250000
	-DSQLITE_MAX_EXPR_DEPTH=10000 -DSQLITE_ENABLE_UPDATE_DELETE_LIMIT -DSQLITE_THREADSAFE=1
)
# shellcheck disable=SC2086 # CFLAGS is a flag list
cc $CFLAGS "${sqlite_defs[@]}" -c "$work/sqlite/sqlite3.c" -o "$work/sqlite3.o"
ar rcs "$out/lib/libsqlite3.a" "$work/sqlite3.o"
cp "$work/sqlite/sqlite3.h" "$work/sqlite/sqlite3ext.h" "$out/include/"
echo "build-native-libs: sqlite $sv"

# --- nats.c + adapter ------------------------------------------------------
nv=$(pin "$nwp" 'd["nats"]["version"]')
fetch nats.tar.gz "$(pin "$nwp" 'd["nats"]["sha256"]')" "$(pin "$nwp" 'd["nats"]["url"]')"
unpack nats.tar.gz nats
patch -d "$work/nats" -p1 --fuzz=0 --forward --quiet < "$root/nix/patches/nats-encode-time-utc-leading-zeros.patch"
cmake -S "$work/nats" -B "$work/nats-build" -DCMAKE_BUILD_TYPE=Release \
	-DCMAKE_INSTALL_PREFIX="$out" -DCMAKE_INSTALL_LIBDIR=lib -DCMAKE_PREFIX_PATH="$out" \
	"${ossl_args[@]}" \
	-DNATS_BUILD_WITH_TLS=ON -DNATS_BUILD_TLS_FORCE_HOST_VERIFY=ON -DNATS_BUILD_USE_SODIUM=OFF \
	-DNATS_BUILD_STREAMING=OFF -DNATS_BUILD_EXAMPLES=OFF -DBUILD_TESTING=OFF \
	-DNATS_BUILD_LIB_SHARED=OFF -DNATS_BUILD_LIB_STATIC=ON >/dev/null
cmake --build "$work/nats-build" --parallel "$jobs" >/dev/null
cmake --install "$work/nats-build" >/dev/null
cc -std=c11 -Wall -Wextra -Werror -O2 -fPIC -I"$out/include" -c "$root/src/lib/nats/adapter.c" -o "$work/ham_nats.o"
ar rcs "$out/lib/libham_nats.a" "$work/ham_nats.o"
echo "build-native-libs: nats.c $nv"

# --- checks ----------------------------------------------------------------
# Only static archives may be on the link path.
find "$out/lib" -mindepth 1 \( -name '*.so*' -o -name '*.dylib' -o -name '*.la' \) -exec rm -f {} +
for a in libz.a libssl.a libcrypto.a libcurl.a libsqlite3.a libnats_static.a libham_nats.a; do
	[[ -s "$out/lib/$a" ]] || { echo "build-native-libs: $a was not produced" >&2; exit 1; }
done
# The archives must carry exactly the pinned versions (as the Windows build checks).
grep -aqF "$cv" "$out/lib/libcurl.a" || { echo "build-native-libs: libcurl.a lacks version $cv" >&2; exit 1; }
grep -aqF "OpenSSL $ov" "$out/lib/libcrypto.a" || { echo "build-native-libs: libcrypto.a lacks OpenSSL $ov" >&2; exit 1; }
grep -aqF "$sv" "$out/lib/libsqlite3.a" || { echo "build-native-libs: libsqlite3.a lacks sqlite $sv" >&2; exit 1; }
grep -qF "\"$cv\"" "$out/include/curl/curlver.h" || { echo "build-native-libs: curlver.h is not $cv" >&2; exit 1; }
# Every OpenSSL symbol libcurl.a and libnats_static.a need is defined by our
# libssl.a/libcrypto.a (a libcurl configured against other OpenSSL headers
# fails here, not at the first link).
defined=$(mktemp)
nm -g "$out/lib/libssl.a" "$out/lib/libcrypto.a" 2>/dev/null | awk '$2 ~ /^[TDBRSC]$/ { print $3 }' | sort -u > "$defined"
missing=$(nm -g "$out/lib/libcurl.a" "$out/lib/libnats_static.a" 2>/dev/null |
	awk '$1 == "U" { print $2 }' | grep -E '^_?(SSL|ENGINE|EVP|X509|PEM|BIO|ERR|RAND|CRYPTO|OPENSSL|OSSL)_' |
	sort -u | comm -23 - "$defined")
rm -f "$defined"
if [[ -n $missing ]]; then
	echo "build-native-libs: OpenSSL symbols needed but not in our libssl/libcrypto:" >&2
	echo "$missing" >&2
	exit 1
fi
# No HTTP/2 and no CA locations compiled in (nix/libcurl.nix's feature set).
if grep -aq 'nghttp2' "$out/lib/libcurl.a"; then echo "build-native-libs: libcurl.a references nghttp2" >&2; exit 1; fi
printf '%s\n' "$stamp" > "$out/.pins-sha256"
ls -l "$out/lib"
echo "build-native-libs: done -> $out"
