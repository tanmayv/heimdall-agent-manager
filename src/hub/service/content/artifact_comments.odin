package content

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:math"
import "core:strings"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import platform "odin_test:hub/platform"
import events "odin_test:hub/service/events"
import ownership "odin_test:hub/service/ownership"
import project_service "odin_test:hub/service/project"

// ---- Anchored artifact comment threads & @mentions (REQ-ART-C1..C4) --------
//
// Hub-blind: comment bodies and anchor quote fields (text_quote / prefix /
// suffix) arrive vault-sealed and are stored opaquely; nothing here reads them.
// The plaintext mentions[] ({kind: instance|agent|user, id}) are extracted by
// the client and are the only routing input.
//
// One write = one Unit_Of_Work: threads, comments, mention rows and the
// artifact.comment_mentioned outbox events commit together. Bridge wake notices
// (notify_artifact_mention) are queued as an after-commit hook, so they run
// only after COMMIT, with tx_mutex released (lock order tx_mutex ->
// Bridge_Runtime_Connection.state_mutex is never inverted). Each mentioned
// running instance gets exactly ONE wake per comment or review batch, however
// many comments in the batch mention it (directly or through its agent_id).

ARTIFACT_COMMENT_BODY_MAX_BYTES :: 64 * 1024 // plaintext; armor-aware via text_cap_limit_bytes
ARTIFACT_ANCHOR_QUOTE_MAX_BYTES :: 8 * 1024
ARTIFACT_ANCHOR_JSON_MAX_BYTES :: 64 * 1024
ARTIFACT_ANCHOR_PATH_MAX_BYTES :: 1024
ARTIFACT_ANCHOR_SELECTOR_MAX_BYTES :: 2048
ARTIFACT_MENTIONS_PER_COMMENT_MAX :: 32
ARTIFACT_MENTION_ID_MAX_BYTES :: 128
ARTIFACT_REVIEW_BATCH_MAX_ITEMS :: 100

ARTIFACT_COMMENT_MENTIONED_EVENT :: "artifact.comment_mentioned"
ARTIFACT_MENTION_WAKE_COMMAND :: "notify_artifact_mention"

// Mention delivery outcomes recorded on the durable event (data.delivery).
ARTIFACT_DELIVERY_WAKE :: "wake"           // a running instance was woken (after commit)
ARTIFACT_DELIVERY_INBOX :: "inbox"         // durable event only (user, or target not running)
ARTIFACT_DELIVERY_SELF :: "self"           // the author mentioned itself: no wake
ARTIFACT_DELIVERY_UNKNOWN :: "unknown"     // no such target for this owner: no wake

Artifact_Comment_Input :: struct {
	body:     string, // vault-sealed by the client
	mentions: []domain.Artifact_Mention,
}

// Artifact_Thread_Input opens a thread. artifact_version 0 = current version.
// anchor_json is the raw anchor object ("" = general).
Artifact_Thread_Input :: struct {
	artifact_version: int,
	anchor_kind:      string,
	anchor_json:      string,
	comment:          Artifact_Comment_Input,
}

Artifact_Reply_Input :: struct {
	thread_id:        string,
	artifact_version: int,
	comment:          Artifact_Comment_Input,
}

// Artifact_Review_Batch_Input is a GitHub-PR-style review: several new pins
// and replies submitted together with one coalesced notification.
Artifact_Review_Batch_Input :: struct {
	threads: []Artifact_Thread_Input,
	replies: []Artifact_Reply_Input,
}

// Artifact_Mention_Delivery is the routing outcome of one mention target.
Artifact_Mention_Delivery :: struct {
	kind, id:           string,
	target_instance_id: string,
	delivery:           string,
}

Artifact_Comment_Result :: struct {
	batch_id:    string,
	thread_ids:  []string, // threads touched, in input order (new pins then replies)
	comment_ids: []string,
	deliveries:  []Artifact_Mention_Delivery,
	wakes:       int,      // wake notices queued for after commit
}

// ---- Validation -------------------------------------------------------------

@(private = "file")
acmt_id_char_ok :: proc(c: rune) -> bool {
	return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_' || c == '-' || c == ':' || c == '@'
}

// artifact_mention_id_valid: ids are plaintext routing tokens; reject anything
// that could carry prose or break an event subject.
artifact_mention_id_valid :: proc(id: string) -> bool {
	if len(id) == 0 || len(id) > ARTIFACT_MENTION_ID_MAX_BYTES do return false
	for c in id do if !acmt_id_char_ok(c) do return false
	return true
}

// artifact_mentions_normalize validates and de-duplicates mentions (order kept).
artifact_mentions_normalize :: proc(mentions: []domain.Artifact_Mention) -> ([]domain.Artifact_Mention, domain.Domain_Error) {
	if len(mentions) > ARTIFACT_MENTIONS_PER_COMMENT_MAX do return nil, domain.domain_error(.Validation_Failed, fmt.tprintf("a comment may mention at most %d targets", ARTIFACT_MENTIONS_PER_COMMENT_MAX))
	out := make([dynamic]domain.Artifact_Mention, 0, len(mentions), context.temp_allocator)
	outer: for m in mentions {
		if !domain.artifact_mention_kind_valid(m.kind) do return nil, domain.domain_error(.Validation_Failed, "mention kind must be instance, agent or user")
		if !artifact_mention_id_valid(m.id) do return nil, domain.domain_error(.Validation_Failed, "mention id is invalid")
		for prev in out do if prev.kind == m.kind && prev.id == m.id do continue outer
		append(&out, m)
	}
	return out[:], {}
}

