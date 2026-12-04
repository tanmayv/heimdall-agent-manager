package main

import "core:testing"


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
