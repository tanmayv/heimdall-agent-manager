package main

import "core:encoding/json"
import "core:fmt"
import vm "core:mem/virtual"
import "core:strings"
import contracts "odin_test:contracts"
import vault "odin_test:lib/vault"

// Bridge_Rendered_Skill is one Hub skill entry after rendering. kind, ref and
// revision identify it for the delivered skill table (plan §4.1, §5.4) and are
// set whenever they are known, also for a skipped skill. On success name and
// content (and the extra files of a catalog skill) are set; otherwise reason
// says why the skill was skipped. Every string is owned: free with
// bridge_bootstrap_rendered_skill_destroy.
Bridge_Rendered_Skill :: struct {
	name:     string,
	content:  string,
	files:    [dynamic]contracts.Skill_File, // catalog extra files, paths relative to the skill dir
	kind:     contracts.Skill_Kind,
	ref:      string, // memory_id (memory), skill_id (catalog)
	revision: i64,    // catalog revision; 0 for memory skills
	reason:   contracts.Skill_Delivery_Reason,
}

// Decrypted text is zeroed before it is released.
bridge_bootstrap_rendered_skill_destroy :: proc(r: ^Bridge_Rendered_Skill) {
	delete(r.name)
	recall_feed_destroy_plain(r.content)
	for f in r.files {
		delete(f.path)
		recall_feed_destroy_plain(f.content)
	}
	delete(r.files)
	delete(r.ref)
	r^ = {}
}

// Every structured Hub skill payload: Dynamic_Skill_Blob (memory) and
// Catalog_Skill_Blob (catalog), told apart by format.
@(private = "file")
Hub_Skill_Payload :: struct {
	format:      string `json:"format"`,
	memory_id:   string `json:"memory_id"`,
	skill_id:    string `json:"skill_id"`,
	revision:    i64    `json:"revision"`,
	name:        string `json:"name"`,
	title:       string `json:"title"`,
	description: string `json:"description"`,
	body:        string `json:"body"`,
	files:       string `json:"files"`,
}

// Compatibility form of bridge_bootstrap_render_hub_skill for a skill with no
// extra files. Input is borrowed; returned name/content are owned.
bridge_bootstrap_render_skill :: proc(name, payload: string) -> (string, string, bool) {
	r, ok := bridge_bootstrap_render_hub_skill(name, payload)
	if !ok {
		bridge_bootstrap_rendered_skill_destroy(&r)
		return "", "", false
	}
	out_name, out_content := r.name, r.content
	r.name, r.content = "", ""
	bridge_bootstrap_rendered_skill_destroy(&r)
	return out_name, out_content, true
}

