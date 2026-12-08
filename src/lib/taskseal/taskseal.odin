// Scoped task prose keeps the existing JSON shape and vault v2 envelope.
package taskseal

import "core:encoding/json"
import "core:strings"
import vault "odin_test:lib/vault"

Kind :: enum {Brief, Handoff, Proposal, Task_Event}

is_sealed :: proc(text: string) -> bool {
	_, _, _, result := vault.envelope_parse(text, context.temp_allocator)
	return result == .Ok
}

// Nil keyring validates rather than seals. Only the contract's designated
// prose fields are touched. Empty scalar clears and absent fields remain so.
transform :: proc(obj: ^json.Object, kind: Kind, kr: ^vault.Vault_Keyring) -> (count: int, ok: bool) {
	if kind == .Proposal || kind == .Task_Event do return transform_projection(obj, kr)

	if kind == .Brief {
		n, good := field(obj, "goal", false, false, kr); if !good do return 0, false
		m, valid := field(obj, "acceptance", true, false, kr)
		return n + m, valid
	}
	for key in ([]string{"summary", "decisions", "dead_ends", "next_steps"}) {
		n, good := field(obj, key, key != "summary", key == "dead_ends" || key == "next_steps", kr)
		if !good do return 0, false
		count += n
	}
	return count, true
}

@(private)
field :: proc(obj: ^json.Object, key: string, array, scalar: bool, kr: ^vault.Vault_Keyring) -> (int, bool) {
	value, present := obj[key]
	if !present do return 0, true
	if _, is_null := value.(json.Null); is_null && (key == "goal" || key == "acceptance") do return 0, true
	if arr, typed := value.(json.Array); array && typed {
		count := 0
		for item, i in arr {
			next, n, ok := seal_value(item, kr)
			if !ok do return 0, false
			arr[i] = next
			count += n
		}
		return count, true
	}
	if array && !scalar do return 0, false
	next, n, ok := seal_value(value, kr)
	if ok do obj[key] = next
	return n, ok
}

@(private)
seal_value :: proc(value: json.Value, kr: ^vault.Vault_Keyring) -> (json.Value, int, bool) {
	text, typed := value.(json.String)
	if !typed do return nil, 0, false
	if text == "" || is_sealed(string(text)) do return value, 0, true
	if kr == nil do return nil, 0, false
	token, ok := vault.seal_string(string(text), kr, context.temp_allocator)
	return json.String(token), 1, ok
}

object :: proc(raw: string) -> (json.Object, bool) {
	parsed, err := json.parse_string(raw, parse_integers = true, allocator = context.temp_allocator)
	obj, ok := parsed.(json.Object)
	return obj, ok && err == .None
}

proposal :: proc(value: json.Value, kr: ^vault.Vault_Keyring) -> bool {
	tasks, typed := value.(json.Array)
	if !typed do return false
	for &task in tasks {
		item, valid := task.(json.Object)
		if !valid do return false
		// Seal both spellings in case the proposal snapshot keeps the shorthand.
		if _, ok := transform(&item, .Brief, kr); !ok do return false
		if brief, present := item["brief"]; present {
			nested, ok := brief.(json.Object)
			if !ok do return false
			if _, good := transform(&nested, .Brief, kr); !good do return false
		} else if proposal_uses_title(item) {
			// Null is also missing to the Hub's shorthand parser.
			title, ok := item["title"].(json.String)
			if !ok || strings.trim_space(string(title)) == "" do return false
			item["goal"] = json.String(strings.trim_space(string(title)))
			if _, good := transform(&item, .Brief, kr); !good do return false
		}
		// The description becomes agent instructions in TASK.md: it is sealed like
		// the brief and a validator (nil keyring) refuses it in plain text. A title
		// is sealed when a keyring is at hand; a plain one is still accepted.
		if _, is_null := item["description"].(json.Null); !is_null {
			if _, ok := field(&item, "description", false, false, kr); !ok do return false
		}
		if _, is_str := item["title"].(json.String); is_str && kr != nil {
			if _, ok := field(&item, "title", false, false, kr); !ok do return false
		}
		task = item
	}
	return true
}

@(private)
proposal_uses_title :: proc(item: json.Object) -> bool {
	value, present := item["goal"]
	_, is_null := value.(json.Null)
	return !present || is_null
}

lease :: proc(obj: ^json.Object, kr: ^vault.Vault_Keyring) -> bool {
	if _, ok := field(obj, "summary", false, false, kr); !ok do return false
	if value, present := obj["handoff"]; present {
		handoff, ok := value.(json.Object)
		if !ok do return false
		if _, good := transform(&handoff, .Handoff, kr); !good do return false
	}
	return true
}

