package main

import "core:crypto"
import "core:encoding/json"
import "core:strings"
import "core:unicode/utf8"
import contracts "odin_test:contracts"
import jsonx "odin_test:lib/jsonx"
import vault "odin_test:lib/vault"

// Chat read is a structured text response. Do not pass unbounded original
// bodies to agents, or rewrite arbitrary JSON responses on other CLI paths.
ctl_channel_quote_previews :: proc(response: string, keyring: ^vault.Vault_Keyring) -> string {
	if !strings.contains(response,`"channel_quote"`) || !utf8.valid_string(response) do return response
	tree, ok := jsonx.parse_body(response,context.temp_allocator)
	if !ok do return response
	root, _ := tree.(json.Object)
	data, _ := root["data"].(json.Object)
	if inner, has_inner := data["data"].(json.Object); has_inner do data=inner
	messages, _ := data["messages"].(json.Array)
	changed := false
	for value in messages {
		row, is_row := value.(json.Object)
		if !is_row do continue
		quote, has_quote := row["channel_quote"].(json.Object)
		if !has_quote do continue
		sealed, _ := quote["sealed_body"].(json.String)
		if sealed=="" do continue
		changed=true
		delete_key(&quote,"sealed_body")
		preview, ready := ctl_channel_quote_preview(string(sealed),keyring)
		if !ready {
			quote["status"]="unavailable"
			delete_key(&quote,"message_id")
		} else do quote["preview"]=preview
		row["channel_quote"]=quote
	}
	if !changed do return response
	marshaled, err := json.marshal(tree,allocator=context.temp_allocator)
	return string(marshaled) if err==nil else response
}

@(private="file")
ctl_channel_quote_preview :: proc(sealed: string, keyring: ^vault.Vault_Keyring) -> (string,bool) {
	if keyring==nil do return "",false
	text, opened := vault.open(sealed,keyring,context.temp_allocator)
	if opened!=.Ok do return "",false
	defer crypto.zero_explicit(raw_data(text),len(text))
	return contracts.channel_quote_preview(text),true
}
