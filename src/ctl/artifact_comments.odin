package main

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import jsonx "odin_test:lib/jsonx"
import vault "odin_test:lib/vault"

// ── Anchored comment threads: list with context, comment, reply, resolve ────
// (REQ-ART-C3, REQ-ART-C5). The Hub is blind: comment bodies and the anchor
// quote fields (text_quote / prefix / suffix) are sealed here before they leave
// ham-ctl and opened here on the way back. Only routing metadata travels in
// plaintext: ids, versions, anchor coordinates/selectors and mentions[].

ARTIFACT_MENTIONS_MAX :: 32 // the Hub's per-comment limit

// Anchor keys the Hub accepts (content.artifact_anchor_normalize). Anything
// else is refused locally so no stray prose ever leaves unsealed.
@(private = "file")
ANCHOR_SEALED_KEYS :: [?]string{"text_quote", "prefix", "suffix"}
@(private = "file")
ANCHOR_PLAIN_KEYS :: [?]string{"kind", "line_start", "line_end", "bbox", "timestamp_ms", "page_path", "selector", "viewport_width"}

@(private = "file")
run_error :: proc(message: string, code := 1, extra: ..string) -> Artifact_Run_Result {
	return Artifact_Run_Result{out = ctl_error_json(message, ..extra), code = code}
}

@(private = "file")
obj_str :: proc(obj: json.Object, key: string) -> string {
	if s, ok := obj[key].(json.String); ok do return string(s)
	return ""
}

@(private = "file")
obj_int :: proc(obj: json.Object, key: string) -> int {
	#partial switch n in obj[key] {
	case json.Integer: return int(n)
	case json.Float: return int(n)
	}
	return 0
}

@(private = "file")
int_raw :: proc(n: int) -> string { return fmt.tprintf("%d", n) }

// ── Mentions ────────────────────────────────────────────────────────────────

Artifact_Mention_Ref :: struct {
	kind, id: string,
}

@(private = "file")
mention_id_char :: proc(c: byte) -> bool {
	return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_' || c == '-'
}

// artifact_mention_parse reads one --mention token: inst_… (instance),
// agt_… (agent), or an explicit kind:id (instance:, agent:, user:). A leading
// '@' is ignored.
artifact_mention_parse :: proc(raw: string) -> (Artifact_Mention_Ref, string) {
	s := strings.trim_space(raw)
	s = strings.trim_prefix(s, "@")
	kind, id := "", s
	if colon := strings.index_byte(s, ':'); colon >= 0 {
		kind, id = s[:colon], s[colon + 1:]
		if kind != "instance" && kind != "agent" && kind != "user" do return {}, fmt.tprintf("--mention %q: kind must be instance, agent or user", raw)
	} else if strings.has_prefix(s, "inst_") {
		kind = "instance"
	} else if strings.has_prefix(s, "agt_") {
		kind = "agent"
	} else {
		return {}, fmt.tprintf("--mention %q: use an inst_… or agt_… id, or kind:id (user:<user-id>)", raw)
	}
	if id == "" || len(id) > 128 do return {}, fmt.tprintf("--mention %q: id must be 1-128 characters", raw)
	for i in 0 ..< len(id) do if !mention_id_char(id[i]) && id[i] != ':' do return {}, fmt.tprintf("--mention %q: id has an invalid character", raw)
	return Artifact_Mention_Ref{kind = kind, id = id}, ""
}

// artifact_body_mentions extracts @inst_… and @agt_… tokens from a body, the
// way the UI composer does, so `--body 'fixed, @agt_x please re-check'`
// routes without a separate --mention.
artifact_body_mentions :: proc(body: string) -> []Artifact_Mention_Ref {
	out := make([dynamic]Artifact_Mention_Ref, context.temp_allocator)
	for i := 0; i < len(body); i += 1 {
		if body[i] != '@' do continue
		if i > 0 && mention_id_char(body[i - 1]) do continue // an e-mail address, not a mention
		j := i + 1
		for j < len(body) && mention_id_char(body[j]) do j += 1
		token := body[i + 1:j]
		kind := ""
		if strings.has_prefix(token, "inst_") && len(token) > 5 do kind = "instance"
		if strings.has_prefix(token, "agt_") && len(token) > 4 do kind = "agent"
		if kind != "" && len(token) <= 128 do append(&out, Artifact_Mention_Ref{kind = kind, id = token})
		i = j - 1
	}
	return out[:]
}

