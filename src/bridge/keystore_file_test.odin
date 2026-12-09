package main

import "core:os"
import "core:strings"
import "core:testing"

@(test)
keystore_file_round_trip_is_private_and_scoped :: proc(t: ^testing.T) {
	dir := strings.concatenate({os.get_env_alloc("TMPDIR", context.temp_allocator), "/ham-keystore-file-test"}, context.temp_allocator)
	_ = os.remove_all(dir)
	defer _ = os.remove_all(dir)
	name := "brg_test_0001_0123456789abcdef0123456789abcdef"

	buf: [64]byte
	n, st := keystore_file_read(dir, .Keyring, name, buf[:])
	testing.expect_value(t, st, Keystore_Read_Status.Not_Found)

	testing.expect_value(t, keystore_file_write(dir, .Keyring, name, transmute([]byte)string("key-1")), 0)
	testing.expect_value(t, keystore_file_write(dir, .Keyring, name, transmute([]byte)string("key-two")), 0) // replaces
	n, st = keystore_file_read(dir, .Keyring, name, buf[:])
	testing.expect_value(t, st, Keystore_Read_Status.Found)
	testing.expect_value(t, string(buf[:n]), "key-two")

	// Slots never share a file.
	_, st = keystore_file_read(dir, .Identity, name, buf[:])
	testing.expect_value(t, st, Keystore_Read_Status.Not_Found)

	path, _ := keystore_file_path(dir, .Keyring, name)
	info, err := os.stat(path, context.temp_allocator)
	testing.expect(t, err == nil, "keyring file exists")
	testing.expect(t, info.mode & {.Read_Group, .Write_Group, .Read_Other, .Write_Other} == {}, "file is owner-only")

	// A name that could leave the directory is refused.
	testing.expect(t, keystore_file_write(dir, .Keyring, "../escape", transmute([]byte)string("x")) != 0, "path traversal refused")
	// A value that does not fit the caller's buffer is an error, never a truncation.
	small: [3]byte
	_, st = keystore_file_read(dir, .Keyring, name, small[:])
	testing.expect_value(t, st, Keystore_Read_Status.Error)

	testing.expect(t, keystore_file_delete(dir, .Keyring, name), "delete")
	testing.expect(t, keystore_file_delete(dir, .Keyring, name), "delete is idempotent")
	_, st = keystore_file_read(dir, .Keyring, name, buf[:])
	testing.expect_value(t, st, Keystore_Read_Status.Not_Found)
}
