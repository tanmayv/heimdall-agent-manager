#+feature dynamic-literals
package app

import "core:encoding/json"
import "core:strings"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import sqlite "odin_test:hub/repository/sqlite"
import agent "odin_test:hub/service/agent"
import content "odin_test:hub/service/content"
import mcp "odin_test:hub/service/mcp"
import http "odin_test:hub/transport/http"
import vault "odin_test:lib/vault"
import platform "odin_test:hub/platform"

// MCP inbox.read and inbox.send (docs/plans/external-agents.md 6.3, scope
// mcp:claims). An external agent's inbox is its conversation, as for a bridge
// agent; it pulls instead of being typed to. Only the connection that attached
// the agent (mcp_connection_id) reads or writes it, and only while attached.

// mcp_inbox_bound reads the external instance and checks the calling
// connection holds it. The code is a fixed refusal, never a service message.
@(private = "file")
mcp_inbox_bound :: proc(g: ^App_Graph, view: mcp.Access_View, instance_id: string) -> (agent.External_Instance, string) {
	out, found, err := agent.get_external_instance(&g.agents, mcp.control_auth(view.owner), instance_id)
	if !found {
		if err.code == .None || err.code == .Not_Found || err.code == .Forbidden do return {}, "not_found"
		return {}, "request_failed"
	}
	if string(out.instance.owner_user_id) != view.owner {domain.agent_instance_destroy(&out.instance);return {}, "not_found"}
	if out.external.state != domain.EXTERNAL_STATE_ATTACHED {domain.agent_instance_destroy(&out.instance);return {}, "conflict: external_detached"}
	if out.external.mcp_connection_id == "" || out.external.mcp_connection_id != view.grant {
		domain.agent_instance_destroy(&out.instance)
		return {}, "conflict: external_not_bound: another connection attached this agent"
	}
	return out, ""
}

mcp_inbox_read :: proc(ctx: rawptr, raw: string, view: mcp.Access_View, args: mcp.External_Arguments) -> (data: mcp.Control_Data, unread_ids: []string, code: string) {
	g := (^App_Graph)(ctx)
	bound, bcode := mcp_inbox_bound(g, view, args.agent_instance_id);if bcode != "" do return {}, nil, bcode
	defer domain.agent_instance_destroy(&bound.instance)
	limit := args.limit
	if limit <= 0 do limit = mcp.INBOX_READ_LIMIT_DEFAULT
	rows, err := content.list_agent_inbox_messages(&g.content, mcp.control_auth(view.owner), {
		agent_instance_id = args.agent_instance_id, oldest_first = true, unread_only = !args.include_read,
		// The full history includes what the agent itself sent.
		include_outgoing = args.include_read, limit = limit, cursor = args.cursor,
	})
	if err.code != .None do return {}, nil, mcp_external_error(err)
	data.records_kind = "inbox_message"
	data.records = make([]json.Object, len(rows), context.temp_allocator)
	unread := make([dynamic]string, 0, len(rows), context.temp_allocator)
	for m, i in rows {
		context.allocator = context.temp_allocator
		if string(m.owner_user_id) != view.owner || m.conversation_id != bound.instance.conversation_id do return {}, nil, "request_failed"
		data.records[i] = json.Object{
			"owner_user_id" = json.String(string(m.owner_user_id)), "message_id" = json.String(m.message_id),
			"conversation_id" = json.String(m.conversation_id), "direction" = json.String(m.direction),
			"sender_agent_instance_id" = json.String(m.sender_agent_instance_id), "body" = json.String(m.body),
			"message_type" = json.String(m.message_type), "created_at" = json.String(m.created_at), "read_at" = json.String(m.read_at),
			// A question's quick-reply choices (chat send --options), as stored.
			"options" = mcp_inbox_options(m.metadata_json),
		}
		if m.read_at == "" && m.direction != "agent_to_user" do append(&unread, m.message_id)
	}
	if len(rows) == limit do data.next_cursor = rows[len(rows) - 1].created_at
	if !vault.control_catalog_data_ok("inbox.read", data) do return {}, nil, "request_failed"
	return data, unread[:], ""
}

