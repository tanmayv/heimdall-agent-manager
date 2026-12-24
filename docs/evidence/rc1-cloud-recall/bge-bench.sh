#!/usr/bin/env bash
set -euo pipefail
root=$1
run=$root/scripts/remote-bridge/.run; mkdir -p "$run/bench"
curl_version=$(python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))["curl"]["version"])' "$root/nix/libcurl-pin.json")
defs="-define:HAM_CURL_VERSION=$curl_version -define:HAM_CURL_STATIC=true -define:HAM_LIBC_MUSL=true -define:HEIMDALL_RECALL_BENCH_MODEL_DIR=/emb -define:HEIMDALL_RECALL_BENCH_TIER=small"
flags="-static -no-pie -Wl,-z,stack-size=8388608 -L/opt/native-libs/lib"
podman run --rm -v "$root:/src:ro" -v "$run/bench:/out" -v "$run/emb:/emb:ro" -w /src localhost/ham-linuxtest:1 sh -c "
  odin test /src/src/bridge -collection:odin_test=/src/src $defs -define:ODIN_TEST_NAMES=main.recall_native_bridge_throughput,main.recall_native_sealed_restart_time -keep-executable -out:/out/bge '-extra-linker-flags:$flags'" 2>&1 | grep -vE "^\s*$" | tail -8 | sed 's/^/unconstrained: /'
echo "== --cpus 0.5 --memory 4g"
podman run --rm --cpus 0.5 --memory 4g -v "$run/bench:/out:ro" -v "$run/emb:/emb:ro" docker.io/library/alpine:3.22 sh -c 'apk add --no-cache libstdc++ libgomp >/dev/null 2>&1; /out/bge' 2>&1 | grep -vE "^\s*$" | tail -8
