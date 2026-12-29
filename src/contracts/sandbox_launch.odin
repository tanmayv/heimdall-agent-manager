package contracts

// The ham-sandbox image this release launches (docs/specs/sandboxed-agents.md
// §5.9): repo:ver@sha256:<digest>, stamped into the bridge by the release build
// from the sandbox-image workflow's recorded reference (-define:HAM_SANDBOX_IMAGE).
// Empty (development builds) means no sandbox launch unless the operator sets
// HEIMDALL_SANDBOX_IMAGE to a digest reference whose version label matches.
SANDBOX_IMAGE_RELEASE_REF :: #config(HAM_SANDBOX_IMAGE, "")

// sandbox_image_ref_select: a release build launches only its stamped image; the
// HEIMDALL_SANDBOX_IMAGE override applies to development builds (no stamp) only.
sandbox_image_ref_select :: proc(release_ref, env_override: string) -> string {
	if release_ref != "" do return release_ref
	return env_override
}

// Local method a sandbox wrapper calls once to turn its bridge connection into
// the instance's channel (bridge sandbox_launcher.odin).
SANDBOX_ATTACH_METHOD :: "agent.sandbox.attach"
// The wrapper asks the bridge to checkpoint the box before its wall-clock stop
// (REQ-SBX-RES-3). Same caller authentication as attach; the reply is
// {"checkpointed":bool} and the connection is closed.
SANDBOX_PRE_STOP_METHOD :: "agent.sandbox.pre_stop"

// macOS (Podman VM) launch path, docs/specs/sandboxed-agents.md §5.3 (MR2).
// The Mac wrapper asks for the authenticated stream with
// {"method":"agent.sandbox.attach","params":{"transport":"stream"}}; the bridge
// replies {"stream":{"port":N,"instance":ID,"token_hash":H,"secret":HEX}} and
// closes the connection.
SANDBOX_ATTACH_TRANSPORT_STREAM :: "stream"
// gvproxy's address for the Mac's 127.0.0.1, as seen from the Podman VM.
SANDBOX_VM_GATEWAY :: "192.168.127.254"
// known_hosts alias for the VM's pinned ssh host key (the forwarded port changes).
SANDBOX_VM_HOST_KEY_ALIAS :: "heimdall-podman-vm"
// First token of the line the wrapper writes to `ham-ctl sandbox vm-hold`'s stdin:
//   HAMVM1 <port> <instance> <token_hash> <secret hex>
SANDBOX_VM_HOLD_MAGIC :: "HAMVM1"

// Apple container runtime (REQ-SBX-APL-4/5): the box's forwarder listens on
// SANDBOX_APPLE_BOX_CHANNEL_SOCK (on the box's own writable rootfs: Apple's
// --publish-socket does not relay sockets on tmpfs or virtiofs, S2) and reads
// its one-time channel secret from SANDBOX_APPLE_BOX_SECRET_FILE, inside a
// read-only mount of a bridge-owned 0700 directory. The bridge deletes the file
// on the host once the channel exists or the launch gives up.
SANDBOX_APPLE_BOX_CHANNEL_SOCK :: "/home/box/.heimdall/ch.sock"
SANDBOX_APPLE_BOX_SECRET_DIR   :: "/run/heimdall-channel"
SANDBOX_APPLE_BOX_SECRET_FILE  :: "/run/heimdall-channel/channel"
SANDBOX_APPLE_SECRET_FILE_NAME :: "channel"
