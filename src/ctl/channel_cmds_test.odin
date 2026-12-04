package main

import "core:encoding/json"
import "core:fmt"
import vault "odin_test:lib/vault"
import "core:os"
import "core:strings"
import "core:testing"

@(test)
test_channel_send_does_not_seal :: proc(t: ^testing.T) {
	text := "Hello \"owner\"\nhttps://example.com/ 🦊"
	params, err := ctl_channel_params("send", []string{"--text", text})
	testing.expect_value(t, err, "")
	value: struct {
		text: string,
	}
	testing.expect_value(t, json.unmarshal(transmute([]byte)params, &value, allocator = context.temp_allocator), nil)
	testing.expect_value(t, value.text, text)
	testing.expect(t, !strings.contains(params, "vault:v"))
	tmp, _ := os.temp_dir(context.temp_allocator)
	path := strings.concatenate({tmp, "/ham_ctl_a6_channel_text.txt"}, context.temp_allocator)
	testing.expect_value(t, os.write_entire_file(path, transmute([]byte)text), nil)
	defer os.remove(path)
	file_params, file_err := ctl_channel_params("send", []string{"--text-file", path})
	testing.expect_value(t, file_err, "")
	testing.expect_value(t, file_params, params)
}

@(test)
test_channel_verbs_build_params :: proc(t: ^testing.T) {
	tokens := command_tokens([]string{"ham-ctl", "--text", "history", "channel", "send"})
	defer delete(tokens)
	testing.expect_value(t, len(tokens), 2)
	if len(tokens) == 2 {
		testing.expect_value(t, tokens[0], "channel")
		testing.expect_value(t, tokens[1], "send")
	}
	for verb in ([]string{"read", "history"}) {
		for limit in ([]string{"1", "20", "50"}) {
			params, err := ctl_channel_params(verb, []string{"--limit", limit})
			testing.expect_value(t, err, "")
			testing.expect_value(t, params, strings.concatenate({`{"limit":`, limit, "}"}, context.temp_allocator))
		}
		params, err := ctl_channel_params(verb, nil)
		testing.expect_value(t, err, "")
		testing.expect_value(t, params, `{"limit":20}`)
		_, err = ctl_channel_params(verb, []string{"--limit", "0"})
		testing.expect(t, err != "")
		_, err = ctl_channel_params(verb, []string{"--limit", "invalid"})
		testing.expect(t, err != "")
	}
	_, err := ctl_channel_params("send", []string{"--text-file", "/nonexistent/a6.txt"})
	testing.expect_value(t, err, "cannot read --text-file")
	_, err = ctl_channel_params("send", []string{"--text", "hi", "--text-file", "file"})
	testing.expect(t, err != "")
}

@(test)
test_channel_help_text :: proc(t: ^testing.T) {
	for line in ([]string {
			"ham-ctl channel read [--limit N]        Read your owner's unanswered messages from one channel (marks them read).",
			"ham-ctl channel send --text <text>      Answer on the channel of the messages you read.",
			"ham-ctl channel send --text-file <path> Same, text read from a UTF-8 file.",
			"ham-ctl channel history [--limit N]     Recent messages on all channels in both directions, newest first.",
			"Only a bot instance may use these verbs. Telegram and WhatsApp messages and files can be read by the provider and your Ninjy hub.",
		}) {
		testing.expect(t, strings.contains(CHANNEL_HELP, line))
	}
}

