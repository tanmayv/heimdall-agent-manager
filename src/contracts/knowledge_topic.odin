package contracts

import "core:encoding/json"
import "core:unicode/utf8"

// The Hub observes only routing metadata, the revision, and vault envelopes.
// An append never supplies a replacement header or any existing section.
TOPIC_PAGE_SIZE :: 32
TOPIC_ARCHIVE_BATCH_LIMIT :: 64
TOPIC_REASON_LIMIT :: 4096
TOPIC_HEADER_LIMIT :: 8192
TOPIC_SECTION_LIMIT :: 65536
TOPIC_SECTIONS_LIMIT :: 48
TOPIC_CONTENT_LIMIT :: 262144

Topic_Header :: struct {
	key: string `json:"key,omitempty"`,
	title: string,
	pinned: bool,
	last_updated, last_verified: string,
}

Topic_Source :: struct {
	kind, id: string,
}

Topic_Claim :: struct {
	text: string,
	sources: []Topic_Source,
}

Topic_Section :: struct {
	title: string,
	claims: []Topic_Claim,
	last_updated: string,
}

Topic_Sealed :: struct {
	topic_id, project_id, template_id: string,
	revision: i64,
	header, sealed_key, freshness: string,
	archived: bool,
	sealed_status_reason: string `json:"sealed_status_reason,omitempty"`,
	sealed_health: string `json:"sealed_health,omitempty"`,
	sections: []string `json:"sections,omitempty"`,
}

Topic_Page :: struct {
	topics: []Topic_Sealed,
	next_id, project_id: string,
}

Topic_Write :: struct {
	action, topic_id, project_id, template_id: string,
	expected_revision: i64,
	key_tag, sealed_key, freshness, header: string,
	sections: []string,
	topic_ids: []string `json:"topic_ids,omitempty"`,
	sealed_reason: string `json:"sealed_reason,omitempty"`,
}

Topic_Write_Result :: struct {
	topic_id: string,
	revision: i64,
	topic_ids: []string `json:"topic_ids,omitempty"`,
	card_id: string `json:"card_id,omitempty"`,
}

topic_archive_action :: proc(action: string) -> bool {
	return action == "archive" || action == "unarchive"
}

topic_archive_ids_valid :: proc(ids: []string, archive: bool) -> bool {
	if len(ids) == 0 || len(ids) > TOPIC_ARCHIVE_BATCH_LIMIT || (!archive && len(ids) != 1) do return false
	for id, i in ids {
		if !topic_id_valid(id) do return false
		for prior in ids[:i] do if prior == id do return false
	}
	return true
}

topic_key_valid :: proc(key: string) -> bool {
	if len(key) == 0 || len(key) > 80 || key[0] == '-' || key[len(key)-1] == '-' do return false
	for c in transmute([]u8)key {
		if !(c >= 'a' && c <= 'z') && !(c >= '0' && c <= '9') && c != '-' do return false
	}
	return true
}

topic_id_valid :: proc(id: string) -> bool {
	if len(id) < 6 || len(id) > 80 || id[:5] != "ktop_" do return false
	for c in transmute([]u8)id[5:] {
		if !(c >= 'a' && c <= 'z') && !(c >= '0' && c <= '9') do return false
	}
	return true
}

Topic_Wire_Write :: struct {
	write: Topic_Write,
	review_text: string,
}

// Plaintext contract, used only between an agent and its local Bridge.
Topic_Input :: struct {
	topic_id, scope, project_id, role, key, title, content, after_id: string,
	pinned, verify, clear_sections, include_archived: bool,
	topic_ids: []string `json:"topic_ids,omitempty"`,
	reason: string `json:"reason,omitempty"`,
	sections: []Topic_Section `json:"sections,omitempty"`,
}

Topic_View :: struct {
	topic_id, project_id, template_id: string,
	revision: i64,
	header: Topic_Header,
	sections: []Topic_Section,
	unreadable_sections: int,
	locked, archived: bool,
	health: Topic_Health,
}

