package contracts

import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:unicode/utf8"

USER_ASK_VERSION :: 1
USER_ASK_HEADLINE_MAX :: 90
USER_ASK_GIST_MAX :: 3
USER_ASK_GIST_LINE_MAX :: 120
USER_ASK_OPTIONS_MAX :: 4
USER_ASK_LABEL_MAX :: 40
USER_ASK_HINT_MAX :: 80
USER_ASK_LINKS_MAX :: 3
USER_ASK_SHOTS_MAX :: 3
USER_ASK_JSON_MAX_BYTES :: 32 * 1024
USER_ASK_PLAN_MAX_BYTES :: 64 * 1024

User_Ask :: struct {
	v: int,
	headline: string,
	gist: []string,
	options: []User_Ask_Option `json:"options,omitempty"`,
	recommended: string `json:"recommended,omitempty"`,
	links: []User_Ask_Link `json:"links,omitempty"`,
	shots: []string `json:"shots,omitempty"`,
	body: string `json:"body,omitempty"`, // short Markdown (user_ask_body.odin)
}

User_Ask_Option :: struct {
	id, label: string,
	hint: string `json:"hint,omitempty"`,
}

User_Ask_Link :: struct {
	label, ref: string,
}

@(private = "file")
ask_digit :: proc(c: byte) -> bool { return c >= '0' && c <= '9' }

