package domain

// Anchored artifact comment threads and @mentions (REQ-ART-C1..C4,
// docs/plans/artifact-versioning-annotations.md).
//
// Vault boundary: comment bodies and the anchor's text quote fields
// (text_quote / prefix / suffix) arrive vault-sealed from the client and are
// stored opaquely; the Hub never reads them. Everything else here is plaintext
// structural metadata: ids, version numbers, status, anchor kind, numeric
// coordinates, page_path / selector, and the mentions[] routing ids.

ARTIFACT_THREAD_STATUS_OPEN :: "open"
ARTIFACT_THREAD_STATUS_RESOLVED :: "resolved"

ARTIFACT_ANCHOR_GENERAL :: "general"
ARTIFACT_ANCHOR_TEXT :: "text"
ARTIFACT_ANCHOR_IMAGE_BBOX :: "image_bbox"
ARTIFACT_ANCHOR_VIDEO_BBOX :: "video_bbox"
ARTIFACT_ANCHOR_HTML_NODE :: "html_node"

ARTIFACT_MENTION_INSTANCE :: "instance"
ARTIFACT_MENTION_AGENT :: "agent"
ARTIFACT_MENTION_USER :: "user"

artifact_anchor_kind_valid :: proc(kind: string) -> bool {
	switch kind {
	case ARTIFACT_ANCHOR_GENERAL, ARTIFACT_ANCHOR_TEXT, ARTIFACT_ANCHOR_IMAGE_BBOX, ARTIFACT_ANCHOR_VIDEO_BBOX, ARTIFACT_ANCHOR_HTML_NODE:
		return true
	}
	return false
}

artifact_mention_kind_valid :: proc(kind: string) -> bool {
	return kind == ARTIFACT_MENTION_INSTANCE || kind == ARTIFACT_MENTION_AGENT || kind == ARTIFACT_MENTION_USER
}

// Artifact_Mention is one plaintext routing target extracted client-side.
Artifact_Mention :: struct {
	kind: string, // instance | agent | user
	id:   string,
}

// Artifact_Comment is one comment (the thread's first comment or a reply).
// body is vault-sealed by the client and opaque to the Hub.
Artifact_Comment :: struct {
	comment_id:         string,
	thread_id:          string,
	artifact_id:        string,
	owner_user_id:      User_ID,
	artifact_version:   int,
	body:               string,
	author_kind:        string, // "user" | "agent"
	author_id:          string,
	author_instance_id: string,
	batch_id:           string, // review batch that created it ("" otherwise)
	mentions:           []Artifact_Mention,
	created_at:         string,
	updated_at:         string,
}

// Artifact_Comment_Thread is one anchored (or general) discussion bound to the
// artifact version it was opened on. anchor_json is the normalized anchor
// object (plaintext structure + sealed quote fields; see
// content.artifact_anchor_normalize).
Artifact_Comment_Thread :: struct {
	thread_id:              string,
	artifact_id:            string,
	owner_user_id:          User_ID,
	artifact_version:       int,
	status:                 string, // open | resolved
	anchor_kind:            string,
	anchor_json:            string,
	resolved_in_version:    int,
	resolved_by:            string,
	resolved_at:            string,
	created_by_kind:        string,
	created_by_id:          string,
	created_by_instance_id: string,
	batch_id:               string,
	created_at:             string,
	updated_at:             string,
	comment_count:          int,
	comments:               []Artifact_Comment, // filled by list/get
}

// Artifact_Thread_Filter narrows a thread listing. status "" = any;
// version 0 = any.
Artifact_Thread_Filter :: struct {
	status:  string,
	version: int,
	limit:   int,
}

// Artifact_Mention_Thread_Filter selects the threads that mention one agent
// instance across all of the owner's live artifacts (REQ-AML-1..2). A thread
// matches when one of its comments mentions instance_id (kind=instance), or
// mentions agent_id (kind=agent) on an artifact of chain_id, or of project_id
// when the artifact has no chain: the same scope the mention wake routes by.
// status "" = any. since / cursor_* compare against the thread's latest
// matching mention; results are newest first.
Artifact_Mention_Thread_Filter :: struct {
	instance_id:      string,
	agent_id:         string,
	chain_id:         string,
	project_id:       string,
	status:           string,
	since:            string,
	cursor_at:        string,
	cursor_thread_id: string,
	limit:            int,
	include_comments: bool,
}

// Artifact_Mention_Thread is one thread that mentions the caller. thread
// carries comments only when the filter asked for them.
Artifact_Mention_Thread :: struct {
	thread:                 Artifact_Comment_Thread,
	mentioned_as:           string, // instance | agent (instance wins when both)
	last_mentioned_at:      string,
	mentioning_comment_ids: []string,
}

artifact_mention_threads_destroy :: proc(rows: []Artifact_Mention_Thread) {
	for &r in rows {
		artifact_comment_thread_destroy(&r.thread)
		if len(r.mentioned_as) > 0 do delete(r.mentioned_as)
		if len(r.last_mentioned_at) > 0 do delete(r.last_mentioned_at)
		for id in r.mentioning_comment_ids do if len(id) > 0 do delete(id)
		if r.mentioning_comment_ids != nil do delete(r.mentioning_comment_ids)
	}
	delete(rows)
}

// Artifact_Thread_Status_Change is a PATCH of a thread's status.
Artifact_Thread_Status_Change :: struct {
	thread_id:           string,
	artifact_id:         string,
	owner_user_id:       User_ID,
	status:              string,
	resolved_in_version: int,
	resolved_by:         string,
	at:                  string,
}

artifact_mentions_destroy :: proc(m: []Artifact_Mention) {
	for x in m {
		if len(x.kind) > 0 do delete(x.kind)
		if len(x.id) > 0 do delete(x.id)
	}
	delete(m)
}

artifact_comment_destroy :: proc(c: ^Artifact_Comment) {
	if c == nil do return
	for s in ([]string{c.comment_id, c.thread_id, c.artifact_id, string(c.owner_user_id), c.body, c.author_kind, c.author_id, c.author_instance_id, c.batch_id, c.created_at, c.updated_at}) {
		if len(s) > 0 do delete(s)
	}
	if c.mentions != nil do artifact_mentions_destroy(c.mentions)
	c^ = {}
}

artifact_comment_thread_destroy :: proc(t: ^Artifact_Comment_Thread) {
	if t == nil do return
	for s in ([]string{t.thread_id, t.artifact_id, string(t.owner_user_id), t.status, t.anchor_kind, t.anchor_json, t.resolved_by, t.resolved_at, t.created_by_kind, t.created_by_id, t.created_by_instance_id, t.batch_id, t.created_at, t.updated_at}) {
		if len(s) > 0 do delete(s)
	}
	if t.comments != nil {
		for &c in t.comments do artifact_comment_destroy(&c)
		delete(t.comments)
	}
	t^ = {}
}

artifact_comment_threads_destroy :: proc(threads: []Artifact_Comment_Thread) {
	for &t in threads do artifact_comment_thread_destroy(&t)
	delete(threads)
}