// Single boundary for cached manifests and legacy/fallback responses. Never
// substitute plaintext into serialized JSON or YAML: decrypt the fields first.
// Input is borrowed. With identity_only, only kind/ref/revision are filled
// (nothing is decrypted) and the result is a skip with reason Limit: the caller
// has already delivered the per-agent maximum.
bridge_bootstrap_render_hub_skill :: proc(name, payload: string, identity_only := false) -> (r: Bridge_Rendered_Skill, ok: bool) {
	r.kind = .Memory
	if strings.has_prefix(strings.trim_space(payload), "{") {
		// The payload (sealed, up to 2 MiB for a catalog revision) is parsed into
		// a per-skill arena so a long skills[] loop never grows a shared allocator.
		arena: vm.Arena
		if vm.arena_init_growing(&arena) != nil {
			r.reason = .Invalid
			return
		}
		defer vm.arena_destroy(&arena)
		blob: Hub_Skill_Payload
		if json.unmarshal_string(payload, &blob, allocator = vm.arena_allocator(&arena)) != nil ||
		   (blob.format != contracts.DYNAMIC_SKILL_FORMAT && blob.format != contracts.CATALOG_SKILL_FORMAT) {
			fmt.eprintln("bridge bootstrap skill:", bridge_pty_notice_text(name, PTY_NOTICE_NAME_MAX, context.temp_allocator), "invalid dynamic skill payload")
			r.ref = bridge_bootstrap_skill_plain_ref(name)
			r.reason = .Invalid
			return
		}
		if blob.format == contracts.CATALOG_SKILL_FORMAT {
			r.kind = .Catalog
			r.ref = bridge_bootstrap_skill_plain_ref(blob.skill_id if blob.skill_id != "" else name)
			r.revision = blob.revision
			if identity_only { r.reason = .Limit; return }
			ok = bridge_bootstrap_render_catalog_skill(&blob, &r)
			return
		}
		r.ref = bridge_bootstrap_skill_plain_ref(blob.memory_id if blob.memory_id != "" else name)
		if identity_only { r.reason = .Limit; return }
		ok = bridge_bootstrap_render_memory_skill(&blob, &r)
		return
	}
	// A legacy name may itself be sealed: until it is decrypted, never echo it.
	r.ref = bridge_bootstrap_skill_plain_ref(name)
	if identity_only { r.reason = .Limit; return }
	// Literal Markdown comes from pre-structural Hubs. Built-in skills never reach
	// here (the bridge writes its compiled copies, F11); anything else is user
	// content that was not sealed, so with a vault it is refused.
	if bridge_vault_configured() {
		fmt.eprintln("bridge bootstrap skill:", bridge_pty_notice_text(name, PTY_NOTICE_NAME_MAX, context.temp_allocator), "refused: literal Markdown skill is not vault-sealed")
		r.reason = .Not_Sealed
		return
	}
	plain_name, name_ok := bridge_bootstrap_skill_legacy(name)
	content, content_ok := bridge_bootstrap_skill_legacy(payload)
	if !name_ok || !content_ok {
		fmt.eprintln("bridge bootstrap skill:", name, "vault locked or decryption failed; skill cannot be materialized")
		delete(plain_name); delete(content)
		r.reason = .Vault_Locked
		return
	}
	normalized := strings.clone(strings.trim_left_space(content))
	delete(content)
	bridge_bootstrap_skill_explicit_diagnostic(name, normalized)
	delete(r.ref)
	r.ref = strings.clone(plain_name)
	r.name, r.content = plain_name, normalized
	return r, true
}

// The skill table must not carry ciphertext: a manifest name holding a vault
// token is recorded as "" until it is decrypted.
bridge_bootstrap_skill_plain_ref :: proc(name: string) -> string {
	return "" if bridge_has_vault_token(name) else strings.clone(name)
}

@(private = "file")
bridge_bootstrap_render_memory_skill :: proc(blob: ^Hub_Skill_Payload, r: ^Bridge_Rendered_Skill) -> bool {
	if !bridge_bootstrap_skill_slug_valid(blob.name) || blob.memory_id == "" {
		fmt.eprintln("bridge bootstrap skill:", blob.memory_id, "invalid memory skill identity")
		r.reason = .Invalid
		return false
	}
	// F6: a memory skill is user content, sealed by its author. With a vault,
	// any unsealed field means it did not come from the account: skip it.
	if bridge_vault_configured() && !(bridge_bootstrap_memory_field_sealed(blob.title) &&
	   bridge_bootstrap_memory_field_sealed(blob.description) && bridge_bootstrap_memory_field_sealed(blob.body)) {
		fmt.eprintln("bridge bootstrap skill:", blob.memory_id, "refused: memory skill is not vault-sealed")
		r.reason = .Not_Sealed
		return false
	}
	title, title_ok := bridge_bootstrap_skill_field(blob.title)
	description, description_ok := bridge_bootstrap_skill_field(blob.description)
	body, body_ok := bridge_bootstrap_skill_field(blob.body, unescape_plain = true)
	defer recall_feed_destroy_plain(title)
	defer recall_feed_destroy_plain(description)
	defer recall_feed_destroy_plain(body)
	if !title_ok || !description_ok || !body_ok {
		fmt.eprintln("bridge bootstrap skill:", blob.memory_id, "vault locked or decryption failed; skill cannot be materialized")
		r.reason = .Vault_Locked
		return false
	}
	// Providers require the opening delimiter at byte zero. Preserve the rest.
	if strings.has_prefix(strings.trim_space(body), "---") {
		bridge_bootstrap_skill_explicit_diagnostic(blob.memory_id, body)
		r.name, r.content = strings.clone(blob.name), strings.clone(strings.trim_left_space(body))
		return true
	}
	content, valid := bridge_bootstrap_skill_generate(blob.name, title, description, body)
	if !valid {
		fmt.eprintln("bridge bootstrap skill:", blob.memory_id, "generated frontmatter validation failed")
		r.reason = .Invalid
		return false
	}
	r.name, r.content = strings.clone(blob.name), content
	return true
}

