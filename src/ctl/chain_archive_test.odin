package main

import "core:testing"

@(test)
test_archive_hygiene_cursor_does_not_select_a_chain :: proc(t: ^testing.T) {
	args := []string{"ham-ctl","task-chain","archive-readiness","--after","chain_cursor"}
	tokens := command_tokens(args)
	defer delete(tokens)
	id, after := chain_archive_cli_params(args,pos(tokens[:],2))
	testing.expect_value(t,id,"")
	testing.expect_value(t,after,"chain_cursor")
}