@(test)
test_channel_send_artifact_flag_rules :: proc(t: ^testing.T) {
	params, err := ctl_channel_params("send", []string{"--artifact", "art"})
	testing.expect_value(t, err, "")
	testing.expect_value(t, params, `{"text":""}`)
	params, err = ctl_channel_params("send", []string{"--artifact", "art", "--text", "caption"})
	testing.expect_value(t, err, "")
	testing.expect_value(t, params, `{"text":"caption"}`)
	_, err = ctl_channel_params("send", []string{"--artifact", ""})
	testing.expect_value(t, err, "--artifact requires an artifact id")
	_, err = ctl_channel_params("send", []string{"--artifact"})
	testing.expect_value(t, err, "--artifact requires an artifact id")
	_, err = ctl_channel_params("send", []string{"--artifact", "art", "--text", "x", "--text-file", "x"})
	testing.expect_value(t, err, "use either --text or --text-file")
	_, err = ctl_channel_params("send", nil)
	testing.expect_value(t, err, "channel send requires --text or --text-file")
	testing.expect(t, strings.contains(CHANNEL_HELP, "Files they sent are saved as artifacts"))
	testing.expect(
		t,
		strings.contains(CHANNEL_HELP, "ham-ctl channel send --artifact <id> [--text <caption> | --text-file <path>]"),
	)
	testing.expect(t, strings.contains(CHANNEL_HELP, "Send an artifact as a photo, document or voice note"))
}


@(test)
test_channel_send_action_params :: proc(t: ^testing.T) {
	params, err := ctl_channel_params("send", []string{"--text", "review", "--actions", "crd_one,crd_two", "--action", "crd_three"})
	testing.expect_value(t, err, "")
	testing.expect_value(t, params, `{"text":"review","action_ids":["crd_one","crd_two","crd_three"]}`)
	params, err = ctl_channel_params("send", []string{"--text", "review"})
	testing.expect_value(t, err, "")
	testing.expect_value(t, params, `{"text":"review"}`)
	_, err = ctl_channel_params("send", []string{"--artifact", "art_one", "--action", "crd_one"})
	testing.expect(t, err != "")
}

@(test)
test_channel_text_delegates_to_chat_only_with_canonical_proof :: proc(t: ^testing.T) {
	context.allocator=context.temp_allocator
	key := tkr(TEST_CHAT_VAULT_KEY)
	owner := vault.keyring_user_id(key)
	with_scope := fmt.tprintf(`{{"ok":true,"data":{{"data":{{"scope":{{"owner_user_id":"%s","agent_instance_id":"inst_agent","conversation_id":"chat_owner","provider":"telegram","binding_id":"chb_x","binding_generation":2,"input_message_id":"msg_input","reply_message_id":"msg_chreply_x"}}}}}}}}%s`,owner,"\n")
	no_scope :: "{\"ok\":true,\"data\":{\"data\":{\"scope\":{}}}}\n"
	for expected in ([2]bool{true,false}) {
		response := with_scope if expected else no_scope
		fb := fake_bridge_start(t,{response,"{\"ok\":true,\"data\":{}}\n"})
		if fb==nil do return
		defer fake_bridge_stop(fb)
		clear :: "Canonical text fixture"
		ctl_v2_channel(fb.endpoint,"test-token",{"send"},{"--text",clear,"--vault-keyring",tkr_b64(TEST_CHAT_VAULT_KEY)})
		pre := fake_bridge_request(fb,0)
		testing.expect(t,strings.contains(pre,`"method":"agent.chat.prepare_reply"`) && !strings.contains(pre,clear))
		send := fake_bridge_request(fb,1)
		if expected {
			testing.expect(t,strings.contains(send,`"method":"agent.chat.send"`) && !strings.contains(send,clear))
			wire: struct {
				params: struct {body,channel_reply_id,input_message_id,source_proof: string},
			}
			if !testing.expect(t,json.unmarshal_string(strings.trim_space(send),&wire)==nil) do return
			plain, opened := vault.open(wire.params.body,key,context.temp_allocator)
			testing.expect(t,opened==.Ok && plain==clear && wire.params.channel_reply_id=="msg_chreply_x" &&
				wire.params.input_message_id=="msg_input" && len(wire.params.source_proof)==64)
		} else {
			testing.expect(t,strings.contains(send,`"method":"agent.channel.send"`) && strings.contains(send,clear))
		}
	}
}