// Catalog skills (plan §4.1): the slug is plaintext; title, description, body
// and files are sealed by the owner. Frontmatter is always generated: a catalog
// body never carries its own.
@(private = "file")
bridge_bootstrap_render_catalog_skill :: proc(blob: ^Hub_Skill_Payload, r: ^Bridge_Rendered_Skill) -> bool {
	identity := r.ref
	if !contracts.skill_slug_valid(blob.name) || blob.skill_id == "" || blob.revision < 1 {
		fmt.eprintln("bridge bootstrap skill:", bridge_pty_notice_text(identity, PTY_NOTICE_NAME_MAX, context.temp_allocator), "invalid catalog skill identity")
		r.reason = .Invalid
		return false
	}
	// Reserved names: built-in slugs (F11) and the memory-skill prefix.
	if _, builtin := contracts.agent_scaffold_skill(blob.name); builtin || strings.has_prefix(blob.name, "mem-") {
		fmt.eprintln("bridge bootstrap skill:", identity, "refused: catalog skill uses a reserved name", blob.name)
		r.reason = .Invalid
		return false
	}
	if len(blob.title) + len(blob.description) + len(blob.body) + len(blob.files) > contracts.SKILL_SEALED_REVISION_MAX_BYTES {
		fmt.eprintln("bridge bootstrap skill:", identity, "refused: catalog skill exceeds the sealed size limit")
		r.reason = .Limit
		return false
	}
	if bridge_vault_configured() && !(bridge_bootstrap_memory_field_sealed(blob.title) &&
	   bridge_bootstrap_memory_field_sealed(blob.description) && bridge_bootstrap_memory_field_sealed(blob.body) &&
	   bridge_bootstrap_memory_field_sealed(blob.files)) {
		fmt.eprintln("bridge bootstrap skill:", identity, "refused: catalog skill is not vault-sealed")
		r.reason = .Not_Sealed
		return false
	}
	kr, key_ok := bridge_read_vault_keyring()
	defer vault.keyring_wipe(&kr)
	krp := &kr if key_ok else nil
	title, title_ok := bridge_vault_decrypt_field(blob.title, krp)
	description, description_ok := bridge_vault_decrypt_field(blob.description, krp)
	body, body_ok := bridge_vault_decrypt_field(blob.body, krp)
	files_json, files_ok := bridge_vault_decrypt_field(blob.files, krp)
	defer recall_feed_destroy_plain(title)
	defer recall_feed_destroy_plain(description)
	defer recall_feed_destroy_plain(body)
	defer recall_feed_destroy_plain(files_json)
	if !title_ok || !description_ok || !body_ok || !files_ok {
		fmt.eprintln("bridge bootstrap skill:", identity, "vault locked or decryption failed; skill cannot be materialized")
		r.reason = .Vault_Locked
		return false
	}
	if len(body) > contracts.SKILL_BODY_MAX_BYTES {
		fmt.eprintln("bridge bootstrap skill:", identity, "refused: catalog skill body exceeds", contracts.SKILL_BODY_MAX_BYTES, "bytes")
		r.reason = .Limit
		return false
	}
	if reason := bridge_bootstrap_catalog_skill_files(files_json, &r.files); reason != .None {
		fmt.eprintln("bridge bootstrap skill:", identity, "refused: catalog skill files are", "over the limit" if reason == .Limit else "invalid")
		r.reason = reason
		return false
	}
	content, valid := bridge_bootstrap_skill_generate(blob.name, title, description, body)
	if !valid {
		fmt.eprintln("bridge bootstrap skill:", identity, "generated frontmatter validation failed")
		r.reason = .Invalid
		return false
	}
	r.name, r.content = strings.clone(blob.name), content
	return true
}

