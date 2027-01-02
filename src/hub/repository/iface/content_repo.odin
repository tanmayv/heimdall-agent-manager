package iface

import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"

Content_List_Memory_Archive_Proc :: proc(ctx: rawptr, owner: domain.User_ID, after_id: string) -> (contracts.Memory_Archive_Page, domain.Domain_Error)
Content_Record_Memory_Usage_Proc :: proc(ctx: rawptr, owner: domain.User_ID, deltas: []contracts.Memory_Usage_Delta, now: string) -> domain.Domain_Error
Content_Save_Memory_Proc :: proc(ctx: rawptr, m: domain.Memory) -> (domain.Memory, bool, domain.Domain_Error)
Content_Get_Memory_Proc :: proc(ctx: rawptr, memory_id: string) -> (domain.Memory, bool, domain.Domain_Error)
Content_List_Memories_Proc :: proc(ctx: rawptr, owner_user_id: domain.User_ID) -> ([]domain.Memory, domain.Domain_Error)
Content_Save_Conversation_Proc :: proc(ctx: rawptr, c: domain.Chat_Conversation) -> (domain.Chat_Conversation, bool, domain.Domain_Error)
Content_Get_Conversation_Proc :: proc(ctx: rawptr, conversation_id: string) -> (domain.Chat_Conversation, bool, domain.Domain_Error)
Content_List_Conversations_Proc :: proc(ctx: rawptr, owner_user_id: domain.User_ID, limit: int, cursor: string) -> ([]domain.Chat_Conversation, domain.Domain_Error)
Content_Save_Message_Proc :: proc(ctx: rawptr, m: domain.Chat_Message) -> (domain.Chat_Message, bool, domain.Domain_Error)
Content_Get_Message_Proc :: proc(ctx: rawptr, message_id: string) -> (domain.Chat_Message, bool, domain.Domain_Error)
Content_Update_Message_Proc :: proc(ctx: rawptr, owner_user_id: domain.User_ID, conversation_id, message_id, body, message_status, metadata_json: string) -> (domain.Chat_Message, bool, domain.Domain_Error)
Content_List_Messages_Proc :: proc(ctx: rawptr, conversation_id: string, owner_user_id: domain.User_ID, limit: int, cursor: string) -> ([]domain.Chat_Message, domain.Domain_Error)
Content_List_User_Visible_Messages_Proc :: proc(ctx: rawptr, conversation_id: string, owner_user_id: domain.User_ID, limit: int, cursor: string) -> ([]domain.Chat_Message, domain.Domain_Error)
Content_List_Agent_Inbox_Messages_Proc :: proc(ctx: rawptr, conversation_id: string, owner_user_id: domain.User_ID, agent_instance_id: string, unread_only: bool, receiver_only: bool, include_outgoing: bool, include_debug: bool, limit: int, cursor: string, oldest_first: bool, acp_agent_unread: bool) -> ([]domain.Chat_Message, domain.Domain_Error)
Content_Mark_Messages_Read_Proc :: proc(ctx: rawptr, owner_user_id: domain.User_ID, message_ids: []string, updated_at: string) -> (int, domain.Domain_Error)
// Content_List_Unread_Incoming_IDs_Proc returns the ids of EVERY unread
// agent_to_user message in a conversation (no page cap), for mark-read.
Content_List_Unread_Incoming_IDs_Proc :: proc(ctx: rawptr, conversation_id: string, owner_user_id: domain.User_ID) -> ([]string, domain.Domain_Error)
// Content_Action_Card_Sender_Proc returns the sender instance of the newest
// agent_to_user message that carried this action card (metadata_json
// action_ids, written by chat send --actions). found=false when no message
// carried it (e.g. a curator card).
Content_Action_Card_Sender_Proc :: proc(ctx: rawptr, owner_user_id: domain.User_ID, card_id: string) -> (instance_id: string, found: bool, err: domain.Domain_Error)
Content_Save_Artifact_Proc :: proc(ctx: rawptr, a: domain.Artifact) -> (domain.Artifact, bool, domain.Domain_Error)
Content_Get_Artifact_Proc :: proc(ctx: rawptr, artifact_id: string) -> (domain.Artifact, bool, domain.Domain_Error)
Content_List_Artifacts_Proc :: proc(ctx: rawptr, owner_user_id: domain.User_ID, filter: domain.Artifact_List_Filter) -> ([]domain.Artifact, domain.Domain_Error)
Content_Delete_Artifact_Proc :: proc(ctx: rawptr, artifact_id: string, owner_user_id: domain.User_ID) -> (bool, domain.Domain_Error)
// Content_Save_Artifact_Version_Proc appends a new head version (an upload or a
// rollback) atomically under the database lock: version_conflict (409, details
// {"current_version":N}) when w.base_version is set and stale; the storage
// check runs only when the write grows the owner's storage.artifacts total.
// Returns the new head (without content) and the new version's metadata.
Content_Save_Artifact_Version_Proc :: proc(ctx: rawptr, w: domain.Artifact_Version_Write, check: Storage_Check) -> (domain.Artifact, domain.Artifact_Version, domain.Domain_Error)
// Content_List_Artifact_Versions_Proc lists version metadata (never payloads),
// newest first, versions below before_version (0 = from the head), at most
// limit+1 rows so the caller can tell has_more. Not_Found for a missing or
// soft-deleted artifact or another owner's.
Content_List_Artifact_Versions_Proc :: proc(ctx: rawptr, artifact_id: string, owner: domain.User_ID, before_version, limit: int) -> ([]domain.Artifact_Version, domain.Domain_Error)
// Content_Get_Artifact_Version_Proc reads one version (0 = current). With
// with_content it fills content with that version's exact stored bytes.
Content_Get_Artifact_Version_Proc :: proc(ctx: rawptr, artifact_id: string, owner: domain.User_ID, version_no: int, with_content: bool) -> (domain.Artifact_Version, domain.Domain_Error)
// Artifact comment threads (REQ-ART-C1..C2, content_repo_artifact_comments.odin).
// Content_Save_Artifact_Comments_Proc inserts new threads (each with its
// comments) and replies to existing threads of one live artifact the owner
// holds, all or nothing. Not_Found for a missing artifact or thread (or another
// owner's); Validation_Failed for a version outside 1..current_version.
Content_Save_Artifact_Comments_Proc :: proc(ctx: rawptr, artifact_id: string, owner: domain.User_ID, threads: []domain.Artifact_Comment_Thread, replies: []domain.Artifact_Comment) -> domain.Domain_Error
// Content_List_Artifact_Threads_Proc lists threads with their comments and
// mentions, oldest first (at most filter.limit).
Content_List_Artifact_Threads_Proc :: proc(ctx: rawptr, artifact_id: string, owner: domain.User_ID, filter: domain.Artifact_Thread_Filter) -> ([]domain.Artifact_Comment_Thread, domain.Domain_Error)
Content_Get_Artifact_Thread_Proc :: proc(ctx: rawptr, artifact_id, thread_id: string, owner: domain.User_ID) -> (domain.Artifact_Comment_Thread, domain.Domain_Error)
Content_Set_Artifact_Thread_Status_Proc :: proc(ctx: rawptr, change: domain.Artifact_Thread_Status_Change) -> domain.Domain_Error
// Content_List_Artifact_Mention_Threads_Proc lists the owner's threads that
// mention one instance (or its agent, scoped to the artifact's chain/project),
// across live artifacts, newest matching mention first (REQ-AML-1..3).
Content_List_Artifact_Mention_Threads_Proc :: proc(ctx: rawptr, owner: domain.User_ID, filter: domain.Artifact_Mention_Thread_Filter) -> ([]domain.Artifact_Mention_Thread, domain.Domain_Error)
// Content_Delete_Artifact_Comment_Proc removes one comment (and its mentions);
// the thread goes too when it was its last comment.
Content_Delete_Artifact_Comment_Proc :: proc(ctx: rawptr, artifact_id, thread_id, comment_id: string, owner: domain.User_ID) -> (thread_deleted: bool, err: domain.Domain_Error)
Content_Save_Template_Proc :: proc(ctx: rawptr, t: domain.Template) -> (domain.Template, bool, domain.Domain_Error)
Content_Get_Template_Proc :: proc(ctx: rawptr, template_id: string) -> (domain.Template, bool, domain.Domain_Error)
Content_List_Templates_Proc :: proc(ctx: rawptr, owner_user_id: domain.User_ID) -> ([]domain.Template, domain.Domain_Error)
Content_Delete_Template_Proc :: proc(ctx: rawptr, template_id: string, owner_user_id: domain.User_ID) -> (bool, domain.Domain_Error)

