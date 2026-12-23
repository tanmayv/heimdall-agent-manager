// Package procreap holds regression tests for child-process reaping in the
// pinned Odin toolchain's core:os (os.process_start / os.process_exec).
//
// The pinned dev-2026-09 core:os leaks zombie children on Darwin; the fix is
// vendored as nix/patches/odin-core-os-process-posix-reap.patch and applied by
// the flake (mkOdin) and scripts/ci/install-odin.sh (ci/pins.json odin.patches).
// The tests in procreap_darwin_test.odin fail on an unpatched toolchain:
//
//   odin test src/lib/procreap -collection:odin_test=src -out:$HOME/.cache/heimdall-tests/procreap
//
// The package has no runtime code: nothing imports it.
package procreap
