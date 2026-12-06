#+private file
package http

import "core:fmt"
import "core:strings"
import "core:testing"
import contracts "odin_test:contracts"
import sqlite "odin_test:hub/repository/sqlite"
import content "odin_test:hub/service/content"
import iface "odin_test:hub/repository/iface"
import platform "odin_test:hub/platform"
import budgets "odin_test:hub/service/budgets"
import budget "odin_test:lib/budget"

@(test)
test_recall_completion_wire_does_not_return_legacy_prose_or_foreign_rows :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	f := mq_http_base_open(t)
	defer mq_http_base_close(f)
	impl: sqlite.Taskchain_Repo_SQLite
	repo := sqlite.new_taskchain_repository(&impl,&f.conn)
	service := content.Content_Service{taskchains=&repo}
	h := Content_Handlers{auth=&f.auth_svc,content=&service}
	owner := f.owner_user_id
	for q in ([]string{
		fmt.tprintf(`INSERT INTO task_chains(chain_id,owner_user_id,title,created_at,updated_at)
		VALUES('chain_completion_own','%s','own','1','1'),('chain_completion_other','other','other','1','1');`,owner),
		`UPDATE task_chains SET status='completed',completed_at='2',completion_summary='legacy completion text'
		 WHERE chain_id IN ('chain_completion_own','chain_completion_other');`,
	}) {
		if !testing.expect(t,sqlite.exec(&f.conn,q),q) do return
	}
	req := Request{method="GET",path=contracts.Recall_Completion_Path,remote_addr="127.0.0.1:4141",request_id="recall_completion"}
	testing.expect_value(t,recall_completion_handler(&h,req).status,401)
	req.headers = http_test_session_headers(&f.auth_svc,owner)
	testing.expect_value(t,recall_completion_handler(&h,req).status,403)
	headers := [1]contracts.HTTP_Header{{"Authorization",strings.concatenate({"Bearer ",f.bridge_token},context.temp_allocator)}}
	req.headers = headers[:]
	req.query = "owner_user_id=other"
	resp := recall_completion_handler(&h,req)
	if !testing.expect(t,resp.status==200,resp.body) do return
	testing.expect_value(t,header_value(resp.headers,"Cache-Control"),"no-store")
	testing.expect(t,strings.contains(resp.body,"chain_completion_own"))
	testing.expect(t,!strings.contains(resp.body,"chain_completion_other"))
	testing.expect(t,!strings.contains(resp.body,"legacy completion text"))
	req.method = "POST"
	req.body = `{"completion_id":1,"digest":"unsealed prose"}`
	testing.expect_value(t,recall_completion_handler(&h,req).status,400)
	// Older Bridges ask for memory candidates first; they get an empty page.
	req.method, req.body, req.query = "GET", "", "completion_id=1&memory_revision=0"
	legacy := recall_completion_handler(&h,req)
	if !testing.expect(t,legacy.status==200,legacy.body) do return
	testing.expect(t,strings.contains(legacy.body,`"memories":[]`),legacy.body)
}

@(test)
test_knowledge_check_pull_is_bridge_only_owner_scoped_and_ids_only :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	f := mq_http_base_open(t)
	defer mq_http_base_close(f)
	impl: sqlite.Taskchain_Repo_SQLite
	repo := sqlite.new_taskchain_repository(&impl,&f.conn)
	service := content.Content_Service{taskchains=&repo}
	h := Content_Handlers{auth=&f.auth_svc,content=&service}
	owner := f.owner_user_id
	for q in ([]string{
		fmt.tprintf(`INSERT INTO task_chains(chain_id,owner_user_id,title,created_at,updated_at)
		VALUES('chain_kc_own','%s','private chain title','1','1'),('chain_kc_other','other','other','1','1');`,owner),
		fmt.tprintf(`INSERT INTO tasks(task_id,chain_id,owner_user_id,title,state,created_at,updated_at)
		VALUES('task_kc_own','chain_kc_own','%s','private task title','done','1','2026-12-01T00:00:00Z');`,owner),
		`UPDATE task_chains SET status='completed',completed_at='2',completion_summary='x'
		 WHERE chain_id IN ('chain_kc_own','chain_kc_other');`,
	}) {
		if !testing.expect(t,sqlite.exec(&f.conn,q),q) do return
	}
	req := Request{method="GET",path=contracts.Knowledge_Check_Path,remote_addr="127.0.0.1:4141",request_id="knowledge_check"}
	testing.expect_value(t,knowledge_check_pending_handler(&h,req).status,401)
	req.headers = http_test_session_headers(&f.auth_svc,owner)
	testing.expect_value(t,knowledge_check_pending_handler(&h,req).status,403)
	headers := [1]contracts.HTTP_Header{{"Authorization",strings.concatenate({"Bearer ",f.bridge_token},context.temp_allocator)}}
	req.headers = headers[:]
	req.query = "after=-1"
	testing.expect_value(t,knowledge_check_pending_handler(&h,req).status,400)
	req.query = "after=0"
	resp := knowledge_check_pending_handler(&h,req)
	if !testing.expect(t,resp.status==200,resp.body) do return
	testing.expect_value(t,header_value(resp.headers,"Cache-Control"),"no-store")
	testing.expect(t,strings.contains(resp.body,"chain_kc_own") && strings.contains(resp.body,"task_kc_own"),resp.body)
	testing.expect(t,!strings.contains(resp.body,"chain_kc_other"))
	testing.expect(t,!strings.contains(resp.body,"private"),"no task or chain text leaves the Hub")
}

