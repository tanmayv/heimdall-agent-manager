package vault

import "core:testing"

@(test)
test_control_job_scoped_operations_cannot_repurpose_consent :: proc(t:^testing.T) {
	context.allocator=context.temp_allocator
	read:="mcp:chains mcp:tasks:read"
	write:="mcp:chains mcp:tasks:write"
	testing.expect(t,control_job_scope_ok(CONTROL_SCOPE_BASE,"","read"))
	testing.expect(t,control_job_scope_ok(CONTROL_SCOPE_BASE,"","seal"))
	testing.expect(t,!control_job_scope_ok(CONTROL_SCOPE_BASE,"","seal_comment"))
	testing.expect(t,!control_job_scope_ok(CONTROL_SCOPE_BASE,"tasks.comment","seal_comment"))
	testing.expect(t,!control_job_scope_ok(read,"tasks.comment","seal_comment"))
	testing.expect(t,control_job_scope_ok(write,"tasks.comment","seal_comment"))
	testing.expect(t,!control_job_scope_ok(write,"tasks.comment","seal"))
	testing.expect(t,!control_job_scope_ok(write,"tasks.get","read"))
	testing.expect(t,control_job_scope_ok(read,"tasks.get","read"))
	testing.expect(t,!control_job_scope_ok(write,"messages.send","seal_comment"))
	testing.expect(t,control_job_scope_ok(write,"tasks.create","seal_task"))
	testing.expect(t,!control_job_scope_ok(read,"tasks.create","seal_task"))
	testing.expect(t,!control_job_scope_ok(CONTROL_SCOPE_BASE,"","seal_task"))
	testing.expect(t,control_job_scope_ok(write,"chains.update","seal_task"))
	testing.expect(t,!control_job_scope_ok(write,"chains.update","seal"))
	testing.expect(t,!control_job_scope_ok(read,"chains.update","seal_task"))
}

@(test)
test_control_message_sealing_requires_dedicated_scope :: proc(t:^testing.T) {
 scope:="mcp:chains mcp:chains:message"
 testing.expect(t,control_scopes_valid(scope))
 testing.expect(t,control_job_scope_ok(scope,"chains.message","seal_message"))
 for denied in ([]string{"mcp:chains","mcp:chains mcp:tasks:write","mcp:chains mcp:instances:control"}) do testing.expect(t,!control_job_scope_ok(denied,"chains.message","seal_message"))
 testing.expect(t,!control_job_scope_ok(scope,"tasks.comment","seal_message"))
 testing.expect(t,!control_job_scope_ok(scope,"chains.message","seal_comment"))
 testing.expect(t,!control_job_scope_ok(scope,"","seal_message"))
}

// A work record is a task written as an external agent: sealing its text needs
// both consents, and only its own fields are sealed.
@(test)
test_control_work_records_need_both_scopes :: proc(t:^testing.T) {
	context.allocator=context.temp_allocator
	both:="mcp:chains mcp:tasks:write mcp:claims"
	for tool in ([]string{"work.start","work.finish"}) {
		testing.expect(t,control_job_scope_ok(both,tool,"seal_resource"))
		for denied in ([]string{"mcp:chains","mcp:chains mcp:claims","mcp:chains mcp:tasks:write"}) do testing.expect(t,!control_job_scope_ok(denied,tool,"seal_resource"))
		testing.expect(t,!control_job_scope_ok(both,tool,"seal_task") && !control_job_scope_ok(both,tool,"read"))
	}
	kind,start:=control_resource_limits("work.start")
	testing.expect(t,kind=="work" && len(start)==4)
	_,finish:=control_resource_limits("work.finish")
	testing.expect(t,len(finish)==1 && finish[0]=="summary")
}

// work.pending is a task read: opened under mcp:tasks:read only, and only as
// pending_work records.
@(test)
test_control_pending_work_read_scope_and_kind :: proc(t:^testing.T) {
	context.allocator=context.temp_allocator
	testing.expect(t,control_job_scope_ok("mcp:chains mcp:tasks:read","work.pending","read"))
	testing.expect(t,!control_job_scope_ok("mcp:chains mcp:claims","work.pending","read"))
	testing.expect(t,!control_job_scope_ok("mcp:chains mcp:tasks:read","work.pending","seal_resource"))
	testing.expect(t,control_catalog_tool_kind("work.pending")=="pending_work")
	kind,known:=control_catalog_kind("pending_work")
	testing.expect(t,known && kind==.Pending_Work)
	fields,text:=control_record_fields(.Pending_Work)
	testing.expect(t,len(fields)==16 && len(text)==4)
	// holder_last_seen_at is plain: a time, not sealed text (N6).
	seen:=false;for f in fields do if f=="holder_last_seen_at" do seen=true
	testing.expect(t,seen)
	for f in text do testing.expect(t,f!="holder_last_seen_at")
	testing.expect(t,control_catalog_data_ok("work.pending",{records_kind="pending_work"}))
	testing.expect(t,!control_catalog_data_ok("work.pending",{records_kind="inbox_message"}))
}