// artifact_collect_mentions merges --mention values (repeatable, comma
// separated) with @mentions in the body; de-duplicated, order kept.
artifact_collect_mentions :: proc(args: []string, body: string) -> ([]Artifact_Mention_Ref, string) {
	context.allocator = context.temp_allocator // collect_multi_values and the JSON helpers allocate freely
	out := make([dynamic]Artifact_Mention_Ref, context.temp_allocator)
	add :: proc(out: ^[dynamic]Artifact_Mention_Ref, m: Artifact_Mention_Ref) {
		for prev in out do if prev.kind == m.kind && prev.id == m.id do return
		append(out, m)
	}
	for raw in collect_multi_values(args, "--mention", "--mentions") {
		m, err := artifact_mention_parse(raw)
		if err != "" do return nil, err
		add(&out, m)
	}
	for m in artifact_body_mentions(body) do add(&out, m)
	if len(out) > ARTIFACT_MENTIONS_MAX do return nil, fmt.tprintf("a comment may mention at most %d targets", ARTIFACT_MENTIONS_MAX)
	return out[:], ""
}

artifact_mentions_json :: proc(mentions: []Artifact_Mention_Ref) -> string {
	context.allocator = context.temp_allocator
	items := make([dynamic]string, context.temp_allocator)
	for m in mentions do append(&items, json_object(json_kv("kind", m.kind), json_kv("id", m.id)))
	return strings.concatenate({"[", strings.join(items[:], ",", context.temp_allocator), "]"}, context.temp_allocator)
}

// ── Anchors ─────────────────────────────────────────────────────────────────

// artifact_anchor_seal reads an anchor object ({"kind":"text","text_quote":…})
// and returns it as JSON with the quote fields sealed. Unknown keys are refused
// before anything is sent.
artifact_anchor_seal :: proc(raw: string, keyring: ^vault.Vault_Keyring) -> (string, string) {
	context.allocator = context.temp_allocator
	parsed, err := json.parse_string(raw, allocator = context.temp_allocator, parse_integers = true)
	if err != nil do return "", "--anchor-file must hold a JSON object such as {\"kind\":\"text\",\"text_quote\":\"…\"}"
	obj, is_obj := parsed.(json.Object)
	if !is_obj do return "", "--anchor-file must hold a JSON object"
	if inner, has := obj["anchor"].(json.Object); has && len(obj) == 1 do obj = inner // {"anchor":{…}} wrapper
	kind := obj_str(obj, "kind")
	switch kind {
	case "general", "text", "image_bbox", "video_bbox", "html_node":
	case "": return "", "the anchor needs \"kind\": general, text, image_bbox, video_bbox or html_node"
	case: return "", fmt.tprintf("anchor kind %q must be general, text, image_bbox, video_bbox or html_node", kind)
	}
	sealed_keys := ANCHOR_SEALED_KEYS
	plain_keys := ANCHOR_PLAIN_KEYS
	fields := make([dynamic]string, context.temp_allocator)
	keys: for key, value in obj {
		for k in sealed_keys {
			if k != key do continue
			s, is_s := value.(json.String)
			if !is_s do return "", fmt.tprintf("anchor %s must be a string", key)
			text := string(s)
			if !vault.is_armored(text) {
				sealed, ok := ctl_vault_seal(text, keyring, context.temp_allocator)
				if !ok do return "", "vault encryption failed; refusing to send plaintext"
				text = sealed
			}
			append(&fields, json_kv(key, text))
			continue keys
		}
		for k in plain_keys {
			if k != key do continue
			encoded, merr := json.marshal(value, allocator = context.temp_allocator)
			if merr != nil do return "", fmt.tprintf("anchor %s is not valid JSON", key)
			append(&fields, json_kv_raw(key, string(encoded)))
			continue keys
		}
		return "", fmt.tprintf("anchor field %q is not supported (allowed: text_quote, prefix, suffix, line_start, line_end, bbox, timestamp_ms, page_path, selector, viewport_width)", key)
	}
	return json_object_from_slice(fields[:]), ""
}