@(private = "file")
acmt_validate_body :: proc(body: string) -> domain.Domain_Error {
	if strings.trim_space(body) == "" do return domain.domain_error(.Validation_Failed, "comment body is required")
	return domain.validate_capped_text("comment body", body, ARTIFACT_COMMENT_BODY_MAX_BYTES)
}

// acmt_json_str writes s as a quoted, escaped JSON string
// (contracts.write_json_string escapes only; it adds no quotes).
@(private = "file")
acmt_json_str :: proc(b: ^strings.Builder, s: string) {
	strings.write_byte(b, '"')
	contracts.write_json_string(b, s)
	strings.write_byte(b, '"')
}

@(private = "file")
acmt_json_number :: proc(v: json.Value) -> (f64, bool) {
	#partial switch n in v {
	case json.Integer: return f64(n), true
	case json.Float: return f64(n), true
	}
	return 0, false
}

@(private = "file")
acmt_json_int :: proc(v: json.Value) -> (i64, bool) {
	#partial switch n in v {
	case json.Integer: return i64(n), true
	case json.Float:
		f := f64(n)
		if f == math.floor(f) && abs(f) < 9e15 do return i64(f), true
	}
	return 0, false
}

@(private = "file")
acmt_write_number :: proc(b: ^strings.Builder, f: f64) {
	if f == math.floor(f) && abs(f) < 9e15 {
		strings.write_i64(b, i64(f))
		return
	}
	fmt.sbprintf(b, "%.6f", f)
}

// acmt_write_bbox validates and writes a normalized 0..1 bounding box.
@(private = "file")
acmt_write_bbox :: proc(b: ^strings.Builder, raw: json.Value) -> domain.Domain_Error {
	obj, is_obj := raw.(json.Object)
	if !is_obj do return domain.domain_error(.Validation_Failed, "anchor bbox must be an object {x,y,w,h}")
	EPS :: 1e-6
	vals: [4]f64
	for key, i in ([4]string{"x", "y", "w", "h"}) {
		v, ok := acmt_json_number(obj[key])
		if !ok || math.is_nan(v) || math.is_inf(v) || v < 0 || v > 1 do return domain.domain_error(.Validation_Failed, "anchor bbox x, y, w, h must be numbers in 0..1")
		vals[i] = v
	}
	for key in obj do if key != "x" && key != "y" && key != "w" && key != "h" do return domain.domain_error(.Validation_Failed, "anchor bbox has an unknown field")
	if vals[2] <= 0 || vals[3] <= 0 || vals[0] + vals[2] > 1 + EPS || vals[1] + vals[3] > 1 + EPS do return domain.domain_error(.Validation_Failed, "anchor bbox must have a positive size inside 0..1")
	strings.write_string(b, `{"x":`); acmt_write_number(b, vals[0])
	strings.write_string(b, `,"y":`); acmt_write_number(b, vals[1])
	strings.write_string(b, `,"w":`); acmt_write_number(b, vals[2])
	strings.write_string(b, `,"h":`); acmt_write_number(b, vals[3])
	strings.write_byte(b, '}')
	return {}
}

