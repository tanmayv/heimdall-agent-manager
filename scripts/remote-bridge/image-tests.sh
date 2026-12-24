#!/usr/bin/env bash
# C3.5 tests that run INSIDE the remote-bridge image (src/bridge/remote_uid_linux_test.odin
# remote_image_*): the image's users, git and production layout, as root (the test runs
# the uid helper in-process, as remote-entry's helper does, and its "bridge" thread as
# heimdall).
#
#   scripts/remote-bridge/image-tests.sh [extra test names, comma separated]
#
# The static test binary is built in the builder image (HAM_LINUXTEST_IMAGE, default
# localhost/ham-linuxtest:1, as uid-tests.sh), then run in C35_IMAGE (default
# localhost/heimdall-remote-bridge:c35, from local-run.sh build) with HEIMDALL_IMAGE_TESTS=1.
set -euo pipefail
here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
# shellcheck source=lib.sh
source "$here/lib.sh"
root=$(cd -- "$here/../.." && pwd -P)
builder=${HAM_LINUXTEST_IMAGE:-localhost/ham-linuxtest:1}
image=${C35_IMAGE:-localhost/heimdall-remote-bridge:c35}
names=main.remote_image_clone_a_test_repo_on_the_first_lease
if [[ -n ${1:-} ]]; then names+=",$1"; fi
curl_version=$(sed -n 's/.*"version": *"\([^"]*\)".*/\1/p' "$root/nix/libcurl-pin.json" | head -n1)
mkdir -p "$here/.build/image-tests"
# odin test builds and runs; outside the image every remote_image_* test skips.
pm run --rm -v "$root:/src:ro" -v "$here/.build/image-tests:/out" -w /src "$builder" sh -c '
	set -e
	odin test /src/src/bridge -collection:odin_test=/src/src \
		-define:HAM_CURL_VERSION='"$curl_version"' -define:HAM_CURL_STATIC=true -define:HAM_LIBC_MUSL=true \
		-define:ODIN_TEST_THREADS=1 "-define:ODIN_TEST_NAMES='"$names"'" \
		-out:/out/bridge-image-tests -keep-executable \
		"-extra-linker-flags:-static -no-pie -Wl,-z,stack-size=8388608 -L/opt/native-libs/lib"
' > "$here/.build/image-tests/build.log" 2>&1 || { tail -30 "$here/.build/image-tests/build.log" >&2; exit 1; }
pm run --rm --security-opt label=disable -v "$here/.build/image-tests:/t:ro" -e HEIMDALL_IMAGE_TESTS=1 \
	--entrypoint /t/bridge-image-tests "$image"