// artifact_anchor_open reads a thread's anchor object with its quote fields
// decrypted. ok=false when a quote is sealed and cannot be opened.
@(private = "file")
artifact_anchor_open :: proc(anchor: json.Object, kind: string, version: int, keyring: ^vault.Vault_Keyring, key_ok: bool) -> (a: Comment_Anchor, ok: bool) {
	a = Comment_Anchor{kind = kind, version = version, line_start = obj_int(anchor, "line_start"), line_end = obj_int(anchor, "line_end"), page_path = obj_str(anchor, "page_path"), selector = obj_str(anchor, "selector")}
	_, a.has_bbox = anchor["bbox"]
	ok = true
	open :: proc(v: string, keyring: ^vault.Vault_Keyring, key_ok: bool) -> (string, bool) {
		if !vault.is_armored(v) do return v, true
		if !key_ok || keyring == nil do return "", false
		plain, res := ctl_vault_open(v, keyring, context.temp_allocator)
		return plain, res == .Ok
	}
	q_ok, p_ok, s_ok: bool
	a.text_quote, q_ok = open(obj_str(anchor, "text_quote"), keyring, key_ok)
	a.prefix, p_ok = open(obj_str(anchor, "prefix"), keyring, key_ok)
	a.suffix, s_ok = open(obj_str(anchor, "suffix"), keyring, key_ok)
	return a, q_ok && p_ok && s_ok
}

// ── `artifact comments` ─────────────────────────────────────────────────────

@(private = "file")
context_json :: proc(c: Comment_Context, err: string) -> string {
	if err != "" do return json_object(json_kv_raw("ok", "false"), json_kv("note", err))
	fields := make([dynamic]string, context.temp_allocator)
	append(&fields, json_kv_raw("version", int_raw(c.version)), json_kv_raw("anchored", "true" if c.anchored else "false"))
	if c.file != "" do append(&fields, json_kv("file", c.file))
	if c.line_a > 0 do append(&fields, json_kv("lines", fmt.tprintf("%d-%d", c.line_a, c.line_b)))
	if c.match_a > 0 do append(&fields, json_kv("match_lines", fmt.tprintf("%d-%d", c.match_a, c.match_b)))
	if c.heading != "" do append(&fields, json_kv("heading", c.heading))
	if c.matches > 1 do append(&fields, json_kv_raw("matches", int_raw(c.matches)))
	if c.truncated do append(&fields, json_kv_raw("truncated", "true"))
	if c.note != "" do append(&fields, json_kv("note", c.note))
	if c.anchored do append(&fields, json_kv("excerpt", c.excerpt))
	return json_object_from_slice(fields[:])
}

// thread_anchor_json prints the anchor compactly: structure plus DECRYPTED
// quote fields (shown as [Encrypted …] when they cannot be opened).
@(private = "file")
thread_anchor_json :: proc(anchor: json.Object, keyring: ^vault.Vault_Keyring, key_ok: bool) -> string {
	fields := make([dynamic]string, context.temp_allocator)
	sealed_keys := ANCHOR_SEALED_KEYS
	plain_keys := ANCHOR_PLAIN_KEYS
	for k in plain_keys {
		if k == "kind" do continue
		if v, has := anchor[k]; has {
			encoded, merr := json.marshal(v, allocator = context.temp_allocator)
			if merr == nil do append(&fields, json_kv_raw(k, string(encoded)))
		}
	}
	for k in sealed_keys {
		if s, has := anchor[k].(json.String); has do append(&fields, json_kv(k, ctl_decrypt_or_fallback_armored(string(s), keyring, key_ok, context.temp_allocator)))
	}
	return json_object_from_slice(fields[:])
}

