#+feature dynamic-literals
package http

import "core:strings"
import "core:testing"
import mcp "odin_test:hub/service/mcp"
import "core:encoding/json"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import taskv2 "odin_test:hub/service/taskv2"
import jsonx "odin_test:lib/jsonx"

@(test)
test_requirements_ack_and_submission_revision_wire :: proc(t: ^testing.T) {
    f := wire_setup(t, "requirements_wire")
    defer wire_teardown(f)
    engine := taskv2.new_service(&f.tc_repo, &f.ag_repo, &f.br_repo, &f.clock, &f.ids)
    f.ah.task_engine = &engine
    task := domain.Task{task_id = "wire_requirements", chain_id = f.chain_id, owner_user_id = f.owner,
        title = "work", publish_state = .Published, state = .In_Progress, attempt_no = 1,
        brief_json = `{"goal":"g","acceptance":["a"]}`,
        created_at = "2026-10-01T00:00:00Z", updated_at = "2026-10-01T00:00:00Z"}
    _, _, _ = iface.taskchain_save_task(&f.tc_repo, task)
    _, _, _ = iface.taskchain_append_event(&f.tc_repo, {task_id = task.task_id, chain_id = f.chain_id,
        owner_user_id = f.owner, kind = taskv2.EV_MIGRATED,
        payload_json = `{"state":"in_progress","published":true,"attempt_no":1}`})
    err := taskv2.requirements_record(&f.tc_repo, &f.clock, task,
        `{"goal":"g2","acceptance":["a"]}`, {kind = "user", id = string(f.owner)}, 1, "change", "")
    if !testing.expect(t, err.code == .None) do return
    task.brief_json = `{"goal":"g2","acceptance":["a"]}`
    _, _, _ = iface.taskchain_save_task(&f.tc_repo, task)
    _, _, _ = iface.taskchain_save_lease(&f.tc_repo, {
        lease_id = "wire_req_lease", task_id = task.task_id, chain_id = f.chain_id,
        owner_user_id = f.owner, attempt_no = 1, holder_instance_id = f.instance_id,
        kind = domain.LEASE_KIND_WORK, confirmed_at = "2026-10-01T00:00:00Z",
        expires_at = "2099-01-01T00:00:00Z"})
    premature := agent_action_lease_heartbeat_handler(&f.ah, wire_agent_request(f, "lease/heartbeat",
        `{"params":{"lease_id":"wire_req_lease","acknowledge_requirements_revision":2}}`))
    testing.expect_value(t, premature.status, 409)
    fetched := agent_action_lease_next_handler(&f.ah, wire_agent_request(f, "lease/next", `{"params":{}}`))
    if !testing.expectf(t, fetched.status == 200, "fetch: %s", fetched.body) do return
    ack := agent_action_lease_heartbeat_handler(&f.ah, wire_agent_request(f, "lease/heartbeat",
        `{"params":{"lease_id":"wire_req_lease","acknowledge_requirements_revision":2}}`))
    testing.expectf(t, ack.status == 200, "ack: %s", ack.body)
    stale := agent_action_lease_submit_handler(&f.ah, wire_agent_request(f, "lease/submit",
        wire_seal_task_prose(`{"params":{"lease_id":"wire_req_lease","requirements_revision":1,"summary":"old work"}}`)))
    testing.expect_value(t, stale.status, 409)
    current := agent_action_lease_submit_handler(&f.ah, wire_agent_request(f, "lease/submit",
        wire_seal_task_prose(`{"params":{"lease_id":"wire_req_lease","requirements_revision":2,"summary":"current work","vcs":{"head":"wire-head"}}}`)))
    testing.expectf(t, current.status == 200, "current: %s", current.body)
    events, _ := iface.taskchain_list_events_by_task(&f.tc_repo, task.task_id, f.owner)
    checked_submit, checked_amend := false, false
    for event in events {
        if event.kind == taskv2.EV_REQUIREMENTS_CHANGED {
            checked_amend = true
            before := json_object_raw(event.payload_json, "before")
            after := json_object_raw(event.payload_json, "after")
            for snapshot in ([]string{before, after}) {
                testing.expect(t, strings.contains(snapshot, `"legacy_plaintext_omitted":true`) && !strings.contains(snapshot, `"g"`) && !strings.contains(snapshot, `"g2"`) && !strings.contains(snapshot, `"a"`))
            }
        }
        if event.kind != taskv2.EV_SUBMITTED do continue
        checked_submit = true
        snapshot := json_object_raw(event.payload_json, "requirements")
        testing.expect(t, strings.contains(snapshot, `"legacy_plaintext_omitted":true`) && !strings.contains(snapshot, `"g2"`) && !strings.contains(snapshot, `"a"`))
        testing.expect_value(t, jsonx.extract_int(event.payload_json, "requirements_revision", 0, true), 2)
        testing.expect_value(t, jsonx.extract_string(event.payload_json, "head", "", true, context.temp_allocator), "wire-head")
    }
    testing.expect(t, checked_submit && checked_amend, "both audit records were checked")
}

