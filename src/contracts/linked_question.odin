package contracts

import "core:strings"

// A user block may bind a durable agent question by message ID. An answer
// event carries only the durable answer reference, never the chat payload.
BLOCK_QUESTION_SOURCE_KEY :: "source_message_id"
BLOCK_QUESTION_ANSWER_KEY :: "answer_message_id"
BLOCK_QUESTION_ANSWER_FETCH :: "linked-answer"

// Flat option IDs index the original metadata array, not its rendered subset.
// Labels may be opaque vault envelopes; clients follow chat's vault gating.
Chat_Question_Option :: struct { id, label: string }

chat_question_answer_id :: proc(source: string) -> string {
	return strings.concatenate({"msg_answer_", source}, context.temp_allocator)
}