@(private = "file")
ask_alpha :: proc(c: byte) -> bool { return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') }

@(private = "file")
ask_id_byte :: proc(c: byte) -> bool { return ask_alpha(c) || ask_digit(c) || c == '_' || c == '-' }

@(private = "file")
ask_hex :: proc(text: string) -> (all_hex, has_digit, has_letter: bool) {
	for c in transmute([]byte)text {
		if ask_digit(c) { has_digit = true }
		else if (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F') { has_letter = true }
		else { return false, false, false }
	}
	return len(text) > 0, has_digit, has_letter
}

// IDs can have human-chosen suffixes (for example task and agent IDs), unlike
// generated IDs. Links, shots and option IDs are structural, not display text.
@(private = "file")
ask_internal_token :: proc(token: string) -> bool {
	prefixes := [?]string{"act_", "agt_", "art_", "arun_", "bda_", "bdl_", "bfam_", "bot_", "brg_", "btk_", "cha_", "chain_", "chat_", "chb_", "chm_", "cmd_", "cmt_", "crd_", "dir_", "evt_", "fleet_", "hlat_", "icmt_", "inst_", "iss_", "launch_", "lease_", "lsp_", "lspcfg_", "mem_", "msg_", "proj_", "proposal_", "psub_", "ptr_", "sh_", "snb_", "sub_", "task_", "tmpl_", "trg_", "usr_", "wdep_", "wfd_", "winput_", "wrun_"}
	for prefix in prefixes do if len(token) > len(prefix) && strings.has_prefix(token, prefix) do return true
	hex, digit, letter := ask_hex(token)
	if hex && ((len(token) >= 7 && digit && letter) || len(token) == 40 || len(token) == 64) do return true
	if sep := strings.last_index_byte(token, '_'); sep > 0 && len(token) - sep - 1 >= 12 {
		suffix_hex, _, _ := ask_hex(token[sep+1:])
		if suffix_hex do return true
	}
	return false
}

@(private)
user_ask_offending_token :: proc(text: string) -> string {
	start := 0
	for i := 0; i <= len(text); i += 1 {
		if i < len(text) && ask_id_byte(text[i]) do continue
		if i > start {
			// Outer underscores are emphasis (_x_ and __x__), not part of an ID.
			token := strings.trim(text[start:i], "-_")
			if ask_internal_token(token) do return token
			// Hyphens can be part of Hub IDs, but also delimit an abbreviated
			// SHA in prose (for example, "post-c9d6c229").
			if strings.contains(token, "-") {
				parts := strings.split(token, "-", context.temp_allocator)
				for part in parts {
					if inner := strings.trim(part, "_"); ask_internal_token(inner) do return inner
				}
			}
		}
		start = i + 1
	}
	return ""
}

@(private = "file")
ask_text_error :: proc(field, text: string, max_chars: int) -> string {
	if strings.trim_space(text) == "" || !utf8.valid_string(text) {
		return fmt.tprintf("user_ask %s must be nonempty UTF-8 text", field)
	}
	// Do not echo vault content in diagnostics or permit it in plaintext asks.
	if strings.contains(text, "vault:") do return fmt.tprintf("user_ask %s contains a sealed vault token", field)
	if token := user_ask_offending_token(text); token != "" {
		return fmt.tprintf("user_ask %s contains a Hub ID or commit hash: %q", field, token)
	}
	for r in text do if r < 32 || r == 127 || r == 0x2028 || r == 0x2029 {
		return fmt.tprintf("user_ask %s must fit on one line: %q", field, text)
	}
	if utf8.rune_count_in_string(text) > max_chars {
		return fmt.tprintf("user_ask %s exceeds %d characters: %q", field, max_chars, text)
	}
	return ""
}

@(private = "file")
ask_ref_valid :: proc(ref: string) -> bool {
	for prefix in ([?]string{"artifact://art_", "task:", "chat:"}) {
		if strings.has_prefix(ref, prefix) {
			id := ref[len(prefix):]
			return ask_long_id_valid(id)
		}
	}
	return false
}

@(private = "file")
ask_long_id_valid :: proc(id: string) -> bool {
	if len(id) == 0 || len(id) > 256 do return false
	for c in transmute([]byte)id do if !ask_id_byte(c) do return false
	return true
}

user_ask_validate :: proc(ask: User_Ask) -> string {
	if ask.v != USER_ASK_VERSION do return "user_ask v must be 1"
	if err := ask_text_error("headline", ask.headline, USER_ASK_HEADLINE_MAX); err != "" do return err
	if len(ask.gist) < 1 || len(ask.gist) > USER_ASK_GIST_MAX do return "user_ask gist must have 1 to 3 lines"
	for text, i in ask.gist do if err := ask_text_error(fmt.tprintf("gist[%d]", i), text, USER_ASK_GIST_LINE_MAX); err != "" do return err
	if len(ask.options) > USER_ASK_OPTIONS_MAX do return "user_ask options must have at most 4 entries"
	recommended_found := ask.recommended == ""
	for opt, i in ask.options {
		if !multi_question_valid_id(opt.id) do return fmt.tprintf("user_ask invalid option id %q", opt.id)
		for prior in ask.options[:i] do if opt.id == prior.id do return fmt.tprintf("user_ask duplicate option id %q", opt.id)
		if err := ask_text_error("option label", opt.label, USER_ASK_LABEL_MAX); err != "" do return err
		if opt.hint != "" {
			if err := ask_text_error("option hint", opt.hint, USER_ASK_HINT_MAX); err != "" do return err
		}
		if opt.id == ask.recommended do recommended_found = true
	}
	if !recommended_found do return fmt.tprintf("user_ask recommended option %q is not present", ask.recommended)
	if len(ask.links) > USER_ASK_LINKS_MAX do return "user_ask links must have at most 3 entries"
	for link in ask.links {
		if err := ask_text_error("link label", link.label, USER_ASK_LABEL_MAX); err != "" do return err
		if !ask_ref_valid(link.ref) do return fmt.tprintf("user_ask invalid link ref %q", link.ref)
	}
	if len(ask.shots) > USER_ASK_SHOTS_MAX do return "user_ask shots must have at most 3 entries"
	for shot in ask.shots {
		if !strings.has_prefix(shot, "art_") || !ask_long_id_valid(shot[4:]) do return fmt.tprintf("user_ask invalid screenshot artifact id %q", shot)
	}
	if ask.body != "" do return user_ask_body_error(ask.body)
	return ""
}

// The CLI and hub use the same shape and field validation. Reject anything
// that cannot round-trip as the v1 contract, including numeric aliases for v.
user_ask_parse :: proc(raw: string) -> (User_Ask, string) {
	if strings.contains(raw, "\x00") do return {}, "user_ask must be a valid JSON object"
	o, ok := secure_form_object(raw, USER_ASK_JSON_MAX_BYTES, context.temp_allocator)
	if !ok do return {}, "user_ask must be a valid JSON object within the size limit"
	tok := json.make_tokenizer(raw, .JSON, true)
	for {
		t, err := json.get_token(&tok)
		if err != nil do break
		// v is the only number in the schema.
		if t.kind == .Integer && t.text != "1" do return {}, "user_ask v must be 1"
	}
	if !mq_known_fields(o, {"v", "headline", "gist", "options", "recommended", "links", "shots", "body"}) do return {}, "user_ask contains an unknown field"
	v, _ := o["v"].(json.Integer)
	ask := User_Ask{v = int(v), headline = mq_string(o, "headline")}
	if x, present := o["recommended"]; present {
		rec, typed := x.(json.String)
		if !typed || rec == "" do return {}, "user_ask recommended must be an option id"
		ask.recommended = string(rec)
	}
	gist, typed := o["gist"].(json.Array)
	if !typed || len(gist) < 1 || len(gist) > USER_ASK_GIST_MAX do return {}, "user_ask gist must have 1 to 3 lines"
	ask.gist = make([]string, len(gist), context.temp_allocator)
	for item, i in gist {
		line, line_ok := item.(json.String)
		if !line_ok do return {}, "user_ask gist entries must be strings"
		ask.gist[i] = string(line)
	}
	if x, present := o["options"]; present {
		rows, rows_ok := x.(json.Array)
		if !rows_ok || len(rows) > USER_ASK_OPTIONS_MAX do return {}, "user_ask options must be an array of at most 4 entries"
		ask.options = make([]User_Ask_Option, len(rows), context.temp_allocator)
		for row, i in rows {
			opt, opt_ok := row.(json.Object)
			if !opt_ok || !mq_known_fields(opt, {"id", "label", "hint"}) do return {}, "user_ask options require id, label and optional hint"
			ask.options[i] = {id = mq_string(opt, "id"), label = mq_string(opt, "label")}
			if hint, has_hint := opt["hint"]; has_hint {
				t, hint_ok := hint.(json.String)
				if !hint_ok || t == "" do return {}, "user_ask option hint must be nonempty text"
				ask.options[i].hint = string(t)
			}
		}
	}
	if x, present := o["links"]; present {
		rows, rows_ok := x.(json.Array)
		if !rows_ok || len(rows) > USER_ASK_LINKS_MAX do return {}, "user_ask links must be an array of at most 3 entries"
		ask.links = make([]User_Ask_Link, len(rows), context.temp_allocator)
		for row, i in rows {
			link, link_ok := row.(json.Object)
			if !link_ok || !mq_known_fields(link, {"label", "ref"}) do return {}, "user_ask links require label and ref"
			ask.links[i] = {label = mq_string(link, "label"), ref = mq_string(link, "ref")}
		}
	}
	if x, present := o["shots"]; present {
		rows, rows_ok := x.(json.Array)
		if !rows_ok || len(rows) > USER_ASK_SHOTS_MAX do return {}, "user_ask shots must be an array of at most 3 artifact ids"
		ask.shots = make([]string, len(rows), context.temp_allocator)
		for row, i in rows {
			id, id_ok := row.(json.String)
			if !id_ok do return {}, "user_ask shots must contain artifact ids"
			ask.shots[i] = string(id)
		}
	}
	if x, present := o["body"]; present {
		body, body_ok := x.(json.String)
		if !body_ok do return {}, "user_ask body must be Markdown text"
		ask.body = user_ask_body_normalize(string(body))
		if ask.body == "" do return {}, "user_ask body must be nonempty UTF-8 Markdown"
	}
	return ask, user_ask_validate(ask)
}

user_ask_json :: proc(ask: User_Ask) -> string {
	data, _ := json.marshal(ask, allocator = context.temp_allocator)
	return string(data)
}

// Legacy summaries are audit prose, not card copy. Drop inline code and
// path-like words, and stop before technical command clauses or more sentences.
@(private = "file")
ask_fallback_line :: proc(raw: string, max_chars: int, first_sentence: bool) -> string {
	text := strings.trim_space(raw)
	if !utf8.valid_string(text) || strings.contains(text, "vault:") || strings.has_prefix(text, "```") do return ""
	// Normalize line separators that do not look like ASCII whitespace.
	for separator in ([?]string{"\u0085", "\u2028", "\u2029", "\x7f"}) {
		text = strings.replace_all(text, separator, "\n", context.temp_allocator) or_else text
	}
	out := strings.builder_make(context.temp_allocator)
	in_code := false
	start := 0
	for i := 0; i <= len(text); i += 1 {
		c := byte(' ')
		if i < len(text) do c = text[i]
		if c > ' ' && c != '`' do continue
		word := text[start:i]
		start = i + 1
		if !in_code && word != "" {
			token := strings.trim(word, "()[]{}<>,.:;!?*#\"'")
			command := strings.has_prefix(token, "--") || strings.has_prefix(token, "$")
			for name in ([?]string{"git", "ham-ctl", "odin", "nix", "npm", "npx", "pnpm", "yarn", "node", "python", "python3", "bash", "sh", "cargo", "curl", "sudo", "docker", "kubectl", "rg", "grep", "sed", "awk", "cd", "ls", "rm"}) {
				if token == name { command = true; break }
			}
			if (token == "make" || token == "cat") && len(strings.to_string(out)) == 0 do command = true
			if command do break
			if token != "" && !strings.contains(token, "/") && !strings.contains(token, "\\") && !strings.contains(token, ".") && user_ask_offending_token(token) == "" {
				if len(strings.to_string(out)) > 0 do strings.write_byte(&out, ' ')
				strings.write_string(&out, word)
			}
			if first_sentence && (strings.has_suffix(word, ".") || strings.has_suffix(word, "!") || strings.has_suffix(word, "?")) do break
		}
		if c == '`' do in_code = !in_code
		else if first_sentence && !in_code && (c == '\n' || c == '\r') do break
	}
	result := strings.to_string(out)
	remaining := max_chars
	for _, i in result {
		if remaining == 0 do return strings.trim_space(result[:i])
		remaining -= 1
	}
	return result
}

// Pure projection for older clients. An armored source is never used as
// display text or decoded here. Callers may supply a title opened by an
// authorized reader if they have one.
user_ask_fallback :: proc(title, summary_or_reason: string) -> User_Ask {
	headline := ask_fallback_line(title, USER_ASK_HEADLINE_MAX, false)
	if headline == "" do headline = "Task needs attention"
	gist := ask_fallback_line(summary_or_reason, USER_ASK_GIST_LINE_MAX, true)
	if gist == "" do gist = "Open the task for details."
	lines := make([]string, 1, context.temp_allocator)
	lines[0] = gist
	return {v = USER_ASK_VERSION, headline = headline, gist = lines}
}

// Audit the same internal-token rule used when accepting a structured ask.
user_ask_has_internal_reference :: proc(text: string) -> bool {
	return user_ask_offending_token(text) != ""
}
