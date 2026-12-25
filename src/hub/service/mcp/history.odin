package mcp

// messages.read (scope mcp:messages:read) and topics.read (scope mcp:topics:open)
// open in full what recall.search finds in chats and knowledge topics. Read-only:
// nothing is marked read and no agent is woken.
MESSAGES_READ_LIMIT_DEFAULT :: 20
MESSAGES_READ_LIMIT_MAX :: 50

history_tool :: proc(tool: string) -> bool {return tool == "messages.read" || tool == "topics.read"}

History_Arguments :: struct {
	conversation_id, message_id, cursor, topic_id: string,
	limit: int,
}
// Returns the sealed records for the decrypting party to open.
History_Proc :: proc(ctx: rawptr, view: Access_View, tool: string, args: History_Arguments) -> (Control_Data, string)
