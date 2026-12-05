package main

import "core:testing"
import contracts "odin_test:contracts"
import topicvault "odin_test:lib/topicvault"


@(test)
test_ctl_topic_question_only_preserves_role_without_consuming_positionals :: proc(t: ^testing.T) {
	context.allocator=context.temp_allocator
	args := []string{"ham-ctl","topic","create","--key","deployment","--role","tmpl_worker","--scope","project","--title","How do we deploy?"}
	cmd := command_tokens(args)
	if !testing.expect_value(t,len(cmd),2) do return
	_,_,_,removed:=ctl_removed_role_flag(cmd[:],args)
	testing.expect(t,!removed)
	verb, request:=ctl_topic_params(cmd[1:],args)
	testing.expect(t,verb=="create" && request.title=="How do we deploy?" && request.role=="tmpl_worker")
	testing.expect(t,request.project_id=="" && request.content=="" && request.sections==nil && !request.clear_sections)
	inputs:=command_tokens({"ham-ctl","topic","create","--content-file","answer.md","--sections-file","sections.json","--session-cookie-file","session"})
	testing.expect_value(t,len(inputs),2)
}

@(test)
test_ctl_topic_archive_consumes_reason_and_keeps_the_whole_batch :: proc(t: ^testing.T) {
	context.allocator=context.temp_allocator
	args := []string{"ham-ctl", "topic", "archive", "ktop_one", "--reason", "duplicate drafts", "ktop_two"}
	cmd := command_tokens(args)
	if !testing.expect_value(t, len(cmd), 4) do return
	verb, request := ctl_topic_params(cmd[1:], args)
	testing.expect(t, verb == "archive" && request.reason == "duplicate drafts" && len(request.topic_ids) == 2 &&
		request.topic_ids[0] == "ktop_one" && request.topic_ids[1] == "ktop_two")
	list_args := []string{"ham-ctl", "topic", "list", "--include-archived"}
	list_cmd := command_tokens(list_args)
	_, listed := ctl_topic_params(list_cmd[1:], list_args)
	testing.expect(t, listed.include_archived)
}

@(test)
test_ctl_topic_batch_preserves_revision_and_refuses_unknown_fields :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	args := []string{"ham-ctl", "topic", "batch", "--file", "sweep.json", "--reason", "curation"}
	testing.expect_value(t, len(command_tokens(args)), 2)
	entries: []contracts.Topic_Batch_Entry
	if !testing.expect(t, topicvault.batch_entries_decode(`[{"action":"replace","topic_id":"ktop_one","expected_revision":17,"clear_sections":true}]`, &entries) &&
		len(entries) == 1) {
		return
	}
	testing.expect_value(t, entries[0].expected_revision, 17)
	testing.expect(t, entries[0].clear_sections)
	testing.expect(t, !topicvault.batch_entries_decode(`[{"action":"metadata","expected_revison":17}]`, &entries))
	testing.expect(t, !topicvault.batch_entries_decode(`[{"action":"metadata","expected_revision":17.1}]`, &entries))
	if !testing.expect(t, topicvault.batch_entries_decode(`[{"action":"replace","sections":[]}]`, &entries)) do return
	testing.expect(t, entries[0].clear_sections && entries[0].sections == nil)
}