// artifact_anchor_normalize validates an anchor of the given kind and returns
// its canonical JSON (only the fields that kind allows, in a fixed order).
// Sealed quote fields are copied verbatim and never inspected; structural
// fields must be plaintext numbers / strings. Unknown fields are refused so
// nothing outside the vault contract can ride along in plaintext.
//
//   general     {}
//   text        {text_quote?, prefix?, suffix?, line_start?, line_end?}
//   image_bbox  {bbox}
//   video_bbox  {bbox, timestamp_ms}
//   html_node   {page_path?, selector?, text_quote?, bbox?, viewport_width?} (selector or bbox required)
artifact_anchor_normalize :: proc(kind, raw: string) -> (string, domain.Domain_Error) {
	k := kind if kind != "" else domain.ARTIFACT_ANCHOR_GENERAL
	if !domain.artifact_anchor_kind_valid(k) do return "", domain.domain_error(.Validation_Failed, "anchor kind must be general, text, image_bbox, video_bbox or html_node")
	if len(raw) > ARTIFACT_ANCHOR_JSON_MAX_BYTES do return "", domain.domain_error(.Validation_Failed, "anchor is too large")
	obj: json.Object
	if strings.trim_space(raw) != "" {
		parsed, perr := json.parse_string(raw, allocator = context.temp_allocator, parse_integers = true)
		if perr != nil do return "", domain.domain_error(.Validation_Failed, "anchor must be a JSON object")
		is_obj: bool
		obj, is_obj = parsed.(json.Object)
		if !is_obj do return "", domain.domain_error(.Validation_Failed, "anchor must be a JSON object")
	}
	allowed: []string
	switch k {
	case domain.ARTIFACT_ANCHOR_GENERAL: allowed = {}
	case domain.ARTIFACT_ANCHOR_TEXT: allowed = {"text_quote", "prefix", "suffix", "line_start", "line_end"}
	case domain.ARTIFACT_ANCHOR_IMAGE_BBOX: allowed = {"bbox"}
	case domain.ARTIFACT_ANCHOR_VIDEO_BBOX: allowed = {"bbox", "timestamp_ms"}
	case domain.ARTIFACT_ANCHOR_HTML_NODE: allowed = {"page_path", "selector", "text_quote", "bbox", "viewport_width"}
	}
	keys: for key in obj {
		if key == "kind" { // tolerated when it repeats the anchor kind
			if s, ok := obj[key].(json.String); ok && string(s) == k do continue keys
			return "", domain.domain_error(.Validation_Failed, "anchor kind does not match anchor_kind")
		}
		for a in allowed do if a == key do continue keys
		return "", domain.domain_error(.Validation_Failed, fmt.tprintf("anchor field %q is not allowed for a %s anchor", key, k))
	}
	b := strings.builder_make(context.temp_allocator)
	strings.write_byte(&b, '{')
	first := true
	sep :: proc(b: ^strings.Builder, first: ^bool, key: string) {
		if !first^ do strings.write_byte(b, ',')
		first^ = false
		strings.write_byte(b, '"'); strings.write_string(b, key); strings.write_string(b, `":`)
	}
	// Sealed (or opaque) quote strings, then plaintext structure.
	for key in ([]string{"text_quote", "prefix", "suffix"}) {
		v, present := obj[key]
		if !present do continue
		s, is_str := v.(json.String)
		if !is_str do return "", domain.domain_error(.Validation_Failed, fmt.tprintf("anchor %s must be a string", key))
		if err := domain.validate_capped_text(fmt.tprintf("anchor %s", key), string(s), ARTIFACT_ANCHOR_QUOTE_MAX_BYTES); err.code != .None do return "", err
		sep(&b, &first, key); acmt_json_str(&b, string(s))
	}
	for key in ([]string{"page_path", "selector"}) {
		v, present := obj[key]
		if !present do continue
		s, is_str := v.(json.String)
		limit := ARTIFACT_ANCHOR_PATH_MAX_BYTES if key == "page_path" else ARTIFACT_ANCHOR_SELECTOR_MAX_BYTES
		if !is_str || len(s) > limit do return "", domain.domain_error(.Validation_Failed, fmt.tprintf("anchor %s must be a string of at most %d bytes", key, limit))
		if key == "page_path" && (strings.contains(string(s), "..") || strings.has_prefix(string(s), "/")) do return "", domain.domain_error(.Validation_Failed, "anchor page_path must be a relative bundle path")
		sep(&b, &first, key); acmt_json_str(&b, string(s))
	}
	line_start, line_end: i64
	for key in ([]string{"line_start", "line_end", "timestamp_ms", "viewport_width"}) {
		v, present := obj[key]
		if !present do continue
		n, is_int := acmt_json_int(v)
		min_value: i64 = 0 if key == "timestamp_ms" else 1
		if !is_int || n < min_value do return "", domain.domain_error(.Validation_Failed, fmt.tprintf("anchor %s must be an integer >= %d", key, min_value))
		if key == "line_start" do line_start = n
		if key == "line_end" do line_end = n
		sep(&b, &first, key); strings.write_i64(&b, n)
	}
	if line_start > 0 && line_end > 0 && line_end < line_start do return "", domain.domain_error(.Validation_Failed, "anchor line_end must be >= line_start")
	if v, present := obj["bbox"]; present {
		sep(&b, &first, "bbox")
		if err := acmt_write_bbox(&b, v); err.code != .None do return "", err
	}
	switch k {
	case domain.ARTIFACT_ANCHOR_IMAGE_BBOX, domain.ARTIFACT_ANCHOR_VIDEO_BBOX:
		if _, has := obj["bbox"]; !has do return "", domain.domain_error(.Validation_Failed, fmt.tprintf("a %s anchor requires bbox", k))
		if k == domain.ARTIFACT_ANCHOR_VIDEO_BBOX {
			if _, has := obj["timestamp_ms"]; !has do return "", domain.domain_error(.Validation_Failed, "a video_bbox anchor requires timestamp_ms")
		}
	case domain.ARTIFACT_ANCHOR_HTML_NODE:
		_, has_sel := obj["selector"]
		_, has_box := obj["bbox"]
		if !has_sel && !has_box do return "", domain.domain_error(.Validation_Failed, "an html_node anchor requires selector or bbox")
	case domain.ARTIFACT_ANCHOR_TEXT:
		_, has_quote := obj["text_quote"]
		if !has_quote && line_start == 0 do return "", domain.domain_error(.Validation_Failed, "a text anchor requires text_quote or line_start")
	}
	strings.write_byte(&b, '}')
	return strings.to_string(b), {}
}

// ---- Writes -------------------------------------------------------------------