@(private = "file")
comment_json :: proc(c: json.Object, keyring: ^vault.Vault_Keyring, key_ok: bool) -> string {
	fields := make([dynamic]string, context.temp_allocator)
	append(&fields, json_kv("comment_id", obj_str(c, "comment_id")))
	author := obj_str(c, "author_kind")
	if id := obj_str(c, "author_instance_id"); id != "" do author = strings.concatenate({author, ":", id}, context.temp_allocator)
	else if id := obj_str(c, "author_id"); id != "" do author = strings.concatenate({author, ":", id}, context.temp_allocator)
	append(&fields, json_kv("author", author))
	if v := obj_int(c, "artifact_version"); v > 0 do append(&fields, json_kv_raw("version", int_raw(v)))
	append(&fields, json_kv("body", ctl_decrypt_or_fallback_armored(obj_str(c, "body"), keyring, key_ok, context.temp_allocator)))
	if m, has := c["mentions"].(json.Array); has && len(m) > 0 {
		encoded, merr := json.marshal(c["mentions"], allocator = context.temp_allocator)
		if merr == nil do append(&fields, json_kv_raw("mentions", string(encoded)))
	}
	append(&fields, json_kv("created_at", obj_str(c, "created_at")))
	return json_object_from_slice(fields[:])
}

// artifact_comments_run: `artifact comments <id> [--open-only] [--status S]
// [--version N] [--with-context] [--context-lines N]`.
//
// --with-context fetches and decrypts ONE version (--version N, else the
// current head) once per call and attaches each thread's anchored excerpt.
// Threads opened on another version are re-anchored by their quote; their
// recorded line numbers are only trusted on the version they were made on.
artifact_comments_run :: proc(endpoint, token: string, tokens, args: []string) -> Artifact_Run_Result {
	context.allocator = context.temp_allocator
	raw_id := pos(tokens, 1)
	if raw_id == "" do raw_id = option_value(args, "--artifact-id", option_value(args, "--artifact", ""))
	if raw_id == "" do return run_error("usage: ham-ctl artifact comments <id> [--open-only] [--version N] [--with-context] [--context-lines 15]", 2)
	id, version, ref_err := artifact_ref_with_version(raw_id, option_value(args, "--version", ""))
	if ref_err != "" do return run_error(ref_err, 2)
	with_context := has_flag(args, "--with-context")
	n := ARTIFACT_CONTEXT_DEFAULT_LINES
	if raw := option_value(args, "--context-lines", ""); raw != "" {
		v, ok := artifact_version_arg(raw)
		if raw == "0" { v, ok = 0, true }
		if !ok || v > ARTIFACT_CONTEXT_MAX_LINES do return run_error(fmt.tprintf("--context-lines must be 0-%d", ARTIFACT_CONTEXT_MAX_LINES), 2)
		n = v
		if !with_context do return run_error("--context-lines needs --with-context", 2)
	}
	status := option_value(args, "--status", "")
	if has_flag(args, "--open-only") {
		if status != "" && status != "open" do return run_error("--open-only conflicts with --status", 2)
		status = "open"
	}
	if status != "" && status != "open" && status != "resolved" do return run_error("--status must be open or resolved", 2)

	fields := make([dynamic]string, context.temp_allocator)
	append(&fields, json_kv("artifact_id", id))
	if status != "" do append(&fields, json_kv("status", status))
	if version > 0 do append(&fields, json_kv_raw("version", int_raw(version)))
	response, ok := ctl_agent_local_call(endpoint, token, "agent.artifact.threads.list", json_object_from_slice(fields[:]))
	if !ok do return run_error("local Bridge endpoint is not reachable")
	if !strings.contains(response, `"ok":true`) do return artifact_hub_failure(response, id, 0)
	root, parsed := jsonx.parse_body(response, context.temp_allocator)
	if !parsed do return run_error("threads response is not valid JSON")
	threads_v, _ := jsonx.find_value(root, "threads")
	threads, _ := threads_v.(json.Array)

	keyring, key_ok := ctl_read_vault_keyring(args, context.temp_allocator)

	// One fetch + decrypt for the whole call, only when some thread needs it.
	fetched: Artifact_Fetched
	fetch_err := ""
	format: Artifact_Format
	if with_context {
		needs := false
		for tv in threads {
			t, _ := tv.(json.Object)
			switch obj_str(t, "anchor_kind") {
			case "text", "html_node": needs = true
			}
		}
		if needs {
			f, fetch_res := artifact_fetch(endpoint, token, id, version, keyring, key_ok)
			if fetch_res.code != 0 {
				fetch_err = fmt.tprintf("context unavailable: %s", jsonx.extract_string(fetch_res.out, "message", fetch_res.out, allocator = context.temp_allocator))
			} else {
				fetched = f
				format = artifact_format(f.kind, f.content_type, f.content)
			}
		}
	}

	out := make([dynamic]string, context.temp_allocator)
	open_count := 0
	for tv in threads {
		t, is_obj := tv.(json.Object)
		if !is_obj do continue
		st := obj_str(t, "status")
		if st == "open" do open_count += 1
		kind := obj_str(t, "anchor_kind")
		tver := obj_int(t, "artifact_version")
		anchor, _ := t["anchor"].(json.Object)
		tf := make([dynamic]string, context.temp_allocator)
		append(&tf, json_kv("thread_id", obj_str(t, "thread_id")), json_kv("status", st), json_kv_raw("version", int_raw(tver)), json_kv("anchor_kind", kind))
		if kind != "general" && len(anchor) > 0 do append(&tf, json_kv_raw("anchor", thread_anchor_json(anchor, keyring, key_ok)))
		if rv := obj_int(t, "resolved_in_version"); rv > 0 do append(&tf, json_kv_raw("resolved_in_version", int_raw(rv)))
		if rb := obj_str(t, "resolved_by"); rb != "" && st == "resolved" do append(&tf, json_kv("resolved_by", rb))
		comments := make([dynamic]string, context.temp_allocator)
		if cs, has := t["comments"].(json.Array); has {
			for cv in cs {
				if c, c_ok := cv.(json.Object); c_ok do append(&comments, comment_json(c, keyring, key_ok))
			}
		}
		append(&tf, json_kv_raw("comments", strings.concatenate({"[", strings.join(comments[:], ",", context.temp_allocator), "]"}, context.temp_allocator)))
		if with_context && (kind == "text" || kind == "html_node") {
			if fetch_err != "" {
				append(&tf, json_kv_raw("context", context_json({}, fetch_err)))
			} else if a, a_ok := artifact_anchor_open(anchor, kind, tver, keyring, key_ok); !a_ok {
				append(&tf, json_kv_raw("context", context_json({}, "anchor quote is sealed and cannot be opened (see `ham-ctl vault status`)")))
			} else if c := artifact_comment_context(format, fetched.content, fetched.version_no, a, n); c.ok {
				append(&tf, json_kv_raw("context", context_json(c, "")))
			}
		}
		append(&out, json_object_from_slice(tf[:]))
	}
	result := make([dynamic]string, context.temp_allocator)
	append(&result, json_kv_raw("ok", "true"), json_kv("artifact_id", id), json_kv_raw("count", int_raw(len(out))), json_kv_raw("open_count", int_raw(open_count)))
	if with_context && fetched.version_no > 0 do append(&result, json_kv_raw("context_version", int_raw(fetched.version_no)))
	if fetched.current_version > 0 do append(&result, json_kv_raw("current_version", int_raw(fetched.current_version)))
	append(&result, json_kv_raw("threads", strings.concatenate({"[", strings.join(out[:], ",", context.temp_allocator), "]"}, context.temp_allocator)))
	return Artifact_Run_Result{out = json_object_from_slice(result[:]), code = 0}
}