// bridge_bootstrap_catalog_skill_files parses the decrypted files JSON
// ([]Skill_File) into out (owned) and enforces the §2.5 limits and path rules.
// Any bad entry refuses the whole skill; out is left empty then.
bridge_bootstrap_catalog_skill_files :: proc(files_json: string, out: ^[dynamic]contracts.Skill_File) -> contracts.Skill_Delivery_Reason {
	if strings.trim_space(files_json) == "" do return .None
	arena: vm.Arena
	if vm.arena_init_growing(&arena) != nil do return .Invalid
	defer vm.arena_destroy(&arena)
	parsed: []contracts.Skill_File
	if json.unmarshal_string(files_json, &parsed, allocator = vm.arena_allocator(&arena)) != nil do return .Invalid
	if len(parsed) > contracts.SKILL_FILES_MAX do return .Limit
	total := 0
	for f, i in parsed {
		total += len(f.content)
		if !bridge_bootstrap_skill_extra_path_valid(f.path) do return .Invalid
		// Case-insensitive file systems would merge these into one file, and a
		// path that is also another's directory ("a" and "a/b") cannot be written:
		// either would fail the whole launch at write time instead of this skill.
		for prev in parsed[:i] do if bridge_bootstrap_skill_paths_conflict(prev.path, f.path) do return .Invalid
	}
	if total > contracts.SKILL_FILES_MAX_BYTES do return .Limit
	for f in parsed do append(out, contracts.Skill_File{path = strings.clone(f.path), content = strings.clone(f.content)})
	return .None
}

SKILL_EXTRA_PATH_MAX :: 255

// An extra file lives under <skill_dir>/<slug>/: a plain relative path that
// cannot leave that directory or replace the generated SKILL.md.
bridge_bootstrap_skill_extra_path_valid :: proc(path: string) -> bool {
	if len(path) > SKILL_EXTRA_PATH_MAX || !bridge_bootstrap_relative_path_safe(path) do return false
	for ch in path do if ch < 0x20 || ch == 0x7f || ch == '\\' do return false
	// Neither SKILL.md itself nor a file beneath a SKILL.md directory.
	first := path
	if slash := strings.index_byte(path, '/'); slash >= 0 do first = path[:slash]
	return !strings.equal_fold(first, "SKILL.md")
}

// Two extra-file paths conflict when they are equal or one is a directory of
// the other, compared case-insensitively.
bridge_bootstrap_skill_paths_conflict :: proc(a, b: string) -> bool {
	if len(a) == len(b) do return strings.equal_fold(a, b)
	short, long := a, b
	if len(a) > len(b) do short, long = b, a
	return long[len(short)] == '/' && strings.equal_fold(short, long[:len(short)])
}

// bridge_bootstrap_skill_generate writes SKILL.md with generated frontmatter
// (name, description, heimdall_managed) and validates it. The description falls
// back to the title, then the name. The result is owned.
bridge_bootstrap_skill_generate :: proc(name, title, description, body: string) -> (string, bool) {
	description := description
	if strings.trim_space(description) == "" do description = title
	if strings.trim_space(description) == "" do description = name
	encoded := bridge_bootstrap_skill_quote(description)
	defer recall_feed_destroy_plain(encoded)
	b := strings.builder_make()
	strings.write_string(&b, "---\nname: ")
	strings.write_string(&b, name)
	strings.write_string(&b, "\ndescription: ")
	strings.write_string(&b, encoded)
	strings.write_string(&b, "\nheimdall_managed: true\n---\n\n")
	if title != "" {
		strings.write_string(&b, "# ")
		strings.write_string(&b, title)
		strings.write_string(&b, "\n\n")
	}
	strings.write_string(&b, body)
	content := strings.to_string(b)
	if !bridge_bootstrap_skill_generated_valid(content) {
		recall_feed_destroy_plain(content)
		return "", false
	}
	return content, true
}

bridge_bootstrap_skill_slug_valid :: proc(name: string) -> bool {
	if len(name) == 0 || len(name) > 64 do return false
	for ch in name {
		if !('a' <= ch && ch <= 'z') && !('0' <= ch && ch <= '9') && ch != '-' do return false
	}
	return true
}

