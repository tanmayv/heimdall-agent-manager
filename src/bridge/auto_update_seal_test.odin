#+build !windows
package main

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"

// Automatic updates change only from the user's seal: reading the setting is
// open, a write needs a sealed_op of kind auto_update_config for this bridge, and
// the value comes from the seal, never from the relayed frame.
@(test)
test_auto_update_config_write_needs_the_users_seal :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex)
	defer sync.mutex_unlock(&bridge_test_config_mutex)
	f := sealed_test_open()
	defer sealed_test_close(&f)

	// Its own directory: the atomic write makes the config directory owner-only.
	dir := fmt.tprintf("/tmp/ham_auto_update_seal_%s", sealed_test_nonce()[:12])
	testing.expect(t, os.make_directory(dir) == nil)
	defer os.remove_all(dir)
	path := fmt.tprintf("%s/config.toml", dir)
	original := "[bridge]\nauto_update_enabled = true\n"
	testing.expect(t, os.write_entire_file(path, original) == nil)
	file_text :: proc(path: string) -> string {
		data, _ := os.read_entire_file(path, context.temp_allocator)
		return string(data)
	}

	// Read: open, reports the file.
	read := bridge_auto_update_config_apply(path, `{"type":"auto_update_config","command_id":"c0","write":false}`)
	testing.expect(t, read.ok && read.enabled)

	// Unsealed write: refused, file untouched.
	unsealed := bridge_auto_update_config_apply(path, `{"type":"auto_update_config","command_id":"c1","write":true,"enabled":false}`)
	testing.expect(t, !unsealed.ok && unsealed.enabled)
	testing.expectf(t, strings.contains(unsealed.error, "must be sealed"), "got %q", unsealed.error)
	testing.expect_value(t, file_text(path), original)

	frame :: proc(sealed: string, enabled: bool) -> string {
		return fmt.tprintf(`{{"type":"auto_update_config","command_id":"c2","write":true,"enabled":%v,"sealed_op":%q}}`, enabled, sealed)
	}
	// A seal for another operation, another bridge, or without the value: refused.
	refused := []string{
		sealed_test_seal(sealed_test_doc("browser_config", SEALED_TEST_BRIDGE, `{"enabled":false}`)),
		sealed_test_seal(sealed_test_doc("auto_update_config", SEALED_TEST_BRIDGE, `{"enabled":false}`, bridge_id = "brg_other")),
		sealed_test_seal(sealed_test_doc("auto_update_config", "brg_other", `{"enabled":false}`)),
		sealed_test_seal(sealed_test_doc("auto_update_config", SEALED_TEST_BRIDGE, `{}`)),
		sealed_test_seal(sealed_test_doc("auto_update_config", SEALED_TEST_BRIDGE, `{"enabled":"false"}`)),
	}
	for sealed, i in refused {
		r := bridge_auto_update_config_apply(path, frame(sealed, false))
		testing.expectf(t, !r.ok && r.enabled, "case %d: refused", i)
		testing.expect_value(t, file_text(path), original)
	}

	// The user's seal: the value comes from the seal, not from the frame.
	sealed := sealed_test_seal(sealed_test_doc("auto_update_config", SEALED_TEST_BRIDGE, `{"enabled":false}`))
	saved := bridge_auto_update_config_apply(path, frame(sealed, true))
	testing.expectf(t, saved.ok && !saved.enabled, "sealed write applies: %v", saved)
	testing.expect(t, strings.contains(file_text(path), "auto_update_enabled = false"))

	// A seal is single-use: replaying it is refused.
	testing.expect(t, os.write_entire_file(path, original) == nil)
	replay := bridge_auto_update_config_apply(path, frame(sealed, true))
	testing.expect(t, !replay.ok && replay.enabled)
}
