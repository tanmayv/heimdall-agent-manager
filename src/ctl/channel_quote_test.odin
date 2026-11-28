package main

import "core:strings"
import "core:testing"
import contracts "odin_test:contracts"
import vault "odin_test:lib/vault"

@(test)
test_channel_quote_chat_read_discloses_only_a_bounded_preview :: proc(t: ^testing.T) {
	secret := strings.concatenate({"Original ",strings.repeat("界",contracts.CHANNEL_QUOTE_PREVIEW_RUNES,context.temp_allocator)," EXCLUDED TAIL"},context.temp_allocator)
	sealed, ok := vault.seal_string(secret,tkr(TEST_CHAT_VAULT_KEY),context.temp_allocator)
	if !testing.expect(t,ok) do return
	payload := strings.concatenate({
		`{"ok":true,"data":{"data":{"messages":[{"body":"follow-up","channel_quote":{"status":"available","message_id":"msg_original","sealed_body":"`,
		sealed,`"}}]}}}`,
	},context.temp_allocator)
	opened := ctl_channel_quote_previews(payload,tkr(TEST_CHAT_VAULT_KEY))
	testing.expect(t,strings.contains(opened,`"preview":"Original `) && strings.contains(opened,`"body":"follow-up"`))
	testing.expect(t,!strings.contains(opened,"EXCLUDED TAIL") && !strings.contains(opened,sealed))
	locked := ctl_channel_quote_previews(payload,nil)
	testing.expect(t,strings.contains(locked,`"status":"unavailable"`) &&
		!strings.contains(locked,"msg_original") && !strings.contains(locked,sealed))
}
