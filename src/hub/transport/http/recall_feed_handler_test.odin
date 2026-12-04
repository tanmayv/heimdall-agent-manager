#+private file
package http

import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:testing"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import sqlite "odin_test:hub/repository/sqlite"
import taskchain "odin_test:hub/service/taskchain"

@(test)
test_recall_feed_http_requires_bridge_and_returns_owner_ciphertext :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	f := mq_http_base_open(t)
	defer mq_http_base_close(f)
	impl: sqlite.Taskchain_Repo_SQLite
	repo := sqlite.new_taskchain_repository(&impl, &f.conn)
	service := taskchain.new_taskchain_service(&repo, nil, &f.clock, &f.ids)
	handlers := Taskchain_Handlers{auth = &f.auth_svc, taskchains = &service}
	owner := domain.User_ID(f.owner_user_id)
	sealed := mq_http_seal("own private task")
	_, own_ok, _ := iface.taskchain_save_task(&repo, {
		task_id = "task_owned", chain_id = "chain_owned", owner_user_id = owner,
		title = sealed, brief_json = `{"goal":"legacy private fixture text"}`,
		created_at = "2026-12-01T12:00:00Z", updated_at = "2026-12-01T12:00:00Z",
	})
	_, foreign_ok, _ := iface.taskchain_save_task(&repo, {
		task_id = "task_foreign", chain_id = "chain_foreign", owner_user_id = "other_owner",
		title = mq_http_seal("foreign private task"), brief_json = "{}",
		created_at = "2026-12-01T12:00:00Z", updated_at = "2026-12-01T12:00:00Z",
	})
	if !testing.expect(t, own_ok && foreign_ok && sealed != "") do return

	req := Request{
		method = "GET", path = contracts.Recall_Feed_Path, query = "owner_user_id=other_owner&limit=1",
		remote_addr = "127.0.0.1:4444", request_id = "req_recall_fixture",
	}
	nocred := recall_feed_handler(&handlers, req)
	testing.expect_value(t, nocred.status, 401)
	req.headers = http_test_session_headers(&f.auth_svc, f.owner_user_id)
	session := recall_feed_handler(&handlers, req)
	testing.expect_value(t, session.status, 403)
	bridge_headers := [1]contracts.HTTP_Header{{"Authorization", strings.concatenate({"Bearer ", f.bridge_token}, context.temp_allocator)}}
	req.headers = bridge_headers[:]
	resp := recall_feed_handler(&handlers, req)
	if !testing.expect(t, resp.status == 200, resp.body) do return
	testing.expect_value(t, header_value(resp.headers, "Cache-Control"), "no-store")
	testing.expect(t, !strings.contains(resp.body, "legacy private fixture text") && !strings.contains(resp.body, "task_foreign"))
	body: struct{data: contracts.Recall_Feed_Page}
	if !testing.expect(t, json.unmarshal_string(resp.body, &body, allocator = context.temp_allocator) == nil) do return
	if !testing.expect(t, len(body.data.documents) == 1 && !body.data.has_more) do return
	doc := body.data.documents[0]
	testing.expect_value(t, doc.id, "task_owned")
	testing.expect_value(t, doc.title, sealed)
	testing.expect_value(t, doc.goal, "")
	testing.expect(t, !strings.contains(resp.body, "\"goal\""))
	testing.expect_value(t, body.data.next_revision, doc.revision)

	if !testing.expect(t, sqlite.exec(&f.conn, fmt.tprintf(
		`INSERT INTO chat_conversations(conversation_id,owner_user_id,created_at,updated_at)
		VALUES('chat_feed','%s','1','1')`, owner))) { return }
	chat := mq_http_seal("sealed chat words")
	if !testing.expect(t, sqlite.exec(&f.conn, fmt.tprintf(
		`INSERT INTO chat_messages(message_id,conversation_id,owner_user_id,body,created_at)
		VALUES('msg_feed','chat_feed','%s','%s','1')`, owner, chat))) { return }
	req.query = fmt.tprintf("after_revision=%d", doc.revision)
	legacy := recall_feed_handler(&handlers, req)
	testing.expect(t, legacy.status == 200 && !strings.contains(legacy.body, "msg_feed"))
	req.query = fmt.tprintf("extended=1&after_revision=%d", doc.revision)
	extended := recall_feed_handler(&handlers, req)
	testing.expect(t, extended.status == 200 && strings.contains(extended.body, "msg_feed") &&
		strings.contains(extended.body, chat) && !strings.contains(extended.body, "sealed chat words"), extended.body)

	req.query = "after_revision=-1"
	testing.expect_value(t, recall_feed_handler(&handlers, req).status, 400)
}