// The labels of a quick-reply question, from the message metadata: plain
// labels as the sender stored them (never sealed text). Empty for others.
// inbox.read and messages.read share it.
mcp_inbox_options :: proc(metadata: string) -> json.Array {
	out := make(json.Array, 0, 0, context.temp_allocator)
	for label in content.flat_question_labels(metadata) {
		if label == "" || len(label) > 200 || strings.contains(label, "vault:v") do continue
		append(&out, json.String(label))
		if len(out) == 20 do break
	}
	return out
}

// mcp_inbox_ack marks what a successful read returned, and records that the
// agent called in. Neither is authority: a failure leaves messages unread.
mcp_inbox_ack :: proc(ctx: rawptr, view: mcp.Access_View, instance_id: string, ids: []string) {
	g := (^App_Graph)(ctx);principal := mcp.control_auth(view.owner)
	agent.touch_external_instance(&g.agents, domain.User_ID(view.owner), instance_id)
	if len(ids) == 0 do return
	n, _, err := content.mark_messages_read_by_ids_at(&g.content, principal, ids)
	if err.code != .None || n == 0 do return
	if c, ok, _ := content.get_conversation_by_instance(&g.content, principal, instance_id); ok {
		http.publish_messages_read(&g.content_handlers, view.owner, c, ids, instance_id)
	}
}

mcp_inbox_send :: proc(ctx: rawptr, raw: string, view: mcp.Access_View, args: mcp.External_Arguments, digest, sealed_body: string) -> (string, string) {
	g := (^App_Graph)(ctx)
	uow, begun, err := iface.unit_of_work_begin(&g.uow_factory);if !begun || err.code != .None do return "", "request_failed"
	finished := false;defer if !finished do iface.unit_of_work_rollback(&uow)
	if code := mcp_task_write_check(g, raw, view, "inbox.send");code != "" do return "", code
	prior, _, seen, rerr := sqlite.mcp_receipt_get(&g.db, view.owner, view.grant, "inbox.send", args.request_id)
	if rerr.code != .None do return "", "request_failed"
	if seen {
		if prior != digest do return "", "idempotency_conflict"
		stored, ok := sqlite.mcp_receipt_result(&g.db, view.owner, view.grant, "inbox.send", args.request_id)
		if !ok || stored == "" do return "", "request_failed"
		return stored, ""
	}
	if sealed_body == "" do return "", "receipt_missing"
	vid, epoch, _, parsed := vault.envelope_parse(sealed_body, context.temp_allocator);buf: [16]byte
	if parsed != .Ok || epoch != view.epoch || vault.vault_id_hex(vid, buf[:]) != view.vault_id do return "", "decryption_unavailable"
	bound, bcode := mcp_inbox_bound(g, view, args.agent_instance_id);if bcode != "" do return "", bcode
	defer domain.agent_instance_destroy(&bound.instance)
	principal := mcp.control_auth(view.owner)
	metadata, _ := json.marshal(struct {source, delegated_client_id, delegated_grant_id: string}{"mcp", view.client, view.grant}, allocator = context.temp_allocator)
	m, saved, serr := content.send_external_agent_message(&g.content, principal, args.agent_instance_id, {body = sealed_body, message_type = "text", metadata_json = string(metadata)}, platform.generate_id(&g.ids, "msg_"))
	if !saved || serr.code != .None do return "", mcp_external_error(serr)
	encoded, merr := json.marshal(mcp.External_Inbox_Send_Result{agent_instance_id = args.agent_instance_id, conversation_id = m.conversation_id, message_id = m.message_id, created_at = m.created_at}, allocator = context.temp_allocator)
	if merr != nil do return "", "request_failed"
	if perr := sqlite.mcp_receipt_put(&g.db, view.owner, view.grant, "inbox.send", args.request_id, digest, m.message_id, string(encoded));perr.code != .None do return "", "request_failed"
	committed, commit_err := iface.unit_of_work_commit(&uow);finished = true
	if !committed || commit_err.code != .None do return "", "request_failed"
	// After commit: the owner's open chat refreshes; the body stays sealed.
	agent.touch_external_instance(&g.agents, domain.User_ID(view.owner), args.agent_instance_id)
	http.publish_user_message_created(&g.content_handlers, principal, m.conversation_id, m)
	return string(encoded), ""
}