// acmt_new_id returns an id unique within this write (time-based generators
// can repeat inside one tight loop).
@(private = "file")
acmt_new_id :: proc(s: ^Content_Service, prefix: string, used: ^map[string]bool) -> string {
	id := platform.generate_id(s.ids, prefix)
	if id == "" do id = platform.time_id_generate(nil, prefix)
	base := id
	for n := 2; used[id]; n += 1 do id = fmt.tprintf("%s_%d", base, n)
	used[id] = true
	return strings.clone(id, context.temp_allocator)
}

create_artifact_thread :: proc(s: ^Content_Service, auth: contracts.Auth_Context, artifact_id: string, input: Artifact_Thread_Input, author: Artifact_Author) -> (Artifact_Comment_Result, domain.Domain_Error) {
	threads := []Artifact_Thread_Input{input}
	return save_artifact_comment_batch(s, auth, artifact_id, {threads = threads}, author, false)
}

reply_artifact_thread :: proc(s: ^Content_Service, auth: contracts.Auth_Context, artifact_id: string, input: Artifact_Reply_Input, author: Artifact_Author) -> (Artifact_Comment_Result, domain.Domain_Error) {
	replies := []Artifact_Reply_Input{input}
	return save_artifact_comment_batch(s, auth, artifact_id, {replies = replies}, author, false)
}

submit_artifact_review_batch :: proc(s: ^Content_Service, auth: contracts.Auth_Context, artifact_id: string, input: Artifact_Review_Batch_Input, author: Artifact_Author) -> (Artifact_Comment_Result, domain.Domain_Error) {
	if len(input.threads) + len(input.replies) == 0 do return {}, domain.domain_error(.Validation_Failed, "a review batch needs at least one comment")
	return save_artifact_comment_batch(s, auth, artifact_id, input, author, true)
}

