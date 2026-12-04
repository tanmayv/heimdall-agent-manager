package http

import "core:encoding/json"
import "core:strings"
import "core:testing"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import sqlite "odin_test:hub/repository/sqlite"
import content "odin_test:hub/service/content"
import mcp "odin_test:hub/service/mcp"

@(test)
test_memory_usage_http_bridge_only_and_owner_fenced :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	f := mq_http_base_open(t)
	defer mq_http_base_close(f)
	impl: sqlite.Content_Repo_SQLite
	repos := iface.Repositories{content = sqlite.new_content_repository(&impl, &f.conn)}
	factory_impl: sqlite.SQLite_Unit_Of_Work_Factory
	factory := sqlite.new_unit_of_work_factory(&factory_impl, &f.conn, &repos)
	svc := content.Content_Service{content=&repos.content, clock=&f.clock, ids=&f.ids, uow_factory=&factory}
	h := Content_Handlers{auth=&f.auth_svc, content=&svc}
	_, mine, _ := iface.content_save_memory(&repos.content, {memory_id="mem_mine", owner_user_id=domain.User_ID(f.owner_user_id), status="active", type=.Fact, body=mq_http_seal("mine private memory")})
	_, theirs, _ := iface.content_save_memory(&repos.content, {memory_id="mem_theirs", owner_user_id="other_owner", status="active", type=.Fact, body=mq_http_seal("theirs private memory")})
	if !testing.expect(t, mine && theirs) do return
	req := Request{method="POST", path=contracts.MEMORY_USAGE_PATH, remote_addr="127.0.0.1:4444",
		body=`{"deltas":[{"memory_id":"mem_mine","retrieved":1},{"memory_id":"mem_theirs","retrieved":1}]}`}
	testing.expect_value(t, memory_usage_handler(&h, req).status, 401)
	req.headers = http_test_session_headers(&f.auth_svc, f.owner_user_id)
	testing.expect_value(t, memory_usage_handler(&h, req).status, 403)
	headers := [1]contracts.HTTP_Header{{"Authorization", strings.concatenate({"Bearer ", f.bridge_token}, context.temp_allocator)}}
	req.headers = headers[:]
	testing.expect_value(t, memory_usage_handler(&h, req).status, 200)
	m, _, _ := iface.content_get_memory(&repos.content, "mem_mine")
	other, _, _ := iface.content_get_memory(&repos.content, "mem_theirs")
	testing.expect(t, m.retrieved == 1 && m.last_used_at != "" && other.retrieved == 0)
	req.method = "GET"
	req.path = contracts.MEMORY_ARCHIVE_SUGGESTIONS_PATH
	req.query = "owner_user_id=other_owner"
	req.body = ""
	resp := memory_archive_metadata_handler(&h, req)
	if !testing.expect(t, resp.status == 200, resp.body) do return
	page: struct {data: contracts.Memory_Archive_Page}
	if !testing.expect(t, json.unmarshal_string(resp.body, &page, allocator=context.temp_allocator) == nil) do return
	if !testing.expect_value(t, len(page.data.memories), 1) do return
	testing.expect_value(t, page.data.memories[0].memory_id, m.memory_id)
	testing.expect(t, !strings.contains(resp.body, m.body))
}

@(test)
test_mcp_replacement_target_is_create_only_and_bound_to_receipt :: proc(t: ^testing.T) {
	args := proc(raw: string) -> json.Value {
		object, _ := json.parse_string(raw, allocator=context.temp_allocator)
		return object
	}
	a, ok := mcp_resource_arguments("memories.create", args(`{"request_id":"r","body":"fixture","supersedes":"mem_old"}`))
	if !testing.expect(t, ok) do return
	testing.expect_value(t, a.resource.supersedes, "mem_old")
	b, ok2 := mcp_resource_arguments("memories.create", args(`{"request_id":"r","body":"fixture","supersedes":"mem_other"}`))
	if !testing.expect(t, ok2) do return
	testing.expect(t, mcp.resource_write_digest(a.resource) != mcp.resource_write_digest(b.resource), "same request id cannot replay for a different target")
	_, can_update := mcp_resource_arguments("memories.update", args(`{"supersedes":"mem_other"}`))
	testing.expect(t, !can_update)
}

@(test)
test_memory_candidate_pages_do_not_skip_timestamp_ties :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	f: MQ_HTTP_Fixture
	mq_http_open(t, &f, "memory_candidate_ties")
	defer mq_http_base_close(f.base)
	stamp :: "2026-01-01T00:00:00Z"
	match := mq_http_seal("Rolling cache checkpoint")
	// Insert out of order to require explicit tie-breaking. The only
	// potential match must be on the next page, although the timestamp ties.
	for id in ([]string{"mem_z", "mem_b", "mem_a"}) {
		_, saved, err := iface.content_save_memory(&f.repo, {
			memory_id=id, owner_user_id=domain.User_ID(f.base.owner_user_id), type=.Fact,
			status="active", title=match if id == "mem_z" else mq_http_seal("unrelated"), created_at=stamp, updated_at=stamp,
		})
		if !testing.expect(t, saved, err.message) do return
	}
	req := mq_http_req(f.base, "/api/v1/agent-actions/memory/list",
		`{"agent_instance_id":"inst_mq","params":{"include_body":true,"status":"active","limit":2}}`)
	req.headers = {{name="Authorization", value=strings.concatenate({"Bearer ", f.base.bridge_token}, context.temp_allocator)}}
	read_page :: proc(t: ^testing.T, h: ^Agent_Action_Handlers, req: Request) -> (rows: []struct {memory_id, title: string}, page: contracts.API_Page) {
		resp := agent_action_memory_list_handler(h, req)
		if !testing.expect(t, resp.status == 200, resp.body) do return
		payload: struct {data: []struct {memory_id, title: string}, page: contracts.API_Page}
		if !testing.expect(t, json.unmarshal_string(resp.body, &payload, allocator=context.temp_allocator) == nil) do return
		return payload.data, payload.page
	}
	first, paging := read_page(t, &f.agent_handlers, req)
	if !testing.expect_value(t, len(first), 2) do return
	testing.expect_value(t, first[0].memory_id, "mem_a")
	testing.expect_value(t, first[1].memory_id, "mem_b")
	testing.expect_value(t, paging.next_cursor, stamp + "|mem_b")
	req.body = strings.concatenate({
		`{"agent_instance_id":"inst_mq","params":{"include_body":true,"status":"active","limit":2,"cursor":"`,
		paging.next_cursor, `"}}`,
	}, context.temp_allocator)
	second, last := read_page(t, &f.agent_handlers, req)
	if !testing.expect_value(t, len(second), 1) do return
	testing.expect_value(t, second[0].memory_id, "mem_z")
	testing.expect_value(t, second[0].title, match)
	testing.expect_value(t, last.next_cursor, "")
}
