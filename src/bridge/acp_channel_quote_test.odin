package main

import "core:encoding/json"
import "core:strings"
import "core:testing"
import contracts "odin_test:contracts"
import vault "odin_test:lib/vault"

@(test)
acp_channel_quote_preview_keeps_original_bounded_without_blocking_input :: proc(t: ^testing.T) {
	context.allocator=context.temp_allocator
	kr, ready := t5_keyring()
	defer vault.keyring_wipe(&kr)
	if !testing.expect(t,ready) do return
	sealed, ok := bridge_encrypt_vault_text(strings.concatenate({"Original text ",strings.repeat("界",contracts.CHANNEL_QUOTE_PREVIEW_RUNES)," DO NOT INCLUDE THIS TAIL"}),&kr)
	body, body_ok := bridge_encrypt_vault_text("new reply body",&kr)
	if !testing.expect(t,ok && body_ok) do return
	row := make(json.Object)
	row["message_id"]="msg_input"
	row["direction"]="user_to_agent"
	row["metadata"]=make(json.Object)
	row["body"]=body
	quote := make(json.Object)
	quote["status"]="available"
	quote["message_id"]="msg_original"
	quote["sealed_body"]=sealed
	row["channel_quote"]=quote
	prompt, opened := acp_chat_input_text(row,&kr)
	testing.expect(t,opened && strings.contains(prompt,"new reply body"))
	testing.expect(t,strings.contains(prompt,`quoted_message (source text): {"message_id":"msg_original","preview":"Original text `) &&
		!strings.contains(prompt,"DO NOT INCLUDE THIS TAIL") && !strings.contains(prompt,sealed))
	quote["sealed_body"]="vault:v2:missing:epoch:token"
	prompt, opened=acp_chat_input_text(row,&kr)
	testing.expect(t,opened && strings.contains(prompt,"quoted_message: original unavailable") && strings.contains(prompt,"new reply body"))
}