@(test)
test_mcp_requirement_edit_requires_reason :: proc(t: ^testing.T) {
    context.allocator = context.temp_allocator
    obj:=json.Object{
        "chain_id"=json.String("chain_example"),"task_id"=json.String("task_example"),
        "request_id"=json.String("edit-one"),
        "expected_revision"=json.String("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"),
        "goal"=json.String("new objective"),
    }
    _,missing:=mcp_task_write_arguments("tasks.update",obj)
    testing.expect(t,!missing,"requirement edits need explicit reason before device encryption")
    obj["reason"]=json.String("scope changed")
    _,valid:=mcp_task_write_arguments("tasks.update",obj)
    testing.expect(t,valid)
    obj["reason"]=json.String("   ")
    _,blank:=mcp_task_write_arguments("tasks.update",obj)
    testing.expect(t,!blank)
}

// chains.update: one call edits the text or changes the status, never both, and
// completion carries its native work revision and summary.
@(test)
test_mcp_chains_update_arguments :: proc(t: ^testing.T) {
	context.allocator=context.temp_allocator
	head:=`{"chain_id":"chain_a","request_id":"r","expected_revision":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"`
	for step in ([]struct {tail:string,valid:bool}{
		{`,"title":"New"}`,true},{`,"description":""}`,true},{`,"action":"cancel"}`,true},{`,"action":"archive"}`,true},{`,"action":"reopen"}`,true},
		{`,"action":"complete","work_revision":0,"summary":"Done"}`,true},
		{`}`,false},{`,"title":"  "}`,false},{`,"title":"New","action":"cancel"}`,false},{`,"action":""}`,false},{`,"title":"New","action":""}`,false},
		{`,"action":"delete"}`,false},{`,"action":"complete","summary":"Done"}`,false},{`,"action":"complete","work_revision":1}`,false},
		{`,"action":"complete","work_revision":-1,"summary":"Done"}`,false},{`,"action":"complete","work_revision":1,"summary":" "}`,false},
		{`,"action":"cancel","summary":"Why"}`,false},{`,"title":"New","work_revision":1}`,false},{`,"title":"New","owner_user_id":"u"}`,false},
	}) {
		value,err:=json.parse_string(strings.concatenate({head,step.tail}),parse_integers=true)
		testing.expect(t,err==nil)
		args,valid:=mcp_arguments("chains.update",value)
		testing.expectf(t,valid==step.valid,"%s",step.tail)
		if valid && args.task_write.action=="complete" do testing.expect(t,args.task_write.work_revision==i64(0))
	}
	// Receipts stored before these keys existed keep matching: absent, both stay
	// out of the canonical digest text.
	plain,_:=json.marshal(mcp.Task_Tool_Arguments{})
	testing.expect(t,!strings.contains(string(plain),"work_revision") && !strings.contains(string(plain),"summary"))
}

// chains.configure (SCHED-0c): `paused` is a boolean argument; `roles` still
// parses so the mutation can refuse it by name (fleet_roles_removed).
@(test)
test_mcp_chains_configure_paused_and_roles_arguments :: proc(t: ^testing.T) {
    base:=json.Object{
        "chain_id"=json.String("chain_example"),"request_id"=json.String("fleet-one"),
        "expected_revision"=json.String("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"),
        "action"=json.String("fleet"),"agent_id"=json.String("agt_a"),"bridge_id"=json.String("brg_a"),
        "provider"=json.String("claude"),"model"=json.String("sonnet"),
    }
    base["paused"]=json.Boolean(true)
    parsed,ok:=mcp_task_write_arguments("chains.configure",base)
    testing.expect(t,ok,"paused accepted")
    testing.expect(t,parsed.task_write.paused && mcp.task_argument_present(parsed.task_write,"paused"),"paused carried and flagged present")
    base["paused"]=json.String("yes")
    _,bad:=mcp_task_write_arguments("chains.configure",base)
    testing.expect(t,!bad,"paused must be a boolean")
    delete_key(&base,"paused")
    base["roles"]=json.Array{json.String("worker")}
    roles,rok:=mcp_task_write_arguments("chains.configure",base)
    testing.expect(t,rok && mcp.task_argument_present(roles.task_write,"roles"),"roles parses so the mutation refuses it by name")
    // The bridge's Fleet settings decide about the runtime, so it parses without;
    // the agent and bridge stay required.
    for key in ([]string{"roles","provider","model"}) do delete_key(&base,key)
    staffing,sok:=mcp_task_write_arguments("chains.configure",base)
    testing.expect(t,sok && !mcp.task_argument_present(staffing.task_write,"provider"))
    delete_key(&base,"bridge_id")
    _,unplaced:=mcp_task_write_arguments("chains.configure",base)
    testing.expect(t,!unplaced,"bridge_id is required")
}
