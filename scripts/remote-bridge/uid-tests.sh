#!/usr/bin/env bash
# C3.4 agent uid separation: run the real-uid tests (src/bridge/remote_uid_linux_test.odin)
# and the portable ones (remote_uid_test.odin) as root in a Linux container, where the uid
# helper really switches to box (1001) and the bridge's thread really is heimdall (1000).
#
#   scripts/remote-bridge/uid-tests.sh [extra test names, comma separated]
#
# Needs podman and an image with Odin, git and the static native libs: by default
# localhost/ham-linuxtest:1 (alpine; Odin in /opt/odin, scripts/unix/build-native-libs.sh
# output in /opt/native-libs). Override with HAM_LINUXTEST_IMAGE. Nothing is pulled.
# --init gives the container a PID 1 that reaps orphans, so a quiesced process is gone.
set -euo pipefail
root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd -P)
image=${HAM_LINUXTEST_IMAGE:-localhost/ham-linuxtest:1}
names=main.remote_uid_linux_agent_cannot_read_bridge_environ_keyring_wrap_key_blob_inputs_or_local_tokens
names+=,main.remote_uid_linux_helper_refuses_any_caller_but_uid_1000_and_any_target_but_box
names+=,main.remote_uid_linux_box_cannot_replace_an_outbound_bundle_after_the_hand_off
names+=,main.remote_uid_linux_quiesce_as_box_stops_every_box_process_and_nothing_else
names+=,main.remote_uid_linux_agents_read_and_write_their_worktrees_and_planted_config_never_runs_as_the_bridge
names+=,main.remote_uid_linux_agent_reaches_the_bridge_socket_as_box
names+=,main.remote_uid_linux_remote_entry_runs_the_bridge_as_heimdall_with_the_boot_values_on_fd_3
names+=,main.remote_uid_linux_a_git_dir_box_redirects_never_leaks_or_writes_a_bridge_file
names+=,main.remote_uid_linux_box_never_holds_the_hand_off_descriptor
names+=,main.remote_uid_linux_an_agent_can_still_run_ham_ctl_lease_next_and_submit_as_box
names+=,main.remote_uid_linux_a_granted_lease_leaves_the_run_dir_and_task_md_readable_by_box
names+=,main.remote_uid_planted_repo_config_never_runs_as_the_bridge_on_wip_commit_push_fetch_or_merge
names+=,main.remote_uid_bridge_never_runs_git_in_a_box_owned_repo
names+=,main.remote_uid_helper_refuses_any_caller_but_the_bridge_uid_and_any_target_but_box
names+=,main.remote_uid_outbound_bundle_is_written_by_the_helper_from_box_stdout
names+=,main.remote_uid_outbound_bundle_over_the_limit_is_refused_and_removed
names+=,main.remote_uid_worktree_markers_never_follow_a_git_dir_box_redirects
names+=,main.remote_uid_quiescing_agents_moves_to_the_helper_and_stops_them_within_5_s
names+=,main.remote_uid_local_bridges_unchanged
names+=,main.remote_uid_entry_layout_and_bridge_env
names+=,main.remote_uid_no_git_runner_bypasses_the_routing
if [[ -n ${1:-} ]]; then names+=",$1"; fi
curl_version=$(sed -n 's/.*"version": *"\([^"]*\)".*/\1/p' "$root/nix/libcurl-pin.json" | head -n1)
exec podman run --rm --init -v "$root:/src:ro" -w /src -e HEIMDALL_UID_TESTS=1 "$image" sh -c '
	set -e
	mkdir -p /tmp/c34
	odin test /src/src/bridge -collection:odin_test=/src/src \
		-define:HAM_CURL_VERSION='"$curl_version"' -define:HAM_CURL_STATIC=true -define:HAM_LIBC_MUSL=true \
		-define:ODIN_TEST_THREADS=1 "-define:ODIN_TEST_NAMES='"$names"'" \
		-out:/tmp/c34/bridge-tests \
		"-extra-linker-flags:-static -no-pie -Wl,-z,stack-size=8388608 -L/opt/native-libs/lib"
'
