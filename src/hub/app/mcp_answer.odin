package app

import "core:encoding/json"
import "core:fmt"
import "core:strings"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import sqlite "odin_test:hub/repository/sqlite"
import agent_service "odin_test:hub/service/agent"
import content "odin_test:hub/service/content"
import mcp "odin_test:hub/service/mcp"
import taskv2 "odin_test:hub/service/taskv2"
import http "odin_test:hub/transport/http"
import jsonx "odin_test:lib/jsonx"

// Fixed refusals. They name what to do next and never echo stored text.
MCP_ANSWER_STALE :: "question_stale: a newer message replaced this question, or its task no longer waits for it; read the conversation again with messages.read"
MCP_ANSWER_ANSWERED :: "question_answered: these questions were already answered"
MCP_ANSWER_NOT_QUESTION :: "not_a_question: this message asks no question that MCP can answer"
MCP_ANSWER_CARDS :: "needs_ninjy_app: this message carries action cards and no question; decide them in the Ninjy app"
MCP_ANSWER_PAUSED :: "conflict: conversation_paused"

// messages.answer (mcp.MESSAGES_ANSWER_TOOL). Order: receipt replay, then the
// question checks (before any text is sealed), then sealing, then the UI
// answer service, which checks stale/answered again when it stores.
mcp_answer_question :: proc(ctx: rawptr, raw: string, view: mcp.Access_View, args: mcp.Answer_Arguments, digest: string, seal_ctx: rawptr, seal: mcp.Answer_Seal_Proc) -> (string, string) {
	g := (^App_Graph)(ctx)
	context.allocator = context.temp_allocator
	tool := mcp.MESSAGES_ANSWER_TOOL
	if code := mcp_task_write_check(g, raw, view, tool);code != "" do return "", code
	prior, _, seen, rerr := sqlite.mcp_receipt_get(&g.db, view.owner, view.grant, tool, args.request_id)
	if rerr.code != .None do return "", "request_failed"
	if seen {
		if prior != digest do return "", "idempotency_conflict"
		stored, ok := sqlite.mcp_receipt_result(&g.db, view.owner, view.grant, tool, args.request_id)
		replay: mcp.Answer_Result
		if !ok || json.unmarshal_string(stored, &replay, .JSON, context.temp_allocator) != nil do return "", "request_failed"
		replay.replayed = true
		encoded, merr := json.marshal(replay, allocator = context.temp_allocator)
		if merr != nil do return "", "request_failed"
		return string(encoded), ""
	}
	principal := mcp.control_auth(view.owner)
	chat, found, cerr := content.get_conversation(&g.content, principal, args.conversation_id)
	if !found || string(chat.owner_user_id) != view.owner {
		if cerr.code == .None || cerr.code == .Not_Found || cerr.code == .Forbidden || found do return "", "not_found"
		return "", "request_failed"
	}
	source, source_found, serr := iface.content_get_message(&g.repos.content, args.message_id)
	if serr.code != .None && serr.code != .Not_Found do return "", "request_failed"
	if !source_found || source.owner_user_id != chat.owner_user_id || source.conversation_id != chat.conversation_id || source.direction == "agent_to_agent" do return "", "not_found"
	grouped := source.message_type == "multi_question"
	// The same source test as the UI paths (and linked task blocks).
	if !taskv2.chat_question_source(source) {
		if _, cards := jsonx.extract_raw_array(source.metadata_json, "action_ids", top_level_only = true, allocator = context.temp_allocator);cards do return "", MCP_ANSWER_CARDS
		return "", MCP_ANSWER_NOT_QUESTION
	}
	if grouped && args.option != "" do return "", "question_invalid: this is a grouped question; send answers, one per question"
	if !grouped && len(args.answers) > 0 do return "", "question_invalid: this is a quick-reply question; send option with one of its options"
	key := mcp.answer_idempotency_key(view.owner, view.grant, args.request_id)
	// Answered or replaced: refuse before anything is sealed.
	previous, answered, perr := iface.content_get_message(&g.repos.content, content.question_answer_id(source.message_id))
	if perr.code != .None && perr.code != .Not_Found do return "", "request_failed"
	if answered {
		if !grouped || mcp_answer_key(previous) != key do return "", MCP_ANSWER_ANSWERED
		// This request's own answer, stored before an unclear result.
		return mcp_answer_finish(g, view, args, digest, chat.conversation_id, source, previous, false)
	}
	if !content.message_is_latest_visible(&g.content, source) do return "", MCP_ANSWER_STALE
	if denied := http.conversation_control_allowed(&g.content_handlers, principal, chat.conversation_id, true);denied.code != .None {
		if denied.code == .Conflict do return "", MCP_ANSWER_PAUSED
		return "", mcp_task_error(denied)
	}
	saved: domain.Chat_Message
	inserted: bool
	err: domain.Domain_Error
	if grouped {
		group, invalid := content.question_group_from_metadata(source.metadata_json)
		if invalid != "" do return "", MCP_ANSWER_NOT_QUESTION
		submission := contracts.Multi_Question_Submission{version = 1, idempotency_key = key, answers = make([]contracts.Multi_Question_Answer, len(args.answers))}
		for c, i in args.answers do submission.answers[i] = {question_id = c.question_id, option_ids = c.option_ids}
		if why := contracts.multi_question_validate_answers(group, submission);why != "" do return "", strings.concatenate({"question_invalid: ", why})
		body := args.body if args.body != "" else mcp_answer_summary(args.answers)
		code: string
		if submission.body, code = seal(seal_ctx, body);code != "" do return "", code
		for c, i in args.answers do if c.custom_text != "" {
			if submission.answers[i].custom_text, code = seal(seal_ctx, c.custom_text);code != "" do return "", code
		}
		saved, inserted, err = content.answer_questions(&g.content, principal, chat.conversation_id, source.message_id, submission)
	} else {
		labels := content.flat_question_labels(source.metadata_json)
		option := ""
		for label, i in labels do if label != "" && label == args.option {option = fmt.tprintf("%d", i);break}
		if option == "" do return "", "question_invalid: unknown option; use one of the options messages.read lists"
		body := args.body if args.body != "" else args.option
		sealed, code := seal(seal_ctx, body)
		if code != "" do return "", code
		saved, inserted, err = content.answer_flat_question(&g.content, principal, chat.conversation_id, source.message_id, option, sealed)
	}
	#partial switch err.code {
	case .None:
	case .Question_Stale: return "", MCP_ANSWER_STALE
	case .Question_Answered: return "", MCP_ANSWER_ANSWERED
	case .Question_Invalid: return "", strings.concatenate({"question_invalid: ", err.message})
	case: return "", mcp_task_error(err)
	}
	return mcp_answer_finish(g, view, args, digest, chat.conversation_id, source, saved, inserted)
}