// ── `artifact comment` ──────────────────────────────────────────────────────

// artifact_comment_run: `artifact comment <id> (--body '…' | --body-file P)
// [--thread <tid>] [--version N] [--anchor-file <json>] [--mention <id,…>]
// [--resolve | --addressed-in-version N | --reopen]`.
//
//   no --thread            open a thread (general, or anchored by --anchor-file)
//   --thread + body        reply (then resolve when --resolve/--addressed-in-version)
//   --thread, no body      only resolve / reopen
artifact_comment_run :: proc(endpoint, token: string, tokens, args: []string) -> Artifact_Run_Result {
	context.allocator = context.temp_allocator
	usage :: "usage: ham-ctl artifact comment <id> --body '…' [--thread <tid>] [--version N] [--anchor-file <json>] [--mention <id,…>] [--resolve | --addressed-in-version N | --reopen]"
	raw_id := pos(tokens, 1)
	if raw_id == "" do raw_id = option_value(args, "--artifact-id", option_value(args, "--artifact", ""))
	if raw_id == "" do return run_error(usage, 2)
	id, version, ref_err := artifact_ref_with_version(raw_id, option_value(args, "--version", ""))
	if ref_err != "" do return run_error(ref_err, 2)
	thread := option_value(args, "--thread", option_value(args, "--thread-id", ""))

	body := option_value(args, "--body", "")
	if path := option_value(args, "--body-file", ""); path != "" {
		if has_flag(args, "--body") do return run_error("use --body or --body-file, not both", 2)
		data, err := os.read_entire_file(path, context.temp_allocator)
		if err != nil do return run_error(fmt.tprintf("cannot read --body-file %q", path))
		body = string(data)
	}
	has_body := strings.trim_space(body) != ""

	resolve := has_flag(args, "--resolve")
	reopen := has_flag(args, "--reopen")
	addressed := 0
	if raw := option_value(args, "--addressed-in-version", ""); raw != "" {
		n, ok := artifact_version_arg(raw)
		if !ok do return run_error("--addressed-in-version must be a positive version number", 2)
		addressed = n
		resolve = true
	}
	if reopen && resolve do return run_error("--reopen conflicts with --resolve/--addressed-in-version", 2)
	status_change := resolve || reopen
	if thread == "" && status_change do return run_error("--resolve, --addressed-in-version and --reopen need --thread <tid>", 2)
	if thread != "" && has_flag(args, "--anchor-file") do return run_error("--anchor-file only applies to a new thread (drop --thread)", 2)
	if !has_body && !status_change do return run_error("--body '<comment>' is required", 2)
	if !has_body && has_flag(args, "--mention") do return run_error("--mention needs a --body to attach to", 2)

	mentions, m_err := artifact_collect_mentions(args, body)
	if m_err != "" do return run_error(m_err, 2)

	keyring, key_ok := ctl_read_vault_keyring(args, context.temp_allocator)
	if has_body && !key_ok do return run_error("vault keyring unavailable; refusing to send plaintext (approve or unseal the bridge and retry)")

	anchor_json := ""
	if path := option_value(args, "--anchor-file", ""); path != "" {
		data, err := os.read_entire_file(path, context.temp_allocator)
		if err != nil do return run_error(fmt.tprintf("cannot read --anchor-file %q", path))
		sealed_anchor, a_err := artifact_anchor_seal(string(data), keyring)
		if a_err != "" do return run_error(a_err, 2)
		anchor_json = sealed_anchor
	}

	thread_id := thread
	comment_id := ""
	deliveries := "[]"
	wakes := 0
	if has_body {
		sealed_body, s_ok := ctl_vault_seal(body, keyring, context.temp_allocator)
		if !s_ok do return run_error("vault encryption failed; refusing to send plaintext")
		fields := make([dynamic]string, context.temp_allocator)
		append(&fields, json_kv("artifact_id", id), json_kv("body", sealed_body), json_kv_raw("mentions", artifact_mentions_json(mentions)))
		if version > 0 do append(&fields, json_kv_raw("artifact_version", int_raw(version)))
		method := "agent.artifact.threads.create"
		if thread != "" {
			method = "agent.artifact.threads.reply"
			append(&fields, json_kv("thread_id", thread))
		} else if anchor_json != "" {
			append(&fields, json_kv_raw("anchor", anchor_json))
		}
		response, ok := ctl_agent_local_call(endpoint, token, method, json_object_from_slice(fields[:]))
		if !ok do return run_error("local Bridge endpoint is not reachable")
		if !strings.contains(response, `"ok":true`) do return artifact_hub_failure(response, id, 0)
		root, _ := jsonx.parse_body(response, context.temp_allocator)
		if thread_id == "" {
			if tv, has := jsonx.find_value(root, "thread"); has {
				if t, is_obj := tv.(json.Object); is_obj do thread_id = obj_str(t, "thread_id")
			}
		}
		if ids, has := jsonx.find_value(root, "comment_ids"); has {
			if arr, is_arr := ids.(json.Array); is_arr && len(arr) > 0 {
				if s, is_s := arr[len(arr) - 1].(json.String); is_s do comment_id = string(s)
			}
		}
		if d, has := jsonx.find_value(root, "deliveries"); has {
			if encoded, merr := json.marshal(d, allocator = context.temp_allocator); merr == nil do deliveries = string(encoded)
		}
		if w, has := jsonx.find_value(root, "wakes"); has {
			if n, is_n := w.(json.Integer); is_n do wakes = int(n)
		}
	}

	status := ""
	if status_change {
		fields := make([dynamic]string, context.temp_allocator)
		append(&fields, json_kv("artifact_id", id), json_kv("thread_id", thread))
		if addressed > 0 do append(&fields, json_kv_raw("resolved_in_version", int_raw(addressed)))
		if reopen do append(&fields, json_kv_raw("reopen", "true"))
		response, ok := ctl_agent_local_call(endpoint, token, "agent.artifact.threads.resolve", json_object_from_slice(fields[:]))
		if !ok do return run_error("local Bridge endpoint is not reachable")
		if !strings.contains(response, `"ok":true`) {
			// The reply (if any) is already stored: say so, so a retry does not duplicate it.
			if comment_id != "" do return run_error(fmt.tprintf("reply %s was posted but the status change failed: %s", comment_id, strings.trim_space(response)), 1, json_kv("thread_id", thread), json_kv("comment_id", comment_id))
			return artifact_hub_failure(response, id, 0)
		}
		root, _ := jsonx.parse_body(response, context.temp_allocator)
		if tv, has := jsonx.find_value(root, "thread"); has {
			if t, is_obj := tv.(json.Object); is_obj do status = obj_str(t, "status")
		}
		if status == "" do status = "open" if reopen else "resolved"
	}

	out := make([dynamic]string, context.temp_allocator)
	append(&out, json_kv_raw("ok", "true"), json_kv("artifact_id", id), json_kv("thread_id", thread_id))
	if comment_id != "" do append(&out, json_kv("comment_id", comment_id))
	if status != "" do append(&out, json_kv("status", status))
	if addressed > 0 do append(&out, json_kv_raw("resolved_in_version", int_raw(addressed)))
	if len(mentions) > 0 do append(&out, json_kv_raw("mentions", artifact_mentions_json(mentions)), json_kv_raw("deliveries", deliveries), json_kv_raw("wakes", int_raw(wakes)))
	return Artifact_Run_Result{out = json_object_from_slice(out[:]), code = 0}
}

