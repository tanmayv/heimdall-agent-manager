package contracts

// The Hub observes only routing metadata, the revision, and vault envelopes.
// An append never supplies a replacement header or any existing section.
TOPIC_PAGE_SIZE :: 32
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
}

Topic_Write_Result :: struct {
	topic_id: string,
	revision: i64,
	card_id: string `json:"card_id,omitempty"`,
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
	pinned, verify, clear_sections: bool,
	sections: []Topic_Section `json:"sections,omitempty"`,
}

Topic_View :: struct {
	topic_id, project_id, template_id: string,
	revision: i64,
	header: Topic_Header,
	sections: []Topic_Section,
	unreadable_sections: int,
	locked: bool,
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