@(private = "file")
mcp_answer_key :: proc(answer: domain.Chat_Message) -> string {
	meta, _ := jsonx.extract_raw_object(answer.metadata_json, "multi_question_answer", top_level_only = true, allocator = context.temp_allocator)
	return jsonx.extract_string(meta, "idempotency_key", top_level_only = true, allocator = context.temp_allocator)
}

// The reply text when the caller sends none: one line per question with the
// chosen option ids, or "(written answer)" where the answer is free text (that
// text travels sealed in the answer itself). Ids only: the question and option
// texts are sealed and the hub never reads them.
@(private = "file")
mcp_answer_summary :: proc(answers: []mcp.Answer_Choice) -> string {
	b := strings.builder_make(context.temp_allocator)
	for c, i in answers {
		if i > 0 do strings.write_byte(&b, '\n')
		strings.write_string(&b, c.question_id)
		strings.write_string(&b, ": ")
		if c.custom_text != "" {strings.write_string(&b, c.custom_text);continue}
		strings.write_string(&b, strings.join(c.option_ids, ", ", context.temp_allocator))
	}
	return strings.to_string(b)
}

// After the answer is stored: the open chat refreshes and a stopped agent is
// started as for a UI answer (the answer service already notified a running
// one). The receipt makes a retry with the same request_id return this result.
@(private = "file")
mcp_answer_finish :: proc(g: ^App_Graph, view: mcp.Access_View, args: mcp.Answer_Arguments, digest, cid: string, source, answer: domain.Chat_Message, inserted: bool) -> (string, string) {
	principal := mcp.control_auth(view.owner)
	if inserted {
		http.publish_user_message_created(&g.content_handlers, principal, cid, answer)
		policy, policy_err := http.conversation_write_state(&g.content_handlers, principal, cid)
		if policy_err.code == .None && policy.generation == 0 {
			_, _ = http.restart_stopped_conversation_instance(&g.content_handlers, principal, cid, agent_service.Start_Reason.User_Message)
		}
	}
	result := mcp.Answer_Result{conversation_id = cid, message_id = source.message_id, answer_message_id = answer.message_id, answered_at = answer.created_at, replayed = !inserted}
	encoded, err := json.marshal(result, allocator = context.temp_allocator)
	if err != nil do return "", "request_failed"
	if perr := sqlite.mcp_receipt_put(&g.db, view.owner, view.grant, mcp.MESSAGES_ANSWER_TOOL, args.request_id, digest, answer.message_id, string(encoded));perr.code != .None do return "", "request_failed"
	return string(encoded), ""
}