Content_List_Conversation_Project_Links_Proc :: proc(ctx: rawptr, owner_user_id: domain.User_ID) -> ([]domain.Conversation_Project_Link, domain.Domain_Error)

// Newest-activity conversation bound to one instance, with summary fields.
Content_Conversation_By_Instance_Proc :: proc(ctx: rawptr, owner_user_id: domain.User_ID, agent_instance_id: string) -> (domain.Chat_Conversation, bool, domain.Domain_Error)

Content_Repository :: struct {
	list_topics: proc(ctx: rawptr, owner: domain.User_ID, project, role, after: string, agent, include_archived: bool) -> (contracts.Topic_Page, domain.Domain_Error),
	get_topic: proc(ctx: rawptr, owner: domain.User_ID, id: string) -> (contracts.Topic_Sealed, domain.Domain_Error),
	create_topic: proc(ctx: rawptr, owner: domain.User_ID, topic: contracts.Topic_Sealed, key_tag: string) -> domain.Domain_Error,
	update_topic: proc(ctx: rawptr, owner: domain.User_ID, topic: contracts.Topic_Sealed) -> domain.Domain_Error,
	list_topic_chat: proc(ctx: rawptr, owner: domain.User_ID, project, from_time, before_id: string) -> ([]contracts.Topic_Automation_Chat_Row, domain.Domain_Error),
	list_topic_digests: proc(ctx: rawptr, owner: domain.User_ID, project: string, after: i64) -> ([]contracts.Topic_Automation_Digest, domain.Domain_Error),
	set_topic_archived: proc(ctx: rawptr, owner: domain.User_ID, id: string, revision: i64, archived: bool, sealed_reason: string) -> domain.Domain_Error,
	set_topic_health: proc(ctx: rawptr, owner: domain.User_ID, id: string, revision: i64, sealed_health: string) -> domain.Domain_Error,

	set_message_artifacts: proc(ctx: rawptr, owner: domain.User_ID, cid,id,artifact_ids: string) -> domain.Domain_Error,
	set_transcription_generation: proc(ctx: rawptr, id: string, generation: i64) -> domain.Domain_Error,
	transcription_generation: proc(ctx: rawptr, id: string) -> (i64,domain.Domain_Error),
	set_message_request_body_digest: proc(ctx: rawptr,id,digest: string) -> domain.Domain_Error,
	message_request_body_digest: proc(ctx: rawptr,id: string) -> (string,domain.Domain_Error),
	count_recent_voice_notes: proc(ctx: rawptr, owner: domain.User_ID, cutoff: string) -> (int,domain.Domain_Error),
	list_expired_transcribing: proc(ctx: rawptr, cutoff: string, limit: int) -> ([]domain.Chat_Message,domain.Domain_Error),
	claim_message_request: proc(ctx: rawptr, message_id: string) -> (bool, domain.Domain_Error),
	conversation_by_instance: Content_Conversation_By_Instance_Proc,
 action_conversation: proc(ctx:rawptr,owner:domain.User_ID,instance_id:string)->(domain.Chat_Conversation,bool,domain.Domain_Error),
	get_input_delivery: Content_Get_Input_Delivery_Proc,
	save_input_delivery: Content_Save_Input_Delivery_Proc,
	list_open_input_deliveries: Content_List_Open_Input_Deliveries_Proc,
	get_send_now_batch: Content_Get_Send_Now_Batch_Proc,
	find_send_now_batch: Content_Find_Send_Now_Batch_Proc,
	save_send_now_batch: Content_Save_Send_Now_Batch_Proc,
	get_input_runtime: Content_Get_Input_Runtime_Proc,
	save_input_runtime: Content_Save_Input_Runtime_Proc,
	set_message_delivery_flags: Content_Set_Message_Delivery_Flags_Proc,
	// Reply origin (R7, reply_origin.odin).
	record_input_consumption: Content_Record_Input_Consumption_Proc,
	list_input_consumptions: Content_List_Input_Consumptions_Proc,
	get_reply_watermark: Content_Get_Reply_Watermark_Proc,
	advance_reply_watermark: Content_Advance_Reply_Watermark_Proc,
	set_authenticated_channel_origin: proc(ctx: rawptr, owner: domain.User_ID, conversation_id, message_id, provider, binding_id: string) -> (bool, domain.Domain_Error),
	message_origin: Content_Message_Origin_Proc,
	conversation_has_channel: Content_Conversation_Has_Channel_Proc,
	// The unread tray's message high-water mark (agent_notified.odin).
	note_agent_notified: Content_Note_Agent_Notified_Proc,
	agent_notified_through: Content_Agent_Notified_Through_Proc,
	ctx: rawptr,
	// Atomically insert one answer only while source is the last visible row.
	// A duplicate returns the original row with inserted=false, before freshness.
	answer_question: proc(ctx: rawptr, source: domain.Chat_Message, answer: domain.Chat_Message) -> (saved: domain.Chat_Message, inserted: bool, err: domain.Domain_Error),
	// Durable binding survives the block being cleared. Missing is not an error.
	bind_linked_question: proc(ctx: rawptr, owner: domain.User_ID, source: string, task: domain.Task_ID) -> domain.Domain_Error,
	linked_question_task: proc(ctx: rawptr, owner: domain.User_ID, source: string) -> (domain.Task_ID, domain.Domain_Error),
	// Newest durable insertion, independent of chronological history pagination.
	latest_user_visible_message: proc(ctx: rawptr, conversation_id: string, owner: domain.User_ID) -> (domain.Chat_Message, bool, domain.Domain_Error),
	list_memory_archive: Content_List_Memory_Archive_Proc,
	record_memory_usage: Content_Record_Memory_Usage_Proc,
	save_memory: Content_Save_Memory_Proc,
	get_memory: Content_Get_Memory_Proc,
	list_memories: Content_List_Memories_Proc,
	save_conversation: Content_Save_Conversation_Proc,
	get_conversation: Content_Get_Conversation_Proc,
	list_conversations: Content_List_Conversations_Proc,
	list_conversation_project_links: Content_List_Conversation_Project_Links_Proc,
	save_message: Content_Save_Message_Proc,
	get_message: Content_Get_Message_Proc,
	update_message: Content_Update_Message_Proc,
	list_messages: Content_List_Messages_Proc,
	list_user_visible_messages: Content_List_User_Visible_Messages_Proc,
	// A project's own chat, and the messages its coordinator exchanged with other
	// projects' coordinators (empty for any other conversation). Optional.
	is_project_chat: proc(ctx: rawptr, c: domain.Chat_Conversation) -> bool,
	list_coordinator_messages: proc(ctx: rawptr, c: domain.Chat_Conversation, limit: int, cursor: string) -> ([]domain.Chat_Message, domain.Domain_Error),
	list_agent_inbox_messages: Content_List_Agent_Inbox_Messages_Proc,
	mark_messages_read: Content_Mark_Messages_Read_Proc,
	save_artifact: Content_Save_Artifact_Proc,
	// save_artifact_counted: save_artifact with a storage quota check under the
	// database lock (usage_repo.odin). nil in fakes: saves without a check.
	save_artifact_counted: proc(ctx: rawptr, a: domain.Artifact, check: Storage_Check) -> (domain.Artifact, bool, domain.Domain_Error),
	get_artifact: Content_Get_Artifact_Proc,
	get_artifact_bounded: proc(ctx:rawptr,id:string,owner:domain.User_ID,cap:int)->(domain.Artifact,int,bool,domain.Domain_Error),
	update_artifact_metadata: proc(ctx:rawptr,id:string,owner:domain.User_ID,name,description,updated_at:string)->(bool,domain.Domain_Error),
	list_artifacts: Content_List_Artifacts_Proc,
	delete_artifact: Content_Delete_Artifact_Proc,
	// Artifact versions (REQ-ART-V1..V6, content_repo_versions.odin). nil in
	// fakes: the content_*_artifact_version* wrappers then answer Not_Implemented.
	save_artifact_version: Content_Save_Artifact_Version_Proc,
	list_artifact_versions: Content_List_Artifact_Versions_Proc,
	get_artifact_version: Content_Get_Artifact_Version_Proc,
	// Artifact comment threads (REQ-ART-C1..C2). nil in fakes: the
	// content_*_artifact_thread*/comment* wrappers then answer Not_Implemented.
	save_artifact_comments: Content_Save_Artifact_Comments_Proc,
	list_artifact_threads: Content_List_Artifact_Threads_Proc,
	get_artifact_thread: Content_Get_Artifact_Thread_Proc,
	set_artifact_thread_status: Content_Set_Artifact_Thread_Status_Proc,
	list_artifact_mention_threads: Content_List_Artifact_Mention_Threads_Proc,
	delete_artifact_comment: Content_Delete_Artifact_Comment_Proc,
	save_template: Content_Save_Template_Proc,
	get_template: Content_Get_Template_Proc,
	list_templates: Content_List_Templates_Proc,
	delete_template: Content_Delete_Template_Proc,
	list_unread_incoming_ids: Content_List_Unread_Incoming_IDs_Proc,
	action_card_sender: Content_Action_Card_Sender_Proc,
}