// Only scoped prose goes to the Bridge. Nested arrays keep positional indexes
// so a patch can restore prose without replacing unrelated proposal fields.
project :: proc(obj: json.Object, kind: Kind) -> json.Object {
	out := make(json.Object, context.temp_allocator)
	switch kind {
	case .Brief, .Handoff:
		keys := []string{"goal", "acceptance"} if kind == .Brief else []string{"summary", "decisions", "dead_ends", "next_steps"}
		for k in keys {
			value, exists := obj[k]
			_, is_null := value.(json.Null)
			if exists && value != nil && !is_null do out[k] = value
		}
	case .Task_Event:
		if summary, exists := obj["summary"]; exists && summary != nil do out["summary"] = summary
		for key in ([]string{"before","after","requirements","brief"}) {
			if nested, ok := obj[key].(json.Object); ok do out[key] = project(nested, .Brief)
		}
	case .Proposal:
		if proposal, valid := obj["proposal"].(json.Object); valid {
			if tasks, ok := proposal["tasks"].(json.Array); ok && len(tasks) > 0 {
				items := make(json.Array, 0, len(tasks), context.temp_allocator)
				for value in tasks {
					task, typed := value.(json.Object)
					row := project(task, .Brief)
					if typed {
						// The description and title are sealed with the brief (F6), so a
						// key rotation must re-seal them too (F11).
						for key in ([]string{"description", "title"}) {
							if text, is_str := task[key].(json.String); is_str do row[key] = text
						}
						if brief, has := task["brief"].(json.Object); has {
							row["brief"] = project(brief, .Brief)
						} else if proposal_uses_title(task) {
							// Match the shorthand parser's implicit goal.
							if title, present := task["title"].(json.String); present do row["goal"] = json.String(strings.trim_space(string(title)))
						}
					}
					append(&items, row)
				}
				nested := make(json.Object, context.temp_allocator)
				nested["tasks"] = items
				out["proposal"] = nested
			}
		}
	}
	return out
}

@(private)
transform_projection :: proc(obj: ^json.Object, kr: ^vault.Vault_Keyring) -> (count: int, ok: bool) {
	for key, value in obj^ {
		next, n, good := transform_value(value, kr)
		if !good do return 0, false
		obj[key] = next
		count += n
	}
	return count, true
}

@(private)
transform_value :: proc(value: json.Value, kr: ^vault.Vault_Keyring) -> (json.Value, int, bool) {
	#partial switch v in value {
	case json.Object:
		p := v
		n, ok := transform_projection(&p, kr)
		return p, n, ok
	case json.Array:
		count := 0
		for item, i in v {
			next, n, ok := transform_value(item, kr)
			if !ok do return nil, 0, false
			v[i] = next
			count += n
		}
		return v, count, true
	}
	return seal_value(value, kr)
}

replacement_ok :: proc(old, next: json.Value) -> bool {
	#partial switch a in old {
	case json.Object:
		b, ok := next.(json.Object)
		if !ok || len(a) != len(b) do return false
		for key, value in a {
			new_value, exists := b[key]
			if !exists || !replacement_ok(value, new_value) do return false
		}
		return true
	case json.Array:
		b, ok := next.(json.Array)
		if !ok || len(a) != len(b) do return false
		for item, i in a do if !replacement_ok(item, b[i]) do return false
		return true
	case json.String:
		b, ok := next.(json.String)
		if !ok do return false
		if a == "" || is_sealed(string(a)) do return a == b
		return is_sealed(string(b))
	}
	return false
}

// Apply only after replacement_ok(project(original), patch) succeeds.
merge_projection :: proc(target, patch: json.Value) -> json.Value {
	#partial switch p in patch {
	case json.Object:
		dst, ok := target.(json.Object)
		if !ok do dst = make(json.Object, context.temp_allocator)
		for key, value in p do dst[key] = merge_projection(dst[key], value)
		return dst
	case json.Array:
		dst, ok := target.(json.Array)
		if !ok || len(dst) != len(p) do return p
		for value, i in p do dst[i] = merge_projection(dst[i], value)
		return dst
	}
	return patch
}

// A complete sealed handoff occupies one mechanical summary line. The marker
// tells a reader to project the plaintext after opening, not cut the envelope.
SUMMARY_FIRST_LINE :: "[[vault-first-line]]"

summary_excerpt :: proc(text: string, allocator := context.temp_allocator) -> string {
	trimmed := strings.trim_space(text)
	if is_sealed(trimmed) do return strings.concatenate({SUMMARY_FIRST_LINE, trimmed}, allocator)
	return first_line(trimmed)
}

@(private)
first_line :: proc(text: string) -> string {
	end := len(text)
	for ch, i in text {
		if ch == '\r' || ch == '\n' {
			end = i
			break
		}
	}
	return strings.trim_space(text[:end])
}

open_chain_summary :: proc(text: string, kr: ^vault.Vault_Keyring, locked_marker: string, allocator := context.allocator) -> string {
	if !strings.contains(text, SUMMARY_FIRST_LINE) do return vault.replace_embedded_tokens(text, kr, locked_marker, vault.FAILED_MARKER, allocator)
	out := strings.builder_make(allocator)
	for line, i in strings.split(text, "\n", context.temp_allocator) {
		if i > 0 do strings.write_byte(&out, '\n')
		mark := strings.index(line, SUMMARY_FIRST_LINE)
		if mark >= 0 {
			token := line[mark+len(SUMMARY_FIRST_LINE):]
			if is_sealed(token) {
				prefix := vault.replace_embedded_tokens(line[:mark], kr, locked_marker, vault.FAILED_MARKER, context.temp_allocator)
				opened := vault.replace_embedded_tokens(token, kr, locked_marker, vault.FAILED_MARKER, context.temp_allocator)
				strings.write_string(&out, prefix)
				strings.write_string(&out, first_line(opened))
				continue
			}
		}
		strings.write_string(&out, vault.replace_embedded_tokens(line, kr, locked_marker, vault.FAILED_MARKER, context.temp_allocator))
	}
	return strings.to_string(out)
}
