package http

import "core:strings"
import "core:testing"
import virtual "core:mem/virtual"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import platform "odin_test:hub/platform"
import agent_service "odin_test:hub/service/agent"
import auth_service "odin_test:hub/service/auth"
import user_service "odin_test:hub/service/user"

@(test)
test_restart_handler_preserves_rollover_generation_fence :: proc(t: ^testing.T) {
	arena: virtual.Arena
	if !testing.expect(t,virtual.arena_init_growing(&arena)==nil) do return
	defer virtual.arena_destroy(&arena)
	context.allocator=virtual.arena_allocator(&arena)
	users_repo := iface.User_Repository{get_by_id=proc(_: rawptr,id: domain.User_ID) -> (domain.User,bool,domain.Domain_Error) {
		return {user_id=id,name=string(id),status=.Active},true,{}
	}}
	clock := platform.real_clock()
	ids := http_test_id_generator()
	users := user_service.new_user_service_basic(&users_repo,&clock,&ids)
	auth := auth_service.new_auth_service({},&users)
	defer auth_service.oidc_free(&auth)
	headers := http_test_login(t,&auth,"owner")
	repo := iface.Agent_Repository{get_instance=proc(_: rawptr,id: string) -> (domain.Agent_Instance,bool,domain.Domain_Error) {
		return domain.agent_instance_clone({agent_instance_id=id,owner_user_id="owner",runtime_status="running",run_count=4}),true,{}
	}}
	agents := agent_service.new_agent_service(&repo,nil,nil,nil)
	h := Agent_Handlers{auth=&auth,agents=&agents}
	// Admission must reject the stale generation before any provider lookup,
	// persistence, capacity reservation or runtime command can happen.
	response := restart_agent_instance_handler(&h,{method="POST",path="/api/v1/agent-instances/inst/restart",headers=headers,body=`{"expected_run_count":3}`,request_id="life6_restart"})
	defer delete(response.body)
	testing.expect_value(t,response.status,409)
	testing.expect(t,strings.contains(response.body,`"code":"start_raced"`),response.body)
}

// REQ-AGYQ-9: Start/Restart bodies carry an optional one-shot entry pick. A
// malformed pick is refused with 400 before the instance is even read; an
// absent or null pick is no pick.
@(test)
test_restart_handler_preferred_entry_body :: proc(t: ^testing.T) {
	arena: virtual.Arena
	if !testing.expect(t,virtual.arena_init_growing(&arena)==nil) do return
	defer virtual.arena_destroy(&arena)
	context.allocator=virtual.arena_allocator(&arena)
	context.temp_allocator=context.allocator

	// Bodies without a pick keep the handlers' lenient reading (other fields).
	for body in ([]string{"", `{}`, `{"preferred_entry":null}`, `not json`, `{"reason":"user_restart"} trailing`}) {
		pick, err := preferred_entry_from_body(body)
		_, picked := pick.?
		testing.expectf(t, !picked && err.code == .None, "%q is no pick", body)
	}
	pick, err := preferred_entry_from_body(`{"reason":"user_restart","preferred_entry":{"position":2,"provider":"codex","provider_profile":"codex-work","model":"gpt-6","transport":"acp"}}`)
	entry, picked := pick.?
	testing.expect(t, picked && err.code == .None, err.message)
	testing.expect(t, entry.position == 2 && entry.provider == "codex" && entry.provider_profile == "codex-work" && entry.model == "gpt-6", "position, provider, profile and model are read")
	for body in ([]string{`{"preferred_entry":{"provider":"codex"}}`, `{"preferred_entry":{"position":-1,"provider":"codex"}}`, `{"preferred_entry":{"position":1.5,"provider":"codex"}}`, `{"preferred_entry":{"position":0,"provider":" "}}`, `{"preferred_entry":"codex"}`,
		`{"preferred_entry":{"position":1,"provider":"codex"}}garbage`, `{"preferred_entry":{"position":1,"provider":"codex"}} {}`,
		`{"preferred_entry":{"position":1,"provider":"codex"}`, `{"preferred_entry":{"position":1,"provider":"co\u0000dex"}}`,
		`{"preferred_entry":{"position":1,"provider":"codex","model":"m\u0000"}}`, "{\"preferred_entry\":{\"position\":1,\"provider\":\"codex\"}}\x00",
		"{\"preferred_entry\":{\"position\":1,\"provider\":\"\xff\"}}", `[{"preferred_entry":{"position":1,"provider":"codex"}}]`}) {
		_, perr := preferred_entry_from_body(body)
		testing.expectf(t, perr.code == .Validation_Failed, "%s is refused", body)
	}

	users_repo := iface.User_Repository{get_by_id=proc(_: rawptr,id: domain.User_ID) -> (domain.User,bool,domain.Domain_Error) {
		return {user_id=id,name=string(id),status=.Active},true,{}
	}}
	clock := platform.real_clock()
	ids := http_test_id_generator()
	users := user_service.new_user_service_basic(&users_repo,&clock,&ids)
	auth := auth_service.new_auth_service({},&users)
	defer auth_service.oidc_free(&auth)
	headers := http_test_login(t,&auth,"owner")
	// The repository fails the test if the handler reaches it.
	repo := iface.Agent_Repository{get_instance=proc(_: rawptr,id: string) -> (domain.Agent_Instance,bool,domain.Domain_Error) {
		return {},false,domain.domain_error(.Internal_Error,"instance read before the pick was validated")
	}}
	agents := agent_service.new_agent_service(&repo,nil,nil,nil)
	h := Agent_Handlers{auth=&auth,agents=&agents}
	for handler in ([]proc(rawptr, Request) -> Response{restart_agent_instance_handler, start_agent_instance_handler}) {
		for body in ([]string{`{"preferred_entry":{"position":-3,"provider":"codex"}}`, `{"preferred_entry":{"position":1,"provider":"codex"}`}) {
			response := handler(&h,{method="POST",path="/api/v1/agent-instances/inst/restart",headers=headers,body=body,request_id="agyq9_pick"})
			testing.expectf(t,response.status == 400,"%s -> %d %s",body,response.status,response.body)
			testing.expect(t,strings.contains(response.body,"preferred_entry"),response.body)
		}
	}
}
