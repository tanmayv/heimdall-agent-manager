package topicvault

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import contracts "odin_test:contracts"
import vault "odin_test:lib/vault"

// These are the CLI's file and local RPC boundaries. The Bridge round-trip
// test uses the same reader and encoder without launching a live agent.
batch_read_file :: proc(file, reason: string) -> (contracts.Topic_Batch_Input, bool) {
	data, err := os.read_entire_file(file, context.temp_allocator)
	input := contracts.Topic_Batch_Input{reason=reason}
	if err != nil || !batch_entries_decode(string(data), &input.entries) do return {}, false
	return input, true
}

batch_rpc_payload :: proc(input: contracts.Topic_Batch_Input) -> (string, bool) {
	raw, err := json.marshal(input, allocator=context.temp_allocator)
	return string(raw), err == nil && len(raw) <= contracts.TOPIC_BATCH_BODY_LIMIT
}

// Decode the CLI file and the local RPC through the same strict entry schema.
// Unrecognized edit fields must not silently turn a replacement into metadata.
batch_entries_decode :: proc(raw: string, out: ^[]contracts.Topic_Batch_Entry) -> bool {
	root, valid := contracts.topic_batch_parse_document(raw)
	if !valid || !batch_entries_shape_valid(root) do return false
	if json.unmarshal_string(raw, out, allocator=context.temp_allocator) != nil do return false
	batch_normalize_empty_sections(root.(json.Array), out^)
	return true
}

batch_input_decode :: proc(raw: string, out: ^contracts.Topic_Batch_Input) -> bool {
	root, valid := contracts.topic_batch_parse_document(raw)
	obj, object := root.(json.Object)
	if !valid || !object || !batch_entries_shape_valid(obj["entries"]) do return false
	for name, value in obj {
		switch name {
		case "entries":
		case "reason":
			if _, ok := value.(json.String); !ok do return false
		case: return false
		}
	}
	if json.unmarshal_string(raw, out, allocator=context.temp_allocator) != nil do return false
	batch_normalize_empty_sections(obj["entries"].(json.Array), out.entries)
	return true
}

@(private="file")
batch_entries_shape_valid :: proc(root: json.Value) -> bool {
	entries, array := root.(json.Array)
	if !array || len(entries) == 0 || len(entries) > contracts.TOPIC_BATCH_LIMIT do return false
	for entry in entries {
		fields, object := entry.(json.Object)
		if !object do return false
		if _, has_sections := fields["sections"].(json.Array); has_sections {
			action, _ := fields["action"].(json.String)
			clear, _ := fields["clear_sections"].(json.Boolean)
			content, _ := fields["content"].(json.String)
			if action == "metadata" || bool(clear) || content != "" do return false
		}
		for name, value in fields {
			switch name {
			case "action", "topic_id", "scope", "project_id", "role", "key", "title", "content":
				if _, ok := value.(json.String); !ok do return false
			case "expected_revision":
				if _, ok := value.(json.Integer); !ok do return false
			case "pinned", "verify", "clear_sections":
				if _, ok := value.(json.Boolean); !ok do return false
			case "sections":
				if _, ok := value.(json.Array); !ok do return false
			case: return false
			}
		}
	}
	return true
}

@(private="file")
batch_normalize_empty_sections :: proc(roots: json.Array, entries: []contracts.Topic_Batch_Entry) {
	for root, i in roots {
		if sections, present := root.(json.Object)["sections"].(json.Array); present && len(sections) == 0 {
			// Typed unmarshal alone can collapse an empty array and an omitted
			// slice. Preserve the explicit empty replacement across the RPC.
			if entries[i].action == "replace" {
				entries[i].sections = nil
				entries[i].clear_sections = true
			}
		}
	}
}

Batch_Load_Topic :: proc(ctx: rawptr, topic_id: string) -> (contracts.Topic_Sealed, string)
Batch_Load_Project :: proc(ctx: rawptr) -> (string, string)

batch_write :: proc(input: contracts.Topic_Batch_Input, stamp: string, kr: ^vault.Vault_Keyring, ctx: rawptr, load: Batch_Load_Topic, project: Batch_Load_Project = nil) -> (contracts.Topic_Batch_Write, string) {
	if len(input.entries) == 0 || len(input.entries) > contracts.TOPIC_BATCH_LIMIT do return {}, "A topic batch needs 1–64 entries"
	out := contracts.Topic_Batch_Write{writes=make([]contracts.Topic_Write, len(input.entries), context.temp_allocator)}
	if input.reason != "" {
		if len(input.reason) > contracts.TOPIC_REASON_LIMIT do return {}, "Knowledge topic batch reason is too long"
		sealed, ok := vault.seal_string(input.reason, kr, context.temp_allocator)
		if !ok do return {}, "Could not seal knowledge topic batch reason"
		if len(sealed) > contracts.TOPIC_REASON_LIMIT do return {}, "Knowledge topic batch reason is too long"
		out.sealed_reason = sealed
	}
	default_project := ""
	for entry, i in input.entries {
		if entry.action == "create" && entry.scope == "project" && entry.project_id == "" && default_project == "" && project != nil {
			resolved, err := project(ctx)
			if err != "" do return {}, err
			default_project = resolved
		}
		w, err := batch_entry_write(entry, stamp, default_project, kr, ctx, load)
		if err != "" {
			if contracts.topic_id_valid(entry.topic_id) do return {}, fmt.tprintf("Topic batch entry %d (%s): %s", i+1, entry.topic_id, err)
			return {}, fmt.tprintf("Topic batch entry %d: %s", i+1, err)
		}
		out.writes[i] = w
	}
	return out, ""
}

