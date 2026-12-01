package main

import "core:fmt"
import "core:os"
import "core:strings"
import "core:unicode/utf8"
import contracts "odin_test:contracts"

ctl_user_ask_value_flag :: proc(flag: string) -> bool {
	return flag == "--headline" || flag == "--gist" || flag == "--option" ||
		flag == "--recommended" || flag == "--link" || flag == "--shot" || flag == "--body-file"
}

@(private = "file")
ctl_lease_ask_quote :: proc(value: string) -> string {
	b := strings.builder_make(context.temp_allocator)
	strings.write_byte(&b, '"')
	json_write_string(&b, value)
	strings.write_byte(&b, '"')
	return strings.to_string(b)
}

@(private = "file")
ctl_lease_ask_array :: proc(items: []string) -> string {
	return strings.concatenate({"[", strings.join(items, ",", context.temp_allocator), "]"}, context.temp_allocator)
}

ctl_lease_user_ask :: proc(args: []string, submit: bool) -> (string, string) {
	context.allocator = context.temp_allocator
	if !submit && has_flag(args, "--plan-file") do return "", "--plan-file is only available on lease submit"
	headline, recommended, body: string
	gist, options, links, shots: [dynamic]string
	defer { delete(gist); delete(options); delete(links); delete(shots) }
	seen_headline, seen_recommended, seen_body, present := false, false, false, false
	for i := 0; i < len(args); i += 1 {
		flag := args[i]
		if !ctl_user_ask_value_flag(flag) do continue
		if !submit && (flag == "--link" || flag == "--shot") {
			return "", fmt.tprintf("%s is only available on lease submit", flag)
		}
		if i + 1 >= len(args) || strings.has_prefix(args[i+1], "--") do return "", fmt.tprintf("%s requires a value", flag)
		i += 1
		value := args[i]
		if !utf8.valid_string(value) || strings.contains(value, "\x00") do return "", fmt.tprintf("%s requires UTF-8 text", flag)
		present = true
		switch flag {
		case "--headline":
			if seen_headline do return "", "--headline may only be provided once"
			headline, seen_headline = value, true
		case "--recommended":
			if seen_recommended do return "", "--recommended may only be provided once"
			recommended, seen_recommended = value, true
		case "--body-file":
			if seen_body do return "", "--body-file may only be provided once"
			text, body_why := ctl_lease_ask_body_file(value)
			if body_why != "" do return "", body_why
			body, seen_body = text, true
		case "--gist":
			append(&gist, ctl_lease_ask_quote(value))
		case "--option", "--link":
			if trimmed := strings.trim_space(value); flag == "--option" && strings.has_prefix(trimmed, "{") {
				append(&options, trimmed)
				continue
			}
			sep := strings.index_byte(value, '=')
			if sep < 1 do return "", fmt.tprintf("%s has invalid value %q (expected %s)", flag, value, "id=label" if flag == "--option" else "label=ref")
			left, right := value[:sep], value[sep+1:]
			if flag == "--option" do append(&options, json_object(json_kv("id", left), json_kv("label", right)))
			else do append(&links, json_object(json_kv("label", left), json_kv("ref", right)))
		case "--shot":
			append(&shots, ctl_lease_ask_quote(value))
		}
	}
	if !present do return "", ""
	if seen_body && (!seen_headline || len(gist) == 0) do return "", "--body-file adds to --headline and --gist; it does not replace them"
	fields: [dynamic]string
	defer delete(fields)
	append(&fields, json_kv_raw("v", "1"), json_kv("headline", headline))
	append(&fields, json_kv_raw("gist", ctl_lease_ask_array(gist[:])))
	if len(options) > 0 do append(&fields, json_kv_raw("options", ctl_lease_ask_array(options[:])))
	if len(links) > 0 do append(&fields, json_kv_raw("links", ctl_lease_ask_array(links[:])))
	if len(shots) > 0 do append(&fields, json_kv_raw("shots", ctl_lease_ask_array(shots[:])))
	if seen_recommended do append(&fields, json_kv("recommended", recommended))
	if seen_body do append(&fields, json_kv("body", body))
	ask, why := contracts.user_ask_parse(json_object_from_slice(fields[:]))
	if why != "" do return "", why
	return contracts.user_ask_json(ask), ""
}

// The hub checks the limits again; the CLI reads the file and reports them first.
@(private = "file")
ctl_lease_ask_body_file :: proc(path: string) -> (string, string) {
	data, err := os.read_entire_file(path, context.temp_allocator)
	if err != nil do return "", fmt.tprintf("could not read --body-file %q: %v", path, err)
	text := string(data)
	if strings.trim_space(text) == "" || strings.contains(text, "\x00") || !utf8.valid_string(text) {
		return "", fmt.tprintf("--body-file %q must contain nonempty UTF-8 Markdown", path)
	}
	// Far above any valid body, and small enough to say what is too long.
	if len(text) > contracts.USER_ASK_JSON_MAX_BYTES / 2 {
		return "", fmt.tprintf("--body-file %q is too long: at most %d characters of Markdown, plus one mermaid diagram of at most %d", path, contracts.USER_ASK_BODY_MAX, contracts.USER_ASK_BODY_DIAGRAM_MAX)
	}
	return text, ""
}

ctl_lease_submit_ask_error :: proc(lease: Ctl_Lease_Peek, found: bool, ask: string) -> string {
	if ask == "" {
		if !found do return "could not determine whether the current lease requires user approval"
		if lease.requires_user_approval do return "lease submit requires --headline and --gist when the user must approve"
	}
	return ""
}

ctl_lease_block_ask_error :: proc(kind, raw: string, free_text: bool) -> string {
	if (kind != "user" && kind != "human") || free_text do return ""
	ask, why := contracts.user_ask_parse(raw)
	if raw == "" || why != "" || len(ask.options) == 0 {
		return "lease block waiting on the user requires --headline, --gist and --option, or explicit --free-text"
	}
	return ""
}

ctl_lease_plan_file :: proc(args: []string) -> string {
	if !has_flag(args, "--plan-file") do return ""
	path := option_value(args, "--plan-file", "")
	if path == "" || strings.has_prefix(path, "--") do ctl_print_error_exit("--plan-file requires a Markdown path")
	data, err := os.read_entire_file(path, context.temp_allocator)
	if err != nil do ctl_print_error_exit(fmt.tprintf("could not read --plan-file %q: %v", path, err))
	plan := string(data)
	if strings.trim_space(plan) == "" || strings.contains(plan, "\x00") || !utf8.valid_string(plan) {
		ctl_print_error_exit(fmt.tprintf("--plan-file %q must contain nonempty UTF-8 Markdown", path))
	}
	if len(plan) > contracts.USER_ASK_PLAN_MAX_BYTES {
		ctl_print_error_exit(fmt.tprintf("--plan-file %q exceeds %d bytes", path, contracts.USER_ASK_PLAN_MAX_BYTES))
	}
	return ctl_seal_or_exit(plan, ctl_vault_keyring_for_write(args))
}
