package main

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:unicode/utf8"

CHANNEL_HELP :: `ham-ctl channel read [--limit N]        Read your owner's unanswered messages from one channel (marks them read).
                                        Files they sent are saved as artifacts and listed in "attachments".
ham-ctl channel send --text <text>      Answer on the channel of the messages you read.
ham-ctl channel send --text-file <path> Same, text read from a UTF-8 file.
                                        Add --action <card-id> or --actions <ids> to a web text reply.
ham-ctl channel send --artifact <id> [--text <caption> | --text-file <path>]
                                        Send an artifact as a photo, document or voice note when the chat app takes it, otherwise as a link.
ham-ctl channel history [--limit N]     Recent messages on all channels in both directions, newest first.
Only a bot instance may use these verbs. Telegram and WhatsApp messages and files can be read by the provider and your Ninjy hub.`

print_help_channel :: proc() {
	fmt.println(CHANNEL_HELP)
}

// Params use the temporary allocator, including file bytes and JSON. No vault
// sealing occurs here: the channel transport explicitly accepts plaintext.
ctl_channel_params :: proc(verb: string, args: []string) -> (params, message: string) {
	switch verb {
	case "read", "history":
		limit, valid := strconv.parse_int(option_value(args, "--limit", "20"))
		maximum := 50
		if verb == "history" do maximum = 100
		if !valid || limit < 1 || limit > maximum do return "", fmt.tprintf("--limit must be between 1 and %d", maximum)
		data, marshal_err := json.marshal(struct {
				limit: int,
			}{limit}, allocator = context.temp_allocator)
		if marshal_err != nil do return "", "cannot encode channel limit"
		return string(data), ""
	case "send":
		text := option_value(args, "--text", "")
		path := option_value(args, "--text-file", "")
		if has_flag(args, "--text") && has_flag(args, "--text-file") do return "", "use either --text or --text-file"
		if path != "" {
			data, err := os.read_entire_file(path, context.temp_allocator)
			if err != nil do return "", "cannot read --text-file"
			text = string(data)
		}
		if has_flag(args, "--artifact") && option_value(args, "--artifact", "") == "" do return "", "--artifact requires an artifact id"
		if text == "" && !has_flag(args, "--artifact") do return "", "channel send requires --text or --text-file"
		context.allocator = context.temp_allocator
		actions := collect_multi_values(args, "--actions", "--action")
		defer delete(actions)
		has_actions := has_flag(args, "--actions") || has_flag(args, "--action")
		if has_actions && len(actions) == 0 do return "", "--action requires a card id"
		if has_actions && has_flag(args, "--artifact") do return "", "--action requires a web text reply"
		data, err := json.marshal(struct {
				text: string,
				action_ids: []string `json:"action_ids,omitempty"`,
			}{text, actions[:]}, allocator = context.temp_allocator)
		if err != nil do return "", "cannot encode channel text"
		return string(data), ""
	}
	return "", "unknown channel verb"
}

ctl_v2_channel :: proc(endpoint, token: string, tokens, args: []string) {
	verb := pos(tokens, 0)
	if verb == "" || has_flag(args, "--help") {
		print_help_channel()
		return
	}
	params, message := ctl_channel_params(verb, args)
	if message != "" {
		data, _ := json.marshal(struct {
				ok:      bool,
				message: string,
			}{false, message}, allocator = context.temp_allocator)
		fmt.println(string(data))
		os.exit(1)
	}
	if verb == "read" || verb == "history" {
		ctl_channel_read_media(endpoint, token, verb, params, args)
	} else if verb == "send" && has_flag(args, "--artifact") {
		ctl_channel_send_artifact(
			endpoint,
			token,
			option_value(args, "--artifact", ""),
			ctl_channel_string(params, "text", ""),
			args,
		)
	} else {
		// Canonical owners never pass the legacy channel fence. Prepare and
		// author via ordinary chat only if a channel target is proven.
		if verb=="send" && !has_flag(args,"--action") && !has_flag(args,"--actions") {
			text := ctl_channel_string(params,"text","")
			if len(text)>0 && len(text)<=16384 && utf8.valid_string(text) {
				chat_args: []string
				when ODIN_TEST {
					if val := option_value(args,"--vault-keyring",""); val!="" do chat_args={"--vault-keyring",val}
				}
				canonical := ctl_agentmode_channel_reply_params(endpoint,token,"user",text,chat_args,require_channel=true)
				if canonical!="" {
					ctl_agent_call_task(endpoint,token,"agent.chat.send",canonical,args)
					return
				}
			}
		}
		ctl_agent_call_task(endpoint, token, fmt.tprintf("agent.channel.%s", verb), params, args)
	}
}
