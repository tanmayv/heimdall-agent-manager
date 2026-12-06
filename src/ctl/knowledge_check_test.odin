package main

import "core:testing"

// REQ-TOPQ-5: show needs no flags; closing needs --check and a valid outcome.
@(test)
test_ctl_knowledge_check_params :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	show := ctl_knowledge_check_params({}, "chain_1")
	testing.expect_value(t, show, `{"chain_id":"chain_1"}`)
	own := ctl_knowledge_check_params({}, "")
	testing.expect_value(t, own, `{}`)
	close := ctl_knowledge_check_params({"--check", "chain_1:3", "--outcome", "discarded"}, "chain_1")
	testing.expect_value(t, close, `{"chain_id":"chain_1","check_id":"chain_1:3","outcome":"discarded"}`)
	for bad in ([][]string{{"--outcome", "acted"}, {"--check", "chain_1:3"}, {"--check", "chain_1:3", "--outcome", "ignored"}, {"--note", "x"}}) {
		testing.expect_value(t, ctl_knowledge_check_params(bad, "chain_1"), "")
	}
}