@(private="file")
batch_entry_write :: proc(entry: contracts.Topic_Batch_Entry, stamp, default_project: string, kr: ^vault.Vault_Keyring, ctx: rawptr, load: Batch_Load_Topic) -> (contracts.Topic_Write, string) {
	w := contracts.Topic_Write{action=entry.action}
	h: contracts.Topic_Header
	sections := entry.sections
	if (entry.content != "" && sections != nil) || (entry.clear_sections && (entry.content != "" || sections != nil)) {
		return {}, "choose only one of content, sections, and clear_sections"
	}
	if entry.title != "" && strings.trim_space(entry.title) == "" do return {}, "topic title cannot be blank"
	if entry.content != "" {
		sections = make([]contracts.Topic_Section, 1, context.temp_allocator)
		claims := make([]contracts.Topic_Claim, 1, context.temp_allocator)
		claims[0].text = entry.content
		sections[0] = {title="Answer", claims=claims}
	}
	switch entry.action {
	case "create":
		if entry.topic_id != "" || entry.expected_revision != 0 || entry.clear_sections ||
		   !contracts.topic_key_valid(entry.key) || entry.title == "" ||
		   (entry.scope != "global" && entry.scope != "project") ||
		   (entry.scope == "global" && entry.project_id != "") ||
		   (entry.scope == "project" && entry.key == "about-the-user") {
			return {}, "creation requires a slug key, title, and global or project scope"
		}
		w.project_id = entry.project_id
		if entry.scope == "project" && w.project_id == "" {
			w.project_id = default_project
			if w.project_id == "" do return {}, "project creation requires a project ID"
		}
		w.template_id = entry.role
		tag, tag_ok := key_tag(entry.key, w.project_id, w.template_id, kr)
		sealed_key, key_ok := vault.seal_string(entry.key, kr, context.temp_allocator)
		if !tag_ok || !key_ok do return {}, "could not derive and seal the topic key"
		w.key_tag, w.sealed_key = tag, sealed_key
		h.title, h.pinned = entry.title, entry.pinned
	case "replace", "metadata":
		if !contracts.topic_id_valid(entry.topic_id) || entry.expected_revision <= 0 || entry.key != "" ||
		   entry.scope != "" || entry.project_id != "" || entry.role != "" || entry.pinned {
			return {}, "edits require a topic ID and positive expected_revision and cannot change its scope or pin"
		}
		has_replacement := entry.clear_sections || entry.content != "" || sections != nil
		if (entry.action == "replace") != has_replacement do return {}, "replace requires content, sections, or clear_sections; metadata cannot replace sections"
		if entry.action == "metadata" && entry.title == "" && !entry.verify do return {}, "metadata requires title or verify"
		row, failure := load(ctx, entry.topic_id)
		if failure != "" do return {}, failure
		if row.topic_id != entry.topic_id do return {}, "invalid topic from Hub"
		// Only open the header/freshness. Unchanged answer sections never need
		// to be opened or re-sealed to write metadata.
		row_header := row
		row_header.sections = nil
		view, opened := open(row_header, kr)
		if !opened do return {}, "could not open the knowledge topic"
		w.topic_id, w.expected_revision = entry.topic_id, entry.expected_revision
		h = view.header
		if entry.title != "" do h.title = entry.title
	case:
		return {}, "action must be create, replace, or metadata"
	}
	if stamp > h.last_updated do h.last_updated = stamp
	if entry.verify do h.last_verified = stamp
	header, ok := seal_header(h, kr)
	if !ok || len(header) > contracts.TOPIC_HEADER_LIMIT do return {}, "could not seal the topic header within its size limit"
	w.header = header
	if len(sections) > contracts.TOPIC_SECTIONS_LIMIT do return {}, "too many topic sections"
	if claims_duplicate(sections) do return {}, "two claims say the same thing; merge them into one claim with all of their sources"
	w.sections = make([]string, len(sections), context.temp_allocator)
	total := 0
	for original, i in sections {
		if !section_valid(original) do return {}, "each section needs a title and claims with valid sources"
		section := original
		section.last_updated = stamp
		sealed, sealed_ok := seal(section, kr)
		total += len(sealed)
		if !sealed_ok || len(sealed) > contracts.TOPIC_SECTION_LIMIT || total > contracts.TOPIC_CONTENT_LIMIT {
			return {}, "could not seal topic sections within the content limit"
		}
		w.sections[i] = sealed
	}
	return w, ""
}

batch_error_message :: proc(body: string) -> string {
	wire: struct {error: struct {details: contracts.Topic_Batch_Error_Details}}
	if json.unmarshal_string(body, &wire, allocator=context.temp_allocator) != nil ||
	   wire.error.details.kind != "knowledge_topic_batch" ||
	   len(wire.error.details.topics) == 0 || len(wire.error.details.topics) > contracts.TOPIC_BATCH_LIMIT {
		return ""
	}
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, "No knowledge topic changes were applied.")
	for item in wire.error.details.topics {
		if item.index < 0 || item.index >= contracts.TOPIC_BATCH_LIMIT do continue
		fmt.sbprintf(&b, " Entry %d", item.index+1)
		if contracts.topic_id_valid(item.topic_id) do fmt.sbprintf(&b, " (%s)", item.topic_id)
		if item.current_revision > 0 {
			fmt.sbprintf(&b, " is archived or changed (expected revision %d, current %d).", item.expected_revision, item.current_revision)
		} else if item.code == "conflict" {
			strings.write_string(&b, " conflicts with an existing topic.")
		} else {
			code, _ := contracts.error_code_parse(item.code)
			fmt.sbprintf(&b, " was refused (%s).", contracts.error_code_string(code))
		}
	}
	return strings.to_string(b)
}