// save_artifact_comment_batch is the single write path: it validates every
// item first, then commits threads + comments + mentions + mention events in
// one unit of work and queues the coalesced wakes after commit.
save_artifact_comment_batch :: proc(s: ^Content_Service, auth: contracts.Auth_Context, artifact_id: string, input: Artifact_Review_Batch_Input, author: Artifact_Author, is_batch: bool) -> (Artifact_Comment_Result, domain.Domain_Error) {
	owner, ok, err := ownership.owner_from_auth(auth)
	if !ok do return {}, err
	if strings.trim_space(artifact_id) == "" do return {}, domain.domain_error(.Validation_Failed, "artifact_id is required")
	if len(input.threads) + len(input.replies) > ARTIFACT_REVIEW_BATCH_MAX_ITEMS do return {}, domain.domain_error(.Validation_Failed, fmt.tprintf("a review batch may hold at most %d comments", ARTIFACT_REVIEW_BATCH_MAX_ITEMS))
	if s == nil || s.uow_factory == nil do return {}, domain.domain_error(.Internal_Error, "artifact comments need a unit of work")

	// Validate and normalize everything before opening the transaction.
	anchors := make([]string, len(input.threads), context.temp_allocator)
	thread_mentions := make([][]domain.Artifact_Mention, len(input.threads), context.temp_allocator)
	reply_mentions := make([][]domain.Artifact_Mention, len(input.replies), context.temp_allocator)
	for th, i in input.threads {
		if th.artifact_version < 0 do return {}, domain.domain_error(.Validation_Failed, "artifact_version must be a version number")
		anchor, anchor_err := artifact_anchor_normalize(th.anchor_kind, th.anchor_json)
		if anchor_err.code != .None do return {}, anchor_err
		anchors[i] = anchor
		if body_err := acmt_validate_body(th.comment.body); body_err.code != .None do return {}, body_err
		m, m_err := artifact_mentions_normalize(th.comment.mentions)
		if m_err.code != .None do return {}, m_err
		thread_mentions[i] = m
	}
	for r, i in input.replies {
		if strings.trim_space(r.thread_id) == "" do return {}, domain.domain_error(.Validation_Failed, "thread_id is required for a reply")
		if r.artifact_version < 0 do return {}, domain.domain_error(.Validation_Failed, "artifact_version must be a version number")
		if body_err := acmt_validate_body(r.comment.body); body_err.code != .None do return {}, body_err
		m, m_err := artifact_mentions_normalize(r.comment.mentions)
		if m_err.code != .None do return {}, m_err
		reply_mentions[i] = m
	}

	uow, begun, begin_err := iface.unit_of_work_begin(s.uow_factory)
	if !begun do return {}, begin_err
	defer if uow.ctx != nil do iface.unit_of_work_rollback(&uow)

	art: domain.Artifact
	{
		found: bool
		get_err: domain.Domain_Error
		repo := &uow.repos.content
		if repo.get_artifact_bounded == nil do return {}, domain.domain_error(.Internal_Error, "bounded artifact repository not configured")
		art, _, found, get_err = repo.get_artifact_bounded(repo.ctx, artifact_id, owner, 0)
		if !found {
			if get_err.code == .None do get_err = domain.domain_error(.Not_Found, "artifact not found")
			return {}, get_err
		}
	}
	current := max(art.current_version, 1)
	now := platform.clock_now(s.clock)
	used := make(map[string]bool, allocator = context.temp_allocator)
	result := Artifact_Comment_Result{}
	if is_batch do result.batch_id = acmt_new_id(s, "arb_", &used)
	thread_ids := make([dynamic]string, 0, len(input.threads) + len(input.replies), context.temp_allocator)
	comment_ids := make([dynamic]string, 0, len(input.threads) + len(input.replies), context.temp_allocator)

	threads := make([]domain.Artifact_Comment_Thread, len(input.threads), context.temp_allocator)
	for th, i in input.threads {
		version := th.artifact_version if th.artifact_version > 0 else current
		tid := acmt_new_id(s, "ath_", &used)
		cid := acmt_new_id(s, "acmt_", &used)
		comments := make([]domain.Artifact_Comment, 1, context.temp_allocator)
		comments[0] = {comment_id = cid, thread_id = tid, artifact_id = artifact_id, owner_user_id = owner, artifact_version = version,
			body = th.comment.body, author_kind = author.kind, author_id = author.id, author_instance_id = author.instance_id,
			batch_id = result.batch_id, mentions = thread_mentions[i], created_at = now, updated_at = now}
		kind := th.anchor_kind if th.anchor_kind != "" else domain.ARTIFACT_ANCHOR_GENERAL
		threads[i] = {thread_id = tid, artifact_id = artifact_id, owner_user_id = owner, artifact_version = version,
			status = domain.ARTIFACT_THREAD_STATUS_OPEN, anchor_kind = kind, anchor_json = anchors[i],
			created_by_kind = author.kind, created_by_id = author.id, created_by_instance_id = author.instance_id,
			batch_id = result.batch_id, created_at = now, updated_at = now, comments = comments}
		append(&thread_ids, tid)
		append(&comment_ids, cid)
	}
	replies := make([]domain.Artifact_Comment, len(input.replies), context.temp_allocator)
	for r, i in input.replies {
		version := r.artifact_version if r.artifact_version > 0 else current
		cid := acmt_new_id(s, "acmt_", &used)
		replies[i] = {comment_id = cid, thread_id = r.thread_id, artifact_id = artifact_id, owner_user_id = owner, artifact_version = version,
			body = r.comment.body, author_kind = author.kind, author_id = author.id, author_instance_id = author.instance_id,
			batch_id = result.batch_id, mentions = reply_mentions[i], created_at = now, updated_at = now}
		already := false
		for t in thread_ids do if t == r.thread_id do already = true
		if !already do append(&thread_ids, r.thread_id)
		append(&comment_ids, cid)
	}
	if save_err := iface.content_save_artifact_comments(&uow.repos.content, artifact_id, owner, threads, replies); save_err.code != .None do return {}, save_err
	result.thread_ids = thread_ids[:]
	result.comment_ids = comment_ids[:]

	// Mention routing: unique targets across the whole write.
	targets := make([dynamic]domain.Artifact_Mention, context.temp_allocator)
	collect :: proc(targets: ^[dynamic]domain.Artifact_Mention, ms: []domain.Artifact_Mention) {
		outer: for m in ms {
			for t in targets do if t.kind == m.kind && t.id == m.id do continue outer
			append(targets, m)
		}
	}
	for m in thread_mentions do collect(&targets, m)
	for m in reply_mentions do collect(&targets, m)

	wake := new(Artifact_Mention_Wake_Effect, runtime.default_allocator())
	wake.sink = s.bridge_command_sink
	wake.ids = s.ids
	deliveries := make([]Artifact_Mention_Delivery, len(targets), context.temp_allocator)
	for m, i in targets {
		d, inst := artifact_mention_resolve(&uow, art, m, author)
		deliveries[i] = d
		if d.delivery == ARTIFACT_DELIVERY_WAKE do artifact_mention_wake_add(wake, inst.bridge_id, inst.agent_instance_id)
		if emit_err := artifact_mention_emit(s, &uow, art, d, result, author); emit_err.code != .None {
			artifact_mention_wake_discard(wake)
			return {}, emit_err
		}
	}
	result.deliveries = deliveries
	result.wakes = len(wake.targets)
	if len(wake.targets) > 0 {
		heap := runtime.default_allocator()
		wake.artifact_id = strings.clone(artifact_id, heap)
		wake.batch_id = strings.clone(result.batch_id, heap)
		wake.author_kind = strings.clone(author.kind, heap)
		wake.thread_ids = make([]string, len(result.thread_ids), heap)
		for t, i in result.thread_ids do wake.thread_ids[i] = strings.clone(t, heap)
	}

	// Wakes only after COMMIT (tx_mutex released). Without a deferrable hook in
	// a nested unit of work the outer commit is not ours: refuse rather than
	// wake for a write that may still roll back.
	registered := false
	if len(wake.targets) > 0 {
		registered = iface.unit_of_work_after_commit(&uow, {ctx = wake, run = artifact_mention_wake_run, discard = artifact_mention_wake_discard})
		if !registered && uow.nested {
			artifact_mention_wake_discard(wake)
			return {}, domain.domain_error(.Internal_Error, "cannot defer artifact mention wakes")
		}
	}
	committed, commit_err := iface.unit_of_work_commit(&uow)
	uow.ctx = nil
	if !committed {
		if !registered do artifact_mention_wake_discard(wake)
		return {}, commit_err
	}
	if !registered {
		if len(wake.targets) > 0 do artifact_mention_wake_run(wake)
		else do artifact_mention_wake_discard(wake)
	}
	return result, {}
}

