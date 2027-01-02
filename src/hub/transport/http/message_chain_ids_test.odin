package http

import "core:testing"

// chain_ids are the chains a chat message is about; clients may send only that
// label and voice routing fields.
@(test)
test_user_message_chain_ids :: proc(t: ^testing.T) {
	check :: proc(t: ^testing.T, body, want: string, valid := true, loc := #caller_location) {
		got, ok := user_message_metadata(body)
		testing.expect_value(t, ok, valid, loc)
		if valid do testing.expect_value(t, got, want, loc)
	}
	check(t, `{"body":"hi"}`, "")
	check(t, `{"metadata":{"chain_ids":["chain_a","chain_b","chain_a"],"reply_origin":1}}`, `{"chain_ids":["chain_a","chain_b"]}`)
	check(t, `{"metadata":{"chain_ids":[],"other":1}}`, "")
	check(t, `{"metadata":{"voice":{"source":"call"},"chain_ids":["chain_a"]}}`, `{"voice":{"source":"call"},"chain_ids":["chain_a"]}`)
	check(t, `{"metadata":{"chain_ids":"chain_a"}}`, "", false)
	check(t, `{"metadata":{"chain_ids":["chain_a\"],\"x\":[\""]}}`, "", false)
	check(t, `{"metadata":{"chain_ids":["task_a"]}}`, "", false)
	testing.expect_value(t, message_metadata_with_chains(`{"options":["a"]}`, {"chain_a"}), `{"options":["a"],"chain_ids":["chain_a"]}`)
}