@(test)
test_bridge_events_endpoint_answers_per_item_and_rate_limits_per_bridge :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	f := mq_http_base_open(t)
	defer mq_http_base_close(f)
	tc_impl: sqlite.Taskchain_Repo_SQLite
	outbox_impl: sqlite.Event_Outbox_Repo_SQLite
	repos := iface.Repositories{taskchains = sqlite.new_taskchain_repository(&tc_impl, &f.conn), event_outbox = sqlite.new_event_outbox_repository(&outbox_impl, &f.conn)}
	uow_impl: sqlite.SQLite_Unit_Of_Work_Factory
	factory := sqlite.new_unit_of_work_factory(&uow_impl, &f.conn, &repos)
	clock := platform.real_clock()
	service := content.Content_Service{taskchains = &repos.taskchains, uow_factory = &factory, clock = &clock}
	h := Content_Handlers{auth = &f.auth_svc, content = &service}
	req := Request{method = "POST", path = contracts.Bridge_Events_Path, remote_addr = "127.0.0.1:4141", request_id = "bridge_events"}
	one := `{"events":[{"type":"chain.unregistered","idempotency_key":"k","entity":{"kind":"chain","id":"c"},"data":{}}]}`
	req.body = one
	testing.expect_value(t, bridge_events_handler(&h, req).status, 401)
	req.headers = http_test_session_headers(&f.auth_svc, f.owner_user_id)
	testing.expect_value(t, bridge_events_handler(&h, req).status, 403)
	headers := [1]contracts.HTTP_Header{{"Authorization", strings.concatenate({"Bearer ", f.bridge_token}, context.temp_allocator)}}
	req.headers = headers[:]
	for body in ([]string{`{"events":[]}`, `not json`}) {
		req.body = body
		testing.expect_value(t, bridge_events_handler(&h, req).status, 400)
	}
	many := strings.builder_make()
	strings.write_string(&many, `{"events":[`)
	for i in 0 ..< contracts.Bridge_Event_Batch_Max + 1 {
		if i > 0 do strings.write_string(&many, ",")
		strings.write_string(&many, `{"type":"chain.unregistered","idempotency_key":"k","entity":{"kind":"chain","id":"c"}}`)
	}
	strings.write_string(&many, `]}`)
	req.body = strings.to_string(many)
	testing.expect_value(t, bridge_events_handler(&h, req).status, 400)

	// Per item: unknown types are rejected; with the per-Bridge bucket empty,
	// later items are rate limited before anything else is looked at.
	c: budgets.Catalog
	budgets.catalog_init(&c)
	defer budgets.catalog_destroy(&c)
	ok, message := budgets.apply_settings(&c, `{"bridge.events": {"rate": 0.001, "burst": 2, "mode": "enforce"}}`)
	if !testing.expect(t, ok, message) do return
	budget.scope_begin(&c, "127.0.0.1")
	defer _ = budget.scope_end()
	req.body = `{"events":[` + `{"type":"chain.unregistered","idempotency_key":"a","entity":{"kind":"chain","id":"c"}},` + `{"type":"chain.unregistered","idempotency_key":"b","entity":{"kind":"chain","id":"c"}},` + `{"type":"chain.unregistered","idempotency_key":"c","entity":{"kind":"chain","id":"c"}}]}`
	resp := bridge_events_handler(&h, req)
	if !testing.expect(t, resp.status == 200, resp.body) do return
	testing.expect(t, strings.contains(resp.body, `{"index":0,"status":"rejected","reason":"unknown_type"}`), resp.body)
	testing.expect(t, strings.contains(resp.body, `{"index":1,"status":"rejected","reason":"unknown_type"}`), resp.body)
	testing.expect(t, strings.contains(resp.body, `{"index":2,"status":"rejected","reason":"rate_limited"}`), resp.body)
}