content_answer_question :: proc(r: ^Content_Repository, source, answer: domain.Chat_Message) -> (domain.Chat_Message, bool, domain.Domain_Error) {
	if r == nil || r.answer_question == nil do return {}, false, domain.domain_error(.Internal_Error, "answer repository is not configured")
	return r.answer_question(r.ctx, source, answer)
}

content_save_memory :: proc(r: ^Content_Repository, m: domain.Memory) -> (domain.Memory, bool, domain.Domain_Error) { if r == nil || r.save_memory == nil do return {}, false, domain.domain_error(.Internal_Error, "content repository is not configured"); return r.save_memory(r.ctx, m) }
content_get_memory :: proc(r: ^Content_Repository, id: string) -> (domain.Memory, bool, domain.Domain_Error) { if r == nil || r.get_memory == nil do return {}, false, domain.domain_error(.Internal_Error, "content repository is not configured"); return r.get_memory(r.ctx, id) }
content_list_memories :: proc(r: ^Content_Repository, owner: domain.User_ID) -> ([]domain.Memory, domain.Domain_Error) { if r == nil || r.list_memories == nil do return nil, domain.domain_error(.Internal_Error, "content repository is not configured"); return r.list_memories(r.ctx, owner) }
content_save_conversation :: proc(r: ^Content_Repository, c: domain.Chat_Conversation) -> (domain.Chat_Conversation, bool, domain.Domain_Error) { if r == nil || r.save_conversation == nil do return {}, false, domain.domain_error(.Internal_Error, "content repository is not configured"); return r.save_conversation(r.ctx, c) }
content_get_conversation :: proc(r: ^Content_Repository, id: string) -> (domain.Chat_Conversation, bool, domain.Domain_Error) { if r == nil || r.get_conversation == nil do return {}, false, domain.domain_error(.Internal_Error, "content repository is not configured"); return r.get_conversation(r.ctx, id) }
content_list_conversations :: proc(r: ^Content_Repository, owner: domain.User_ID, limit: int, cursor: string) -> ([]domain.Chat_Conversation, domain.Domain_Error) { if r == nil || r.list_conversations == nil do return nil, domain.domain_error(.Internal_Error, "content repository is not configured"); return r.list_conversations(r.ctx, owner, limit, cursor) }
content_conversation_by_instance :: proc(r: ^Content_Repository, owner: domain.User_ID, agent_instance_id: string) -> (domain.Chat_Conversation, bool, domain.Domain_Error) { if r == nil || r.conversation_by_instance == nil do return {}, false, domain.domain_error(.Internal_Error, "content repository is not configured"); return r.conversation_by_instance(r.ctx, owner, agent_instance_id) }
content_save_message :: proc(r: ^Content_Repository, m: domain.Chat_Message) -> (domain.Chat_Message, bool, domain.Domain_Error) { if r == nil || r.save_message == nil do return {}, false, domain.domain_error(.Internal_Error, "content repository is not configured"); return r.save_message(r.ctx, m) }
content_get_message :: proc(r: ^Content_Repository, id: string) -> (domain.Chat_Message, bool, domain.Domain_Error) { if r == nil || r.get_message == nil do return {}, false, domain.domain_error(.Internal_Error, "content repository is not configured"); return r.get_message(r.ctx, id) }
content_update_message :: proc(r: ^Content_Repository, owner: domain.User_ID, cid, id, body, status, metadata_json: string) -> (domain.Chat_Message, bool, domain.Domain_Error) { if r == nil || r.update_message == nil do return {}, false, domain.domain_error(.Internal_Error, "content repository is not configured"); return r.update_message(r.ctx, owner, cid, id, body, status, metadata_json) }
content_list_messages :: proc(r: ^Content_Repository, id: string, owner: domain.User_ID, limit: int, cursor: string) -> ([]domain.Chat_Message, domain.Domain_Error) { if r == nil || r.list_messages == nil do return nil, domain.domain_error(.Internal_Error, "content repository is not configured"); return r.list_messages(r.ctx, id, owner, limit, cursor) }
content_is_project_chat :: proc(r: ^Content_Repository, c: domain.Chat_Conversation) -> bool { return r != nil && r.is_project_chat != nil && r.is_project_chat(r.ctx, c) }
content_list_coordinator_messages :: proc(r: ^Content_Repository, c: domain.Chat_Conversation, limit: int, cursor: string) -> ([]domain.Chat_Message, domain.Domain_Error) { if r == nil || r.list_coordinator_messages == nil do return nil, {}; return r.list_coordinator_messages(r.ctx, c, limit, cursor) }
content_list_user_visible_messages :: proc(r: ^Content_Repository, id: string, owner: domain.User_ID, limit: int, cursor: string) -> ([]domain.Chat_Message, domain.Domain_Error) { if r == nil do return nil, domain.domain_error(.Internal_Error, "content repository is not configured"); if r.list_user_visible_messages != nil do return r.list_user_visible_messages(r.ctx, id, owner, limit, cursor); if r.list_messages == nil do return nil, domain.domain_error(.Internal_Error, "content repository is not configured"); return r.list_messages(r.ctx, id, owner, limit, cursor) }
content_list_agent_inbox_messages :: proc(r: ^Content_Repository, id: string, owner: domain.User_ID, agent_instance_id: string, unread_only, receiver_only, include_outgoing, include_debug: bool, limit: int, cursor: string, oldest_first: bool = false, acp_agent_unread: bool = false) -> ([]domain.Chat_Message, domain.Domain_Error) { if r == nil || r.list_agent_inbox_messages == nil do return nil, domain.domain_error(.Internal_Error, "content repository is not configured"); return r.list_agent_inbox_messages(r.ctx, id, owner, agent_instance_id, unread_only, receiver_only, include_outgoing, include_debug, limit, cursor, oldest_first, acp_agent_unread) }
content_mark_messages_read :: proc(r: ^Content_Repository, owner: domain.User_ID, message_ids: []string, updated_at: string) -> (int, domain.Domain_Error) { if r == nil || r.mark_messages_read == nil do return 0, domain.domain_error(.Internal_Error, "content repository is not configured"); return r.mark_messages_read(r.ctx, owner, message_ids, updated_at) }
content_save_artifact :: proc(r: ^Content_Repository, a: domain.Artifact) -> (domain.Artifact, bool, domain.Domain_Error) { if r == nil || r.save_artifact == nil do return {}, false, domain.domain_error(.Internal_Error, "content repository is not configured"); return r.save_artifact(r.ctx, a) }
content_get_artifact :: proc(r: ^Content_Repository, id: string) -> (domain.Artifact, bool, domain.Domain_Error) { if r == nil || r.get_artifact == nil do return {}, false, domain.domain_error(.Internal_Error, "content repository is not configured"); return r.get_artifact(r.ctx, id) }
content_list_artifacts :: proc(r: ^Content_Repository, owner: domain.User_ID, filter: domain.Artifact_List_Filter) -> ([]domain.Artifact, domain.Domain_Error) { if r == nil || r.list_artifacts == nil do return nil, domain.domain_error(.Internal_Error, "content repository is not configured"); return r.list_artifacts(r.ctx, owner, filter) }
content_delete_artifact :: proc(r: ^Content_Repository, id: string, owner: domain.User_ID) -> (bool, domain.Domain_Error) { if r == nil || r.delete_artifact == nil do return false, domain.domain_error(.Internal_Error, "content repository is not configured"); return r.delete_artifact(r.ctx, id, owner) }
content_save_artifact_version :: proc(r: ^Content_Repository, w: domain.Artifact_Version_Write, check: Storage_Check) -> (domain.Artifact, domain.Artifact_Version, domain.Domain_Error) {
	if r == nil || r.save_artifact_version == nil do return {}, {}, domain.domain_error(.Not_Implemented, "artifact versions are not supported by this repository")
	return r.save_artifact_version(r.ctx, w, check)
}
content_list_artifact_versions :: proc(r: ^Content_Repository, id: string, owner: domain.User_ID, before_version, limit: int) -> ([]domain.Artifact_Version, domain.Domain_Error) {
	if r == nil || r.list_artifact_versions == nil do return nil, domain.domain_error(.Not_Implemented, "artifact versions are not supported by this repository")
	return r.list_artifact_versions(r.ctx, id, owner, before_version, limit)
}
content_get_artifact_version :: proc(r: ^Content_Repository, id: string, owner: domain.User_ID, version_no: int, with_content: bool) -> (domain.Artifact_Version, domain.Domain_Error) {
	if r == nil || r.get_artifact_version == nil do return {}, domain.domain_error(.Not_Implemented, "artifact versions are not supported by this repository")
	return r.get_artifact_version(r.ctx, id, owner, version_no, with_content)
}
ARTIFACT_THREADS_UNSUPPORTED :: "artifact comment threads are not supported by this repository"
content_save_artifact_comments :: proc(r: ^Content_Repository, artifact_id: string, owner: domain.User_ID, threads: []domain.Artifact_Comment_Thread, replies: []domain.Artifact_Comment) -> domain.Domain_Error {
	if r == nil || r.save_artifact_comments == nil do return domain.domain_error(.Not_Implemented, ARTIFACT_THREADS_UNSUPPORTED)
	return r.save_artifact_comments(r.ctx, artifact_id, owner, threads, replies)
}
content_list_artifact_threads :: proc(r: ^Content_Repository, artifact_id: string, owner: domain.User_ID, filter: domain.Artifact_Thread_Filter) -> ([]domain.Artifact_Comment_Thread, domain.Domain_Error) {
	if r == nil || r.list_artifact_threads == nil do return nil, domain.domain_error(.Not_Implemented, ARTIFACT_THREADS_UNSUPPORTED)
	return r.list_artifact_threads(r.ctx, artifact_id, owner, filter)
}
content_get_artifact_thread :: proc(r: ^Content_Repository, artifact_id, thread_id: string, owner: domain.User_ID) -> (domain.Artifact_Comment_Thread, domain.Domain_Error) {
	if r == nil || r.get_artifact_thread == nil do return {}, domain.domain_error(.Not_Implemented, ARTIFACT_THREADS_UNSUPPORTED)
	return r.get_artifact_thread(r.ctx, artifact_id, thread_id, owner)
}
content_set_artifact_thread_status :: proc(r: ^Content_Repository, change: domain.Artifact_Thread_Status_Change) -> domain.Domain_Error {
	if r == nil || r.set_artifact_thread_status == nil do return domain.domain_error(.Not_Implemented, ARTIFACT_THREADS_UNSUPPORTED)
	return r.set_artifact_thread_status(r.ctx, change)
}
content_list_artifact_mention_threads :: proc(r: ^Content_Repository, owner: domain.User_ID, filter: domain.Artifact_Mention_Thread_Filter) -> ([]domain.Artifact_Mention_Thread, domain.Domain_Error) {
	if r == nil || r.list_artifact_mention_threads == nil do return nil, domain.domain_error(.Not_Implemented, ARTIFACT_THREADS_UNSUPPORTED)
	return r.list_artifact_mention_threads(r.ctx, owner, filter)
}
content_delete_artifact_comment :: proc(r: ^Content_Repository, artifact_id, thread_id, comment_id: string, owner: domain.User_ID) -> (bool, domain.Domain_Error) {
	if r == nil || r.delete_artifact_comment == nil do return false, domain.domain_error(.Not_Implemented, ARTIFACT_THREADS_UNSUPPORTED)
	return r.delete_artifact_comment(r.ctx, artifact_id, thread_id, comment_id, owner)
}
content_save_template :: proc(r: ^Content_Repository, t: domain.Template) -> (domain.Template, bool, domain.Domain_Error) { if r == nil || r.save_template == nil do return {}, false, domain.domain_error(.Internal_Error, "content repository is not configured"); return r.save_template(r.ctx, t) }
content_get_template :: proc(r: ^Content_Repository, id: string) -> (domain.Template, bool, domain.Domain_Error) { if r == nil || r.get_template == nil do return {}, false, domain.domain_error(.Internal_Error, "content repository is not configured"); return r.get_template(r.ctx, id) }
content_list_templates :: proc(r: ^Content_Repository, owner: domain.User_ID) -> ([]domain.Template, domain.Domain_Error) { if r == nil || r.list_templates == nil do return nil, domain.domain_error(.Internal_Error, "content repository is not configured"); return r.list_templates(r.ctx, owner) }
content_delete_template :: proc(r: ^Content_Repository, id: string, owner: domain.User_ID) -> (bool, domain.Domain_Error) { if r == nil || r.delete_template == nil do return false, domain.domain_error(.Internal_Error, "content repository is not configured"); return r.delete_template(r.ctx, id, owner) }

