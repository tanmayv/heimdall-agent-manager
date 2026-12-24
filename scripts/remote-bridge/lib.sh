# Shared by the C3.5 harness scripts (build-bundle.sh, local-run.sh, local-tests.sh,
# image-tests.sh): every podman call goes through pm, so C35_PODMAN_CONNECTION (a podman
# connection name; default: podman's default connection) applies to all of them.
pm() { if [[ -n ${C35_PODMAN_CONNECTION:-} ]]; then podman -c "$C35_PODMAN_CONNECTION" "$@"; else podman "$@"; fi; }
# The image platform (C6.2 follow-up): the podman machine's own architecture by default, so
# the harness never runs an emulated image. A base image tag pulled earlier for another
# architecture (an E8 Cloudflare build pulls linux/amd64) is otherwise reused as is by
# an unpinned build. C35_PLATFORM=linux/amd64 asks for amd64 explicitly (E8 deploys).
c35_platform() { if [[ -n ${C35_PLATFORM:-} ]]; then echo "$C35_PLATFORM"; else echo "linux/$(pm info --format '{{.Host.Arch}}')"; fi; }