// Our generated grammar is deliberately smaller than general YAML: fixed keys,
// a safe slug and a JSON double-quoted scalar (also valid YAML). Parse the scalar
// back before exposing the file to a provider.
bridge_bootstrap_skill_generated_valid :: proc(content: string) -> bool {
	if !strings.has_prefix(content, "---\nname: ") do return false
	rest := content[len("---\nname: "):]
	name_end := strings.index_byte(rest, '\n')
	if name_end < 0 || !bridge_bootstrap_skill_slug_valid(rest[:name_end]) do return false
	rest = rest[name_end+1:]
	if !strings.has_prefix(rest, "description: ") do return false
	rest = rest[len("description: "):]
	desc_end := strings.index_byte(rest, '\n')
	if desc_end < 2 || rest[0] != '"' || rest[desc_end-1] != '"' do return false
	description: string
	if json.unmarshal_string(rest[:desc_end], &description, allocator = context.temp_allocator) != nil do return false
	return strings.has_prefix(rest[desc_end:], "\nheimdall_managed: true\n---\n")
}

// This is a structural warning, not a general YAML parser. Authored YAML may
// use block scalars, nested mappings or comments, and must not be rewritten.
bridge_bootstrap_skill_explicit_diagnostic :: proc(identity, body: string) {
	text := strings.trim_space(body)
	if !strings.has_prefix(text, "---\n") && !strings.has_prefix(text, "---\r\n") {
		fmt.eprintln("bridge bootstrap skill:", identity, "explicit frontmatter has no opening delimiter")
		return
	}
	first := true
	has_field := false
	for line in strings.split_lines_iterator(&text) {
		if first { first = false; continue }
		trimmed := strings.trim_space(line)
		if trimmed == "---" {
			if !has_field do fmt.eprintln("bridge bootstrap skill:", identity, "explicit frontmatter has no key: value fields")
			return
		}
		if strings.index_byte(trimmed, ':') > 0 do has_field = true
	}
	fmt.eprintln("bridge bootstrap skill:", identity, "explicit frontmatter has no closing delimiter")
}

// JSON-compatible YAML quoting, escaping non-ASCII BMP runes. YAML treats
// NEL/LS/PS as line breaks even inside quotes, so do not emit those literally.
bridge_bootstrap_skill_quote :: proc(value: string) -> string {
	b := strings.builder_make()
	strings.write_byte(&b, '"')
	for ch in value {
		switch ch {
		case '"': strings.write_string(&b, "\\\"")
		case '\\': strings.write_string(&b, "\\\\")
		case '\n': strings.write_string(&b, "\\n")
		case '\r': strings.write_string(&b, "\\r")
		case '\t': strings.write_string(&b, "\\t")
		case:
			if ch < 0x20 || ch >= 0x7f {
				if ch <= 0xffff {
					fmt.sbprintf(&b, "\\u%04x", u32(ch))
				} else {
					strings.write_rune(&b, ch)
				}
			} else {
				strings.write_rune(&b, ch)
			}
		}
	}
	strings.write_byte(&b, '"')
	return strings.to_string(b)
}

// Stored fields are whole envelopes, never embedded-token templates. Check the
// decrypt result, so plaintext examples and marker strings remain ordinary text.
bridge_bootstrap_skill_field :: proc(value: string, unescape_plain := false) -> (string, bool) {
	if !vault.is_armored(value) {
		if unescape_plain {
			text, changed := strings.replace_all(value, "\\n", "\n")
			return text if changed else strings.clone(value), true
		}
		return strings.clone(value), true
	}
	kr, key_ok := bridge_read_vault_keyring()
	defer vault.keyring_wipe(&kr)
	return bridge_vault_decrypt_field(value, &kr if key_ok else nil)
}

// Legacy Markdown may embed multiple envelopes. Inspect original tokens only;
// never scan the decrypted text for markers or recursively decrypt examples.
bridge_bootstrap_skill_legacy :: proc(value: string) -> (string, bool) {
	if !bridge_has_vault_token(value) do return strings.clone(value), true
	kr, key_ok := bridge_read_vault_keyring()
	defer vault.keyring_wipe(&kr)
	b := strings.builder_make()
	pos := 0
	for pos < len(value) {
		start, end := vault.next_token(value, pos)
		if start < 0 do break
		strings.write_string(&b, value[pos:start])
		plain, ok := bridge_vault_decrypt_field(value[start:end], &kr if key_ok else nil)
		if !ok {
			strings.builder_destroy(&b)
			return "", false
		}
		strings.write_string(&b, plain)
		delete(plain)
		pos = end
	}
	strings.write_string(&b, value[pos:])
	return strings.to_string(b), true
}
