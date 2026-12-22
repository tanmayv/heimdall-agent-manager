# Shared by the C3.5 harness scripts (build-bundle.sh, local-run.sh, local-tests.sh,
# image-tests.sh): every podman call goes through pm, so C35_PODMAN_CONNECTION (a podman
# connection name; default: podman's default connection) applies to all of them.
pm() { if [[ -n ${C35_PODMAN_CONNECTION:-} ]]; then podman -c "$C35_PODMAN_CONNECTION" "$@"; else podman "$@"; fi; }