// artifact_mention_resolve routes one mention target (inside the unit of
// work, so ownership reads are consistent with the write). Only the owner's
// own instances can ever be woken; anything else is recorded as unknown.
//   instance: woken when it is live.
//   agent:    a live instance of that agent bound to the artifact's chain,
//             else to its project; none -> durable inbox only.
//   user:     durable inbox only (the UI live-updates from resource_changed).
artifact_mention_resolve :: proc(uow: ^iface.Unit_Of_Work, art: domain.Artifact, m: domain.Artifact_Mention, author: Artifact_Author) -> (Artifact_Mention_Delivery, domain.Agent_Instance) {
	context.allocator = context.temp_allocator
	d := Artifact_Mention_Delivery{kind = m.kind, id = m.id, delivery = ARTIFACT_DELIVERY_UNKNOWN}
	owner := art.owner_user_id
	switch m.kind {
	case domain.ARTIFACT_MENTION_USER:
		if m.id == string(owner) do d.delivery = ARTIFACT_DELIVERY_INBOX
		return d, {}
	case domain.ARTIFACT_MENTION_INSTANCE:
		inst, found, _ := iface.agent_get_instance(&uow.repos.agents, m.id)
		if !found || inst.owner_user_id != owner do return d, {}
		d.target_instance_id = inst.agent_instance_id
		if inst.agent_instance_id == author.instance_id {
			d.delivery = ARTIFACT_DELIVERY_SELF
			return d, {}
		}
		d.delivery = ARTIFACT_DELIVERY_WAKE if title_nudge_target_is_live(inst) else ARTIFACT_DELIVERY_INBOX
		return d, inst
	case domain.ARTIFACT_MENTION_AGENT:
		agent, found, _ := iface.agent_get(&uow.repos.agents, m.id)
		if !found || agent.owner_user_id != owner do return d, {}
		d.delivery = ARTIFACT_DELIVERY_INBOX
		inst, ok := artifact_mention_agent_instance(uow, art, m.id)
		if !ok do return d, {}
		d.target_instance_id = inst.agent_instance_id
		if inst.agent_instance_id == author.instance_id {
			d.delivery = ARTIFACT_DELIVERY_SELF
			return d, {}
		}
		d.delivery = ARTIFACT_DELIVERY_WAKE
		return d, inst
	}
	return d, {}
}

// artifact_mention_agent_instance resolves a durable agent_id to the live
// instance serving the artifact's chain (preferred) or project. An agent with
// live instances elsewhere is NOT woken: a mention on this artifact is not
// that instance's work.
artifact_mention_agent_instance :: proc(uow: ^iface.Unit_Of_Work, art: domain.Artifact, agent_id: string) -> (domain.Agent_Instance, bool) {
	if art.chain_id == "" && art.project_id == "" do return {}, false
	rows, err := iface.agent_list_instances_filtered(&uow.repos.agents, art.owner_user_id, {agent_id = agent_id, runtime_statuses = {"running", "idle", "busy"}}, 200, "")
	if err.code != .None do return {}, false
	best := -1
	for inst, i in rows {
		if inst.owner_user_id != art.owner_user_id || inst.agent_id != agent_id || !title_nudge_target_is_live(inst) do continue
		if art.chain_id != "" && inst.chain_id == art.chain_id do return inst, true
		if best < 0 && art.project_id != "" && inst.project_id == art.project_id do best = i
	}
	if best >= 0 do return rows[best], true
	return {}, false
}

// artifact_mention_emit appends one artifact.comment_mentioned event per
// mention target: ids, numbers and the routing outcome only, never prose.
artifact_mention_emit :: proc(s: ^Content_Service, uow: ^iface.Unit_Of_Work, art: domain.Artifact, d: Artifact_Mention_Delivery, result: Artifact_Comment_Result, author: Artifact_Author) -> domain.Domain_Error {
	data := struct {
		artifact_id:        string,
		artifact_version:   int,
		batch_id:           string,
		thread_ids:         []string,
		comment_ids:        []string,
		mention_kind:       string,
		mention_id:         string,
		target_instance_id: string,
		delivery:           string,
		author_kind:        string,
		author_id:          string,
		author_instance_id: string,
		chain_id:           string,
		project_id:         string,
	}{
		artifact_id = art.artifact_id, artifact_version = max(art.current_version, 1), batch_id = result.batch_id,
		thread_ids = result.thread_ids, comment_ids = result.comment_ids,
		mention_kind = d.kind, mention_id = d.id, target_instance_id = d.target_instance_id, delivery = d.delivery,
		author_kind = author.kind, author_id = author.id, author_instance_id = author.instance_id,
		chain_id = art.chain_id, project_id = string(art.project_id),
	}
	encoded, encode_err := json.marshal(data, allocator = context.temp_allocator)
	if encode_err != nil do return domain.domain_error(.Internal_Error, "artifact mention event encoding failed")
	actor := author.id if author.id != "" else "hub"
	_, emit_err := events.emit(&uow.repos.event_outbox, s.clock, {
		owner = string(art.owner_user_id), type = ARTIFACT_COMMENT_MENTIONED_EVENT, class = "occurrence",
		entity_kind = "artifact", entity_id = art.artifact_id,
		subject = fmt.tprintf("ev.%s.artifact.%s.comment_mentioned", art.owner_user_id, art.artifact_id),
		data = string(encoded), actor = actor,
	})
	return emit_err
}