Topic_View_Page :: struct {
	topics: []Topic_View,
	next_id, project_id: string,
}

topic_key_tag_valid :: proc(tag: string) -> bool {
	if len(tag) != 64 do return false
	for c in transmute([]u8)tag {
		if !(c >= '0' && c <= '9') && !(c >= 'a' && c <= 'f') do return false
	}
	return true
}

Topic_Automation_Path :: "/api/v1/bridge/knowledge-enrichment"
Topic_Automation_Root :: "/home/tanmay/heimdall-agent-manager"

Topic_Automation_Request :: struct {
	project_id: string,
	proposal_tag: string,
	sealed_health: string,
	write: Topic_Write,
	review_text: string,
}

Topic_Health :: struct {
	possibly_stale, retrieved_never_cited, retrieved, cited: bool,
	// Two or more claims share the same normalized text (REQ-KCFIX-2).
	malformed: bool,
}

Topic_Automation_Memory :: struct {
	id, title, body: string,
}

Topic_Automation_Memories :: struct {
	rows: []Topic_Automation_Memory,
	next_id: string,
}

Topic_Automation_Digest :: struct {
	completion_id: i64,
	chain_id, title, digest, completed_at: string,
}
Topic_Automation_Digests :: struct {
	rows: []Topic_Automation_Digest,
}

Topic_Automation_Chat_Row :: struct {
	message_id, conversation_id, owner_user_id, project_id: string,
	created_at, body, direction, project_binding: string,
}
Topic_Automation_Chat_Page :: struct {
	rows: []Topic_Automation_Chat_Row,
}

// One batch is one transaction (and, for an instance token, one approval).
TOPIC_BATCH_LIMIT :: 64
TOPIC_BATCH_BODY_LIMIT :: 8 * 1024 * 1024

Topic_Batch_Input :: struct {
	entries: []Topic_Batch_Entry,
	reason: string,
}

Topic_Batch_Entry :: struct {
	action, topic_id, scope, project_id, role, key, title, content: string,
	expected_revision: i64,
	pinned, verify, clear_sections: bool,
	sections: []Topic_Section `json:"sections,omitempty"`,
}

Topic_Batch_Write :: struct {
	writes: []Topic_Write,
	sealed_reason: string `json:"sealed_reason,omitempty"`,
}

Topic_Batch_Result :: struct {
	results: []Topic_Write_Result `json:"results,omitempty"`,
	card_id: string `json:"card_id,omitempty"`,
}

Topic_Batch_Item_Error :: struct {
	index: int,
	topic_id: string `json:"topic_id,omitempty"`,
	code, message: string,
	expected_revision: i64 `json:"expected_revision,omitempty"`,
	current_revision: i64 `json:"current_revision,omitempty"`,
}

Topic_Batch_Error_Details :: struct {
	kind: string,
	topics: []Topic_Batch_Item_Error,
}

// The native JSON convenience decoders stop at the first value. Also, the
// tokenizer interprets a raw NUL as EOF. Mutation inputs must consume the
// whole document, allowing only ordinary JSON whitespace after it.
topic_batch_parse_document :: proc(raw: string) -> (json.Value, bool) {
	if len(raw) == 0 || len(raw) > TOPIC_BATCH_BODY_LIMIT || !utf8.valid_string(raw) do return nil, false
	for b in transmute([]byte)raw do if b == 0 do return nil, false
	context.allocator = context.temp_allocator
	p := json.make_parser_from_string(raw, .JSON, true, context.temp_allocator)
	value, err := json.parse_value(&p)
	if err != nil || p.curr_token.kind != .EOF do return nil, false
	end := json.token_end_pos(p.prev_token).offset
	for b in transmute([]byte)raw[end:] {
		if b != ' ' && b != '\t' && b != '\r' && b != '\n' do return nil, false
	}
	return value, true
}
