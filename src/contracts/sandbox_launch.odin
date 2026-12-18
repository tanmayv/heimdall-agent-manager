package contracts

// The ham-sandbox image this release launches (docs/specs/sandboxed-agents.md
// §5.9): repo:ver@sha256:<digest>, stamped into the bridge by the release build
// from the sandbox-image workflow's recorded reference (-define:HAM_SANDBOX_IMAGE).
// Empty (development builds) means no sandbox launch unless the operator sets
// HEIMDALL_SANDBOX_IMAGE to a digest reference whose version label matches.
SANDBOX_IMAGE_RELEASE_REF :: #config(HAM_SANDBOX_IMAGE, "")

// Local method a sandbox wrapper calls once to turn its bridge connection into
// the instance's channel (bridge sandbox_launcher.odin).
SANDBOX_ATTACH_METHOD :: "agent.sandbox.attach"
