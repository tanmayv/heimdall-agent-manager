#!/usr/bin/env bash
# usage: wake-bench.sh <root> <docs...>
set -euo pipefail
root=$1; shift
out=$root/scripts/remote-bridge/.run/bench; mkdir -p "$out"
curl_version=$(python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))["curl"]["version"])' "$root/nix/libcurl-pin.json")
defs="-define:HAM_CURL_VERSION=$curl_version -define:HAM_CURL_STATIC=true -define:HAM_LIBC_MUSL=true"
flags="-static -no-pie -Wl,-z,stack-size=8388608 -L/opt/native-libs/lib"
for n in "$@"; do
  podman run --rm -v "$root:/src:ro" -v "$out:/out" -w /src localhost/ham-linuxtest:1 sh -c "
    set -e
    odin test /src/src/bridge -collection:odin_test=/src/src $defs -define:HEIMDALL_RECALL_WAKE_BENCH=$n -define:ODIN_TEST_NAMES=main.recall_wake_rebuild_cost -keep-executable -out:/out/bench-$n '-extra-linker-flags:$flags'" 2>&1 | grep -E "RC1|rror|FAIL" | sed "s/^/unconstrained: /" | head -5
  echo "== $n docs, --cpus 0.5 --memory 4g"
  podman run --rm --cpus 0.5 --memory 4g -v "$out:/out:ro" localhost/ham-linuxtest:1 /out/bench-$n 2>&1 | grep -E "RC1|FAIL|passed|fail" | head -5
done