// ---- Post-commit wake notices ------------------------------------------------

Artifact_Mention_Wake_Target :: struct { bridge_id, instance_id: string }

// Artifact_Mention_Wake_Effect is heap-owned: it outlives the request arena
// until the after-commit hook runs or discards it.
Artifact_Mention_Wake_Effect :: struct {
	sink:        project_service.Bridge_Command_Sink,
	ids:         ^platform.ID_Generator,
	artifact_id: string,
	batch_id:    string,
	// author_kind ("user" | "agent") lets the bridge steer a user's mention
	// into a busy agent's turn (REQ-AMN-2/3). Older bridges ignore it.
	author_kind: string,
	thread_ids:  []string,
	targets:     [dynamic]Artifact_Mention_Wake_Target,
}

// artifact_mention_wake_add coalesces: one target per instance per write.
artifact_mention_wake_add :: proc(e: ^Artifact_Mention_Wake_Effect, bridge_id, instance_id: string) {
	if bridge_id == "" || instance_id == "" do return
	for t in e.targets do if t.instance_id == instance_id do return
	heap := runtime.default_allocator()
	if e.targets.allocator.procedure == nil do e.targets = make([dynamic]Artifact_Mention_Wake_Target, heap)
	append(&e.targets, Artifact_Mention_Wake_Target{bridge_id = strings.clone(bridge_id, heap), instance_id = strings.clone(instance_id, heap)})
}

artifact_mention_wake_discard :: proc(ctx: rawptr) {
	e := (^Artifact_Mention_Wake_Effect)(ctx)
	if e == nil do return
	heap := runtime.default_allocator()
	for t in e.targets {
		delete(t.bridge_id, heap)
		delete(t.instance_id, heap)
	}
	delete(e.targets)
	for t in e.thread_ids do delete(t, heap)
	if e.thread_ids != nil do delete(e.thread_ids, heap)
	if e.artifact_id != "" do delete(e.artifact_id, heap)
	if e.batch_id != "" do delete(e.batch_id, heap)
	if e.author_kind != "" do delete(e.author_kind, heap)
	free(e, heap)
}

// artifact_mention_wake_run sends one zero-payload notify_artifact_mention per
// target (ids only; the agent fetches and decrypts the comments itself).
// Best-effort: an offline bridge loses only the wake, never the durable event.
artifact_mention_wake_run :: proc(ctx: rawptr) {
	e := (^Artifact_Mention_Wake_Effect)(ctx)
	defer artifact_mention_wake_discard(ctx)
	for t in e.targets {
		body, command_id := artifact_mention_wake_json(e, t)
		_, _ = project_service.bridge_command_send_runtime(e.sink, {bridge_id = t.bridge_id, command_id = command_id, body_json = body})
	}
}

artifact_mention_wake_json :: proc(e: ^Artifact_Mention_Wake_Effect, t: Artifact_Mention_Wake_Target) -> (body: string, command_id: string) {
	command_id = platform.generate_id(e.ids, "cmd_")
	if command_id == "" do command_id = platform.time_id_generate(nil, "cmd_")
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, `{"type":"`); strings.write_string(&b, ARTIFACT_MENTION_WAKE_COMMAND)
	strings.write_string(&b, `","command_id":`); acmt_json_str(&b, command_id)
	strings.write_string(&b, `,"bridge_id":`); acmt_json_str(&b, t.bridge_id)
	strings.write_string(&b, `,"agent_instance_id":`); acmt_json_str(&b, t.instance_id)
	strings.write_string(&b, `,"artifact_id":`); acmt_json_str(&b, e.artifact_id)
	strings.write_string(&b, `,"batch_id":`); acmt_json_str(&b, e.batch_id)
	if e.author_kind != "" { strings.write_string(&b, `,"author_kind":`); acmt_json_str(&b, e.author_kind) }
	strings.write_string(&b, `,"thread_count":`); strings.write_int(&b, len(e.thread_ids))
	strings.write_string(&b, `,"thread_ids":[`)
	for id, i in e.thread_ids {
		if i > 0 do strings.write_byte(&b, ',')
		acmt_json_str(&b, id)
	}
	strings.write_string(&b, "]}")
	return strings.to_string(b), command_id
}

// ---- Reads and status ------------------------------------------------------------

