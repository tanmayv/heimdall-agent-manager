package http

// Make-before-break handoff: the previous run, moved aside on its Bridge while
// the new run starts, may write its handoff note with its own (old) launch token
// until two minutes after the new launch, and nothing else. The note is stamped
// with the old run's run_count so the new run sees it.

import "core:fmt"
import "core:strings"
import "core:testing"
import contracts "odin_test:contracts"
import iface "odin_test:hub/repository/iface"
import sqlite "odin_test:hub/repository/sqlite"
import agent_service "odin_test:hub/service/agent"
import content_service "odin_test:hub/service/content"
import jsonx "odin_test:lib/jsonx"

@(private = "file")
drain_post :: proc(f: ^MQ_HTTP_Fixture, path, relay_token, body: string) -> Request {
	req := mq_http_req(f.base, path, body)
	// Heap (temp) headers: a slice literal here would point into this frame.
	headers := make([]contracts.HTTP_Header, 2, context.temp_allocator)
	headers[0] = {name = "Authorization", value = fmt.tprintf("Bearer %s", f.base.bridge_token)}
	headers[1] = {name = "X-Heimdall-Instance-Token", value = relay_token}
	req.headers = headers
	return req
}

@(private = "file")
drain_note_body :: proc(request_id, sealed: string) -> string {
	return strings.concatenate({`{"agent_instance_id":"inst_mq","params":{"request_id":"`, request_id, `","body":"`, sealed, `","metadata":{"kind":"handoff","run_count":1}}}`}, context.temp_allocator)
}

@(test)
test_draining_run_writes_its_handoff_note_with_its_old_token_only :: proc(t: ^testing.T) {
	agent_service.hub_run_drain_reset()
	defer agent_service.hub_run_drain_reset()
	f: MQ_HTTP_Fixture
	mq_http_open(t, &f, "run_drain")
	defer mq_http_base_close(f.base)
	// Run 1 held drain_ep_1; the new launch (run 2) holds drain_ep_2.
	testing.expect(t, sqlite.exec(&f.base.conn, "UPDATE agent_instances SET launch_epoch='drain_ep_2', run_count=2 WHERE agent_instance_id='inst_mq';"))
	old_token := "hit_inst_mq~drain_ep_1"
	new_token := "hit_inst_mq~drain_ep_2"
	pctx_path := "/api/v1/agent-actions/chat/previous-context"
	sealed := mq_http_seal("Goal: finish the drain. Next: open the PR.")

	// No drain open: the old token is refused like any stale launch.
	refused := agent_action_chat_previous_context_handler(&f.agent_handlers, drain_post(&f, pctx_path, old_token, drain_note_body("handoff_1_inst_mq", sealed)))
	testing.expect_value(t, refused.status, 403)

	now := agent_service.hub_run_drain_now_ms()
	agent_service.hub_run_drain_open("inst_mq", "drain_ep_1", 1, now)

	// The note write is accepted and stamped with run 1.
	resp := agent_action_chat_previous_context_handler(&f.agent_handlers, drain_post(&f, pctx_path, old_token, drain_note_body("handoff_1_inst_mq", sealed)))
	if !testing.expect_value(t, resp.status, 201) { fmt.println(resp.body); return }
	id := jsonx.extract_string(resp.body, "message_id", allocator = context.temp_allocator)
	m, ok, _ := iface.content_get_message(&f.repo, id)
	testing.expect(t, ok, "note stored")
	testing.expect(t, content_service.previous_context_hidden_from_run(m, 1), "stamped with the old run, so hidden from it")
	testing.expect(t, !content_service.previous_context_hidden_from_run(m, 2), "and shown to the new run")

	// Every other call with the old token is refused, chat read included.
	read := agent_action_chat_read_handler(&f.agent_handlers, drain_post(&f, "/api/v1/agent-actions/chat/read", old_token, `{"agent_instance_id":"inst_mq","params":{}}`))
	testing.expect_value(t, read.status, 403)
	// The new run reads normally and gets the note.
	read = agent_action_chat_read_handler(&f.agent_handlers, drain_post(&f, "/api/v1/agent-actions/chat/read", new_token, `{"agent_instance_id":"inst_mq","params":{}}`))
	if !testing.expect_value(t, read.status, 200) { fmt.println(read.body); return }
	testing.expect(t, strings.contains(read.body, id), "the new run sees the old run's note")

	// A fence (forced switch, stop) drops a later note.
	agent_service.hub_run_drain_fence("inst_mq")
	late := agent_action_chat_previous_context_handler(&f.agent_handlers, drain_post(&f, pctx_path, old_token, drain_note_body("handoff_1_inst_mq_b", sealed)))
	testing.expect_value(t, late.status, 403)

	// So does the two-minute deadline.
	agent_service.hub_run_drain_open("inst_mq", "drain_ep_1", 1, now - agent_service.HUB_RUN_DRAIN_MS - 1)
	expired := agent_action_chat_previous_context_handler(&f.agent_handlers, drain_post(&f, pctx_path, old_token, drain_note_body("handoff_1_inst_mq_c", sealed)))
	testing.expect_value(t, expired.status, 403)
	testing.expect_value(t, agent_service.hub_run_drain_count(), 0)

	// A token of some other run never matches an open drain.
	agent_service.hub_run_drain_open("inst_mq", "drain_ep_1", 1, now)
	other := agent_action_chat_previous_context_handler(&f.agent_handlers, drain_post(&f, pctx_path, "hit_inst_mq~drain_ep_0", drain_note_body("handoff_0_inst_mq", sealed)))
	testing.expect_value(t, other.status, 403)
	testing.expect_value(t, pctx_count(t, &f), 1)
}