// content_list_unread_incoming_ids: supported=false when the repository does
// not implement it (callers then fall back to their paged scan).
content_action_card_sender :: proc(r: ^Content_Repository, owner: domain.User_ID, card_id: string) -> (string, bool, domain.Domain_Error) {
	if r == nil || r.action_card_sender == nil || card_id == "" do return "", false, {}
	return r.action_card_sender(r.ctx, owner, card_id)
}

content_list_unread_incoming_ids :: proc(r: ^Content_Repository, conversation_id: string, owner: domain.User_ID) -> (ids: []string, supported: bool, err: domain.Domain_Error) {
	if r == nil || r.list_unread_incoming_ids == nil do return nil, false, domain.Domain_Error{}
	ids, err = r.list_unread_incoming_ids(r.ctx, conversation_id, owner)
	return ids, true, err
}

// The fallback preserves compatibility with alternate/test repositories.
content_list_conversation_project_links :: proc(r: ^Content_Repository, owner: domain.User_ID) -> ([]domain.Conversation_Project_Link, domain.Domain_Error) {
	if r != nil && r.list_conversation_project_links != nil do return r.list_conversation_project_links(r.ctx, owner)
	rows, err := content_list_conversations(r, owner, 200, "")
	if err.code != .None do return nil, err
	defer delete(rows)
	links := make([dynamic]domain.Conversation_Project_Link)
	for c in rows do append(&links, domain.Conversation_Project_Link{conversation_id=c.conversation_id, agent_instance_id=c.agent_instance_id, project_id=c.project_id, chain_id=c.chain_id})
	return links[:], {}
}

