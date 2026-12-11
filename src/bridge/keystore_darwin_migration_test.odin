#+build darwin
package main

import "core:fmt"
import "core:testing"
import "core:time"

// The ai.brolabs rename: a secret stored only under the legacy works.earendil
// service is found, copied to the new service and the legacy item removed. Uses
// the .test service names, never a production item.
@(test)
test_keystore_darwin_migrates_legacy_item :: proc(t: ^testing.T) {
	id := fmt.tprintf("brg_migration_test_%d", time.tick_now()._nsec)
	defer {
		_ = keychain_delete(keychain_legacy_service(.Identity), id)
		_ = keychain_delete(keychain_service(.Identity), id)
	}
	secret := []byte{1, 2, 3, 4, 5, 6, 7, 8}
	if rc := keychain_upsert(keychain_legacy_service(.Identity), id, secret); rc != 0 {
		// No usable login keychain on this host (headless runner).
		fmt.printfln("skipping: cannot write a test keychain item (OSStatus %d)", rc)
		return
	}

	buf: [64]byte
	n, status := keystore_os_read_secret_status(.Identity, id, buf[:])
	testing.expect_value(t, status, Keystore_Read_Status.Found)
	testing.expect_value(t, n, len(secret))

	_, legacy := keychain_read(keychain_legacy_service(.Identity), id, buf[:])
	testing.expect_value(t, legacy, Keystore_Read_Status.Not_Found)
	m, current := keychain_read(keychain_service(.Identity), id, buf[:])
	testing.expect_value(t, current, Keystore_Read_Status.Found)
	testing.expect_value(t, m, len(secret))

	// A write drops a legacy item, so a stale one is never migrated later.
	testing.expect_value(t, keychain_upsert(keychain_legacy_service(.Identity), id, secret), 0)
	testing.expect_value(t, keystore_os_write_secret(.Identity, id, []byte{9, 9}), 0)
	_, legacy = keychain_read(keychain_legacy_service(.Identity), id, buf[:])
	testing.expect_value(t, legacy, Keystore_Read_Status.Not_Found)

	testing.expect(t, keystore_os_delete_secret(.Identity, id))
	_, current = keychain_read(keychain_service(.Identity), id, buf[:])
	testing.expect_value(t, current, Keystore_Read_Status.Not_Found)
}
