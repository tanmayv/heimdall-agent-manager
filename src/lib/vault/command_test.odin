package vault

import "core:mem"
import "core:testing"

@(private = "file")
command_test_keyring :: proc(t: ^testing.T, epoch: u32 = 2) -> Vault_Keyring {
	key: [KEY_BYTES]byte
	for i in 0 ..< KEY_BYTES do key[i] = u8(0x40 + i)
	kr, ok := keyring_from_single_key("usr_cmd", Vault_Id{1, 2, 3, 4, 5, 6, 7, 8}, epoch, key[:])
	testing.expect(t, ok)
	return kr
}

@(test)
test_command_and_content_tokens_never_cross :: proc(t: ^testing.T) {
	kr := command_test_keyring(t)
	defer keyring_wipe(&kr)
	cmd, ok := seal_command_string(`{"cmd":"id"}`, &kr, context.temp_allocator)
	testing.expect(t, ok && is_armored(cmd))
	plain, res := open_command(cmd, &kr, kr.current_epoch, context.temp_allocator)
	testing.expect(t, res == .Ok && plain == `{"cmd":"id"}`)
	_, as_content := open(cmd, &kr, context.temp_allocator)
	testing.expect_value(t, as_content, Open_Result.Auth_Failed)

	content, _ := seal_string(`{"cmd":"id"}`, &kr, context.temp_allocator)
	_, as_command := open_command(content, &kr, kr.current_epoch, context.temp_allocator)
	testing.expect_value(t, as_command, Open_Result.Auth_Failed)
}

@(test)
test_command_epoch_floor :: proc(t: ^testing.T) {
	kr := command_test_keyring(t, 2)
	defer keyring_wipe(&kr)
	cmd, _ := seal_command_string("x", &kr, context.temp_allocator)
	_, res := open_command(cmd, &kr, 3, context.temp_allocator)
	testing.expect_value(t, res, Open_Result.Unknown_Epoch)
}

@(private = "file", thread_local)
command_test_backing: Vault_Keyring

@(test)
test_delegated_keyring_cannot_seal_or_open_commands :: proc(t: ^testing.T) {
	command_test_backing = command_test_keyring(t)
	defer keyring_wipe(&command_test_backing)
	oracle := Keyring_Oracle{
		seal = proc(plaintext: []byte, allocator: mem.Allocator) -> (string, bool) { return seal(plaintext, &command_test_backing, allocator) },
		open = proc(token: string, allocator: mem.Allocator) -> (string, Open_Result) { return open(token, &command_test_backing, allocator) },
		call = proc(op, params: string, allocator: mem.Allocator) -> (string, bool) { return "", false },
	}
	delegated, ok := keyring_from_oracle("usr_cmd", command_test_backing.vault_id, command_test_backing.current_epoch, &oracle)
	defer keyring_wipe(&delegated)
	if !testing.expect(t, ok) do return
	_, sealed := seal_command_string("x", &delegated, context.temp_allocator)
	testing.expect(t, !sealed, "a delegated keyring has no command seal")
	// What the delegate CAN seal is content, which the command opener refuses.
	content, content_ok := seal_string(`{"cmd":"id"}`, &delegated, context.temp_allocator)
	testing.expect(t, content_ok)
	_, res := open_command(content, &command_test_backing, command_test_backing.current_epoch, context.temp_allocator)
	testing.expect_value(t, res, Open_Result.Auth_Failed)
	cmd, _ := seal_command_string("x", &command_test_backing, context.temp_allocator)
	_, delegated_open := open_command(cmd, &delegated, 0, context.temp_allocator)
	testing.expect_value(t, delegated_open, Open_Result.No_Keyring)
}
