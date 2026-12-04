#!/usr/bin/env bash
# Build the optional CPU-only Linux llama.cpp worker from a pinned revision.
set -euo pipefail
if [[ $(uname -s) != Linux || $# != 1 ]]; then
  echo "Usage on Linux: $0 /absolute/path/to/profile/embedding" >&2
  exit 2
fi
dest=$1
if [[ $dest != /* ]]; then
  echo "Pass an absolute Bridge embedding directory." >&2
  exit 2
fi
root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
temp=$(mktemp -d)
trap 'rm -rf -- "$temp"' EXIT
umask 077
git clone --quiet --depth 1 --branch b6620 https://github.com/ggml-org/llama.cpp.git "$temp/llama"
test "$(git -C "$temp/llama" rev-parse HEAD)" = b887d2f3413ac231e3cb5925260c39902af4a70c
cmake -S "$root/tools/bridge_embedding" -B "$temp/build" -DLLAMA_SOURCE="$temp/llama" -DCMAKE_BUILD_TYPE=Release \
  -DHEIMDALL_EMBEDDING_NATIVE="${HEIMDALL_EMBEDDING_NATIVE:-ON}"
cmake --build "$temp/build" --target ham-embedding --parallel "${CMAKE_BUILD_PARALLEL_LEVEL:-4}"
mkdir -p -m 700 -- "$dest"
new=$(mktemp "$dest/.ham-embedding.XXXXXX")
trap 'rm -rf -- "$temp"; rm -f -- "$new"' EXIT
install -m 700 -- "$temp/build/ham-embedding" "$new"
mv -fT -- "$new" "$dest/ham-embedding"
printf 'Installed %s/ham-embedding\n' "$dest"