list_artifact_threads :: proc(s: ^Content_Service, auth: contracts.Auth_Context, artifact_id: string, filter: domain.Artifact_Thread_Filter) -> ([]domain.Artifact_Comment_Thread, domain.Domain_Error) {
	owner, ok, err := ownership.owner_from_auth(auth)
	if !ok do return nil, err
	if filter.status != "" && filter.status != domain.ARTIFACT_THREAD_STATUS_OPEN && filter.status != domain.ARTIFACT_THREAD_STATUS_RESOLVED do return nil, domain.domain_error(.Validation_Failed, "status must be open or resolved")
	if filter.version < 0 do return nil, domain.domain_error(.Validation_Failed, "version must be a version number")
	return iface.content_list_artifact_threads(s.content, artifact_id, owner, filter)
}

get_artifact_thread :: proc(s: ^Content_Service, auth: contracts.Auth_Context, artifact_id, thread_id: string) -> (domain.Artifact_Comment_Thread, domain.Domain_Error) {
	owner, ok, err := ownership.owner_from_auth(auth)
	if !ok do return {}, err
	return iface.content_get_artifact_thread(s.content, artifact_id, thread_id, owner)
}

// ARTIFACT_MENTION_CURSOR_SEP joins the keyset of a mentions page cursor
// (last_mentioned_at, thread_id); both halves are plaintext ids/timestamps.
ARTIFACT_MENTION_CURSOR_SEP :: "|"

// artifact_mention_cursor encodes the keyset after row r (opaque to callers).
artifact_mention_cursor :: proc(r: domain.Artifact_Mention_Thread, allocator := context.allocator) -> string {
	return strings.concatenate({r.last_mentioned_at, ARTIFACT_MENTION_CURSOR_SEP, r.thread.thread_id}, allocator)
}

// list_artifact_mention_threads answers the threads, across all of the owner's
// live artifacts, that mention the calling instance or (scoped to its chain,
// else project) its durable agent (REQ-AML-1..3). status: "open" (default),
// "resolved" or "any". The caller is the authenticated instance; nothing here
// widens what it may read beyond its owner.
list_artifact_mention_threads :: proc(s: ^Content_Service, auth: contracts.Auth_Context, inst: domain.Agent_Instance, status, since, cursor: string, limit: int, include_comments: bool) -> ([]domain.Artifact_Mention_Thread, domain.Domain_Error) {
	owner, ok, err := ownership.owner_from_auth(auth)
	if !ok do return nil, err
	if inst.agent_instance_id == "" || inst.owner_user_id != owner do return nil, domain.domain_error(.Forbidden, "an agent instance token is required")
	filter := domain.Artifact_Mention_Thread_Filter{
		instance_id = inst.agent_instance_id, agent_id = inst.agent_id,
		chain_id = inst.chain_id, project_id = string(inst.project_id),
		since = strings.trim_space(since), limit = limit, include_comments = include_comments,
	}
	switch strings.trim_space(status) {
	case "", domain.ARTIFACT_THREAD_STATUS_OPEN: filter.status = domain.ARTIFACT_THREAD_STATUS_OPEN
	case domain.ARTIFACT_THREAD_STATUS_RESOLVED: filter.status = domain.ARTIFACT_THREAD_STATUS_RESOLVED
	case "any": filter.status = ""
	case: return nil, domain.domain_error(.Validation_Failed, "status must be open, resolved or any")
	}
	if limit < 0 do return nil, domain.domain_error(.Validation_Failed, "limit must be a positive number")
	if c := strings.trim_space(cursor); c != "" {
		at, _, thread_id := strings.partition(c, ARTIFACT_MENTION_CURSOR_SEP)
		if at == "" || thread_id == "" do return nil, domain.domain_error(.Validation_Failed, "cursor is not a mentions cursor")
		filter.cursor_at = at
		filter.cursor_thread_id = thread_id
	}
	return iface.content_list_artifact_mention_threads(s.content, owner, filter)
}

// set_artifact_thread_status resolves (recording resolved_in_version, 0 =
// the current version, and who resolved it) or reopens a thread.
set_artifact_thread_status :: proc(s: ^Content_Service, auth: contracts.Auth_Context, artifact_id, thread_id, status: string, resolved_in_version: int, author: Artifact_Author) -> domain.Domain_Error {
	owner, ok, err := ownership.owner_from_auth(auth)
	if !ok do return err
	if status != domain.ARTIFACT_THREAD_STATUS_OPEN && status != domain.ARTIFACT_THREAD_STATUS_RESOLVED do return domain.domain_error(.Validation_Failed, "status must be open or resolved")
	if resolved_in_version < 0 do return domain.domain_error(.Validation_Failed, "resolved_in_version must be a version number")
	if strings.trim_space(thread_id) == "" do return domain.domain_error(.Validation_Failed, "thread_id is required")
	return iface.content_set_artifact_thread_status(s.content, {thread_id = thread_id, artifact_id = artifact_id, owner_user_id = owner,
		status = status, resolved_in_version = resolved_in_version, resolved_by = author.id, at = platform.clock_now(s.clock)})
}

delete_artifact_comment :: proc(s: ^Content_Service, auth: contracts.Auth_Context, artifact_id, thread_id, comment_id: string) -> (bool, domain.Domain_Error) {
	owner, ok, err := ownership.owner_from_auth(auth)
	if !ok do return false, err
	return iface.content_delete_artifact_comment(s.content, artifact_id, thread_id, comment_id, owner)
}
