package mcp

import contracts "odin_test:contracts"

// messages.answer (N9): answer, as the connected user, a grouped question
// (chat send --questions-file) or a quick-reply question (chat send --options)
// that messages.read shows. It is the UI answer path (content.answer_questions,
// content.answer_flat_question) with the same validation and the same refusals:
// question_stale once a newer message replaced the question, question_answered
// once another answer was stored. It never accepts or rejects an action card
// and never posts a review verdict: those need the owner in the Ninjy app.
//
// It writes a user message to an agent, so it needs mcp:chains:message as well
// as mcp:messages:read (to see what it answers). No new capability: an existing
// grant gains nothing it did not list. The answer text is sealed by a
// seal_message job under the chains.message capability, which every deployed
// bridge already verifies.
MESSAGES_ANSWER_TOOL :: "messages.answer"
MESSAGES_ANSWER_SEAL_TOOL :: "chains.message"
MESSAGES_ANSWER_BODY_MAX :: 20000
MESSAGES_ANSWER_CUSTOM_MAX :: 8192

Answer_Choice :: struct {
	question_id: string,
	option_ids: []string `json:"option_ids,omitempty"`,
	custom_text: string `json:"custom_text,omitempty"`,
}
Answer_Arguments :: struct {
	request_id, conversation_id, message_id: string,
	// A quick-reply question: the label of the chosen option, as messages.read lists it.
	option: string,
	// Optional reply text; by default one line per answer.
	body: string,
	// A grouped question: one entry per question.
	answers: []Answer_Choice,
}
Answer_Result :: struct {
	conversation_id, message_id, answer_message_id, answered_at: string,
	replayed: bool,
}

// Seals one plain text under this request's grant with the device or hosted
// keyring. Returns the token, or a fixed code.
Answer_Seal_Proc :: proc(seal_ctx: rawptr, plain: string) -> (string, string)
Answer_Proc :: proc(ctx: rawptr, raw: string, view: Access_View, args: Answer_Arguments, digest: string, seal_ctx: rawptr, seal: Answer_Seal_Proc) -> (string, string)

// The idempotency key of an answer is derived from the request, so a retry
// after an unclear result finds its own answer and not "question_answered".
answer_idempotency_key :: proc(owner, grant, request_id: string) -> string {
	return contracts.bot_channel_vault_sha256_hex(transmute([]byte)string_join3(owner, grant, request_id), context.temp_allocator)
}

@(private = "file")
string_join3 :: proc(a, b, c: string) -> string {
	out := make([]byte, len(a) + len(b) + len(c) + 2, context.temp_allocator)
	n := copy(out, a);out[n] = '\n';n += 1
	n += copy(out[n:], b);out[n] = '\n';n += 1
	copy(out[n:], c)
	return string(out)
}