// ── `artifact mentions` ─────────────────────────────────────────────────────

// artifact_mentions_run: `artifact mentions [--status open|resolved|any]
// [--since <ts>] [--limit N] [--cursor C] [--with-comments]` (REQ-AML-4).
// Lists the threads on any of the owner's artifacts that mention this
// instance (or its agent on artifacts of its chain/project), newest mention
// first. Each row carries the resolve/reopen command (REQ-AML-5 reuses the
// per-thread status change); --with-comments opens the sealed comments here.
artifact_mentions_run :: proc(endpoint, token: string, tokens, args: []string) -> Artifact_Run_Result {
	context.allocator = context.temp_allocator
	usage :: "usage: ham-ctl artifact mentions [--status open|resolved|any] [--since <ts>] [--limit N] [--cursor C] [--with-comments]"
	if has_flag(args, "--help") do return run_error(usage, 2)
	status := option_value(args, "--status", "open")
	if has_flag(args, "--open-only") {
		if status != "open" do return run_error("--open-only conflicts with --status", 2)
	}
	if status != "open" && status != "resolved" && status != "any" do return run_error("--status must be open, resolved or any", 2)
	with_comments := has_flag(args, "--with-comments")
	fields := make([dynamic]string, context.temp_allocator)
	append(&fields, json_kv("status", status))
	if v := option_value(args, "--since", ""); v != "" do append(&fields, json_kv("since", v))
	if v := option_value(args, "--cursor", ""); v != "" do append(&fields, json_kv("cursor", v))
	if raw := option_value(args, "--limit", ""); raw != "" {
		n, ok := artifact_version_arg(raw)
		if !ok || n > 200 do return run_error("--limit must be 1-200", 2)
		append(&fields, json_kv_raw("limit", int_raw(n)))
	}
	if with_comments do append(&fields, json_kv_raw("include_comments", "true"))
	response, ok := ctl_agent_local_call(endpoint, token, "agent.artifact.threads.mentions", json_object_from_slice(fields[:]))
	if !ok do return run_error("local Bridge endpoint is not reachable")
	if !strings.contains(response, `"ok":true`) do return artifact_hub_failure(response, "", 0)
	root, parsed := jsonx.parse_body(response, context.temp_allocator)
	if !parsed do return run_error("mentions response is not valid JSON")
	rows_v, _ := jsonx.find_value(root, "threads")
	rows, _ := rows_v.(json.Array)
	next_cursor := ""
	if nc, has := jsonx.find_value(root, "next_cursor"); has {
		if s, is_str := nc.(json.String); is_str do next_cursor = string(s)
	}

	keyring: ^vault.Vault_Keyring
	key_ok := false
	if with_comments do keyring, key_ok = ctl_read_vault_keyring(args, context.temp_allocator)

	out := make([dynamic]string, context.temp_allocator)
	open_count := 0
	for rv in rows {
		row, is_obj := rv.(json.Object)
		if !is_obj do continue
		t, _ := row["thread"].(json.Object)
		art := obj_str(t, "artifact_id")
		tid := obj_str(t, "thread_id")
		st := obj_str(t, "status")
		if st == "open" do open_count += 1
		kind := obj_str(t, "anchor_kind")
		tf := make([dynamic]string, context.temp_allocator)
		append(&tf, json_kv("artifact_id", art), json_kv("thread_id", tid), json_kv("status", st),
			json_kv_raw("version", int_raw(obj_int(t, "artifact_version"))), json_kv("anchor_kind", kind),
			json_kv("mentioned_as", obj_str(row, "mentioned_as")), json_kv("last_mentioned_at", obj_str(row, "last_mentioned_at")),
			json_kv_raw("comment_count", int_raw(obj_int(t, "comment_count"))))
		if ids, has := row["mentioning_comment_ids"].(json.Array); has {
			encoded, merr := json.marshal(row["mentioning_comment_ids"], allocator = context.temp_allocator)
			if merr == nil && len(ids) > 0 do append(&tf, json_kv_raw("mentioning_comment_ids", string(encoded)))
		}
		if rv := obj_int(t, "resolved_in_version"); rv > 0 do append(&tf, json_kv_raw("resolved_in_version", int_raw(rv)))
		if with_comments {
			anchor, _ := t["anchor"].(json.Object)
			if kind != "general" && len(anchor) > 0 do append(&tf, json_kv_raw("anchor", thread_anchor_json(anchor, keyring, key_ok)))
			comments := make([dynamic]string, context.temp_allocator)
			if cs, has := t["comments"].(json.Array); has {
				for cv in cs {
					if c, c_ok := cv.(json.Object); c_ok do append(&comments, comment_json(c, keyring, key_ok))
				}
			}
			append(&tf, json_kv_raw("comments", strings.concatenate({"[", strings.join(comments[:], ",", context.temp_allocator), "]"}, context.temp_allocator)))
		}
		append(&tf, json_kv("read", fmt.tprintf("ham-ctl artifact comments %s --open-only --with-context", art)))
		if st == "open" {
			append(&tf, json_kv("resolve", fmt.tprintf("ham-ctl artifact comment %s --thread %s --resolve", art, tid)))
		} else {
			append(&tf, json_kv("reopen", fmt.tprintf("ham-ctl artifact comment %s --thread %s --reopen", art, tid)))
		}
		append(&out, json_object_from_slice(tf[:]))
	}
	result := make([dynamic]string, context.temp_allocator)
	append(&result, json_kv_raw("ok", "true"), json_kv("status", status), json_kv_raw("count", int_raw(len(out))), json_kv_raw("open_count", int_raw(open_count)))
	if next_cursor != "" do append(&result, json_kv("next_cursor", next_cursor))
	append(&result, json_kv_raw("threads", strings.concatenate({"[", strings.join(out[:], ",", context.temp_allocator), "]"}, context.temp_allocator)))
	return Artifact_Run_Result{out = json_object_from_slice(result[:]), code = 0}
}
