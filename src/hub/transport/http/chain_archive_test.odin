#+private file
package http

import "core:encoding/json"
import "core:fmt"
import "core:slice"
import "core:strings"
import "core:testing"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import sqlite "odin_test:hub/repository/sqlite"
import taskchain "odin_test:hub/service/taskchain"

@(test)
test_archive_readiness_and_receipt_routes_are_owner_scoped :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	f := mq_http_base_open(t)
	defer mq_http_base_close(f)
	impl: sqlite.Taskchain_Repo_SQLite
	repo := sqlite.new_taskchain_repository(&impl,&f.conn)
	svc := taskchain.new_taskchain_service(&repo,nil,&f.clock,&f.ids)
	svc.archive_idle_days = contracts.Chain_Archive_Default_Idle_Days
	h := Taskchain_Handlers{auth=&f.auth_svc,taskchains=&svc}
	owner := domain.User_ID(f.owner_user_id)
	router := new_router()
	defer router_free(&router)
	router_add(&router,"GET",contracts.Chain_Archive_Readiness_Path,&h,chain_archive_readiness_handler)
	router_add(&router,"GET","/api/v1/task-chains/*",&h,task_chain_detail_handler)
	router_add(&router,"POST",contracts.Recall_Completion_Index_Path,&h,recall_completion_index_receipt_handler)
	router_add(&router,"GET","/api/v1/bridge/task-chain-search/documents",&h,task_chain_search_documents_handler)

	sealed := mq_http_seal("opt-in digest fixture")
	ids: [2]i64
	for o, i in ([?]domain.User_ID{owner,"foreign"}) {
		id := "chain_archive_own" if i==0 else "chain_archive_foreign"
		_, made, made_err := iface.taskchain_save_chain(&repo,{chain_id=domain.Task_Chain_ID(id),owner_user_id=o,title=mq_http_seal("sealed title fixture"),
			publish_state=.Published,status=.Active,kind=domain.CHAIN_KIND_MIXED_WORK,created_at="2026-01-01T00:00:00Z",updated_at="2026-01-01T00:00:00Z"})
		if !testing.expect(t,made,made_err.message) do return
		if !testing.expect(t,sqlite.exec(&f.conn,fmt.tprintf(`UPDATE task_chains SET status='completed',completed_at='2026-01-01T01:00:00Z',completion_summary='imported outcome' WHERE chain_id='%s';`,id))) { return }
		sources, source_err := repo.recall_completion_pending(repo.ctx,o,"none",0)
		if !testing.expect(t,source_err.code==.None && len(sources)==1,source_err.message) do return
		ids[i] = sources[0].completion_id
		inserted, _, _, err := repo.recall_completion_insert(repo.ctx,o,ids[i],sealed,sources[0].memory_revision)
		if !testing.expect(t,inserted,err.message) do return
	}
	req := Request{method="GET",path=contracts.Chain_Archive_Readiness_Path,remote_addr="127.0.0.1:4141",request_id="req_archive"}
	testing.expect_value(t,router_dispatch(&router,req).status,401)
	req.headers = http_test_session_headers(&f.auth_svc,f.owner_user_id)
	req.query = "chain_id=chain_archive_foreign"
	testing.expect_value(t,router_dispatch(&router,req).status,404)
	req.query = ""
	resp := router_dispatch(&router,req)
	if !testing.expect(t,resp.status==200,resp.body) do return
	report: struct{data: contracts.Chain_Archive_Report}
	if !testing.expect(t,json.unmarshal_string(resp.body,&report,allocator=context.temp_allocator)==nil && len(report.data.chains)==1,resp.body) do return
	testing.expect_value(t,report.data.chains[0].chain_id,"chain_archive_own")
	testing.expect(t,slice.contains(report.data.chains[0].missing,"digest_not_indexed"))
	testing.expect(t,!strings.contains(resp.body,"opt-in digest fixture"))

	req.method = "POST"
	req.path = contracts.Recall_Completion_Index_Path
	req.body = fmt.tprintf(`{{"completion_ids":[%d,%d]}}`,ids[0],ids[1])
	testing.expect_value(t,router_dispatch(&router,req).status,403)
	bridge_headers := [?]contracts.HTTP_Header{{"Authorization",strings.concatenate({"Bearer ",f.bridge_token},context.temp_allocator)}}
	req.headers = bridge_headers[:]
	testing.expect_value(t,router_dispatch(&router,req).status,200)
	foreign_facts, ferr := repo.chain_archive_facts(repo.ctx,"foreign","chain_archive_foreign")
	testing.expect(t,ferr.code==.None && !foreign_facts.indexed, ferr.message)

	req.method = "GET"
	req.path = "/api/v1/bridge/task-chain-search/documents"
	req.body = ""
	feed := router_dispatch(&router,req)
	testing.expect(t,feed.status==200 && strings.contains(feed.body,sealed) && strings.contains(feed.body,"digest_completion_id"),feed.body)
	testing.expect(t,!strings.contains(feed.body,"opt-in digest fixture") && !strings.contains(feed.body,"chain_archive_foreign"))

	req.path = contracts.Chain_Archive_Readiness_Path
	req.query = "chain_id=chain_archive_own"
	req.headers = http_test_session_headers(&f.auth_svc,f.owner_user_id)
	resp = router_dispatch(&router,req)
	view: struct{data: contracts.Chain_Archive_Readiness}
	testing.expect(t,resp.status==200 && json.unmarshal_string(resp.body,&view,allocator=context.temp_allocator)==nil && view.data.ready,resp.body)
}
