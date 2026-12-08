#!/bin/sh
# The C compiler Odin links with on macOS (ODIN_CLANG_PATH), minus Homebrew's
# library directories:
#
#   ODIN_CLANG_PATH="$PWD/scripts/unix/darwin-clang.sh" odin build ...
#
# Odin's Darwin link line puts -L/usr/local/lib and -L/opt/homebrew/lib AHEAD
# of -extra-linker-flags, so `-lssl -lcrypto -lcurl` would resolve to a
# Homebrew copy (e.g. openssl@3/@4, whose libcrypto lacks the ENGINE API our
# libcurl.a uses: "Undefined symbols: _ENGINE_by_id") instead of
# scripts/unix/build-native-libs.sh's pinned archives. Dropping those two -L
# directories leaves the machine's Homebrew untouched, so this works the same
# on GitHub-hosted runners, self-hosted runners and developer Macs.
set -eu

for a in "$@"; do
	shift
	case $a in
		-L/usr/local/lib | -L/usr/local/lib/ | -L/opt/homebrew/lib | -L/opt/homebrew/lib/) ;;
		*) set -- "$@" "$a" ;;
	esac
done
exec /usr/bin/clang "$@"