content_latest_user_visible_message :: proc(r: ^Content_Repository, cid: string, owner: domain.User_ID) -> (domain.Chat_Message, bool, domain.Domain_Error) {
	if r == nil || r.latest_user_visible_message == nil do return {}, false, domain.domain_error(.Internal_Error, "latest visible message repository is not configured")
	return r.latest_user_visible_message(r.ctx, cid, owner)
}

// Call only for a verified inbound and its transaction-local binding receipt.
content_set_authenticated_channel_origin :: proc(r: ^Content_Repository, owner: domain.User_ID, conversation_id, message_id, provider, binding_id: string) -> (bool, domain.Domain_Error) {
	if r==nil || r.set_authenticated_channel_origin==nil do return false,domain.domain_error(.Internal_Error,"channel origin repository is not configured")
	return r.set_authenticated_channel_origin(r.ctx,owner,conversation_id,message_id,provider,binding_id)
}

content_bind_linked_question :: proc(r: ^Content_Repository, owner: domain.User_ID, source: string, task: domain.Task_ID) -> domain.Domain_Error {
	if r == nil || r.bind_linked_question == nil do return domain.domain_error(.Internal_Error, "linked questions are not configured")
	return r.bind_linked_question(r.ctx, owner, source, task)
}

content_linked_question_task :: proc(r: ^Content_Repository, owner: domain.User_ID, source: string) -> (domain.Task_ID, domain.Domain_Error) {
	if r == nil || r.linked_question_task == nil do return "", {}
	return r.linked_question_task(r.ctx, owner, source)
}
