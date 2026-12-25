package app_manifest

import "core:strings"

@(private, rodata)
INPUT_TYPE_NAMES := [Input_Type]string {
	.Text = "text", .Long_Text = "longtext", .Number = "number", .Choice = "choice",
	.Multi_Choice = "multi-choice", .Toggle = "toggle", .Date = "date", .File = "file", .Secret = "secret",
}

@(private)
INPUT_NAME_RULE :: "use a-z, 0-9 and underscores, starting with a letter, at most 63 characters"

@(private)
parse_inputs :: proc(p: ^Parser, path: string, value: ^Json_Value) -> (inputs: []Input, ok: bool) {
	list_value(p, path, value, MAX_INPUTS) or_return
	inputs = make_list(p, Input, len(value.items)) or_return
	for &item, i in value.items {
		at := path_index(p, path, i)
		parse_input(p, at, &item, &inputs[i]) or_return
		for earlier in inputs[:i] do if earlier.name == inputs[i].name do return nil, fail(p, path_key(p, at, "name"), "is used by another input")
	}
	return inputs, true
}

@(private)
parse_input :: proc(p: ^Parser, path: string, value: ^Json_Value, out: ^Input) -> bool {
	object_value(p, path, value) or_return
	out.name = text_field(p, path, value, "name", NAME_MAX_BYTES, required = true) or_return
	if !input_name_valid(out.name) do return fail(p, path_key(p, path, "name"), "is not a valid input name: %s", INPUT_NAME_RULE)
	type_name := text_field(p, path, value, "type", NAME_MAX_BYTES, required = true) or_return
	known := false
	for name, type in INPUT_TYPE_NAMES do if name == type_name {
		out.type = type
		known = true
	}
	if !known do return fail(p, path_key(p, path, "type"), "must be text, longtext, number, choice, multi-choice, toggle, date, file or secret")

	switch out.type {
	case .Text, .Long_Text:
		only_fields(p, path, value, "name", "type", "label", "help", "required", "default", "minLength", "maxLength", "pattern", "patternHint") or_return
	case .Number:
		only_fields(p, path, value, "name", "type", "label", "help", "required", "default", "min", "max", "step", "unit") or_return
	case .Choice, .Multi_Choice:
		only_fields(p, path, value, "name", "type", "label", "help", "required", "default", "options") or_return
	case .Toggle:
		only_fields(p, path, value, "name", "type", "label", "help", "required", "default") or_return
	case .Date:
		only_fields(p, path, value, "name", "type", "label", "help", "required", "default", "min", "max") or_return
	case .File:
		only_fields(p, path, value, "name", "type", "label", "help", "required", "accept", "maxFiles", "maxSizeMb") or_return
	case .Secret:
		if json_member(value, "default") != nil do return fail(p, path_key(p, path, "default"), "is not allowed: a secret input cannot have a default")
		only_fields(p, path, value, "name", "type", "label", "help", "required") or_return
	}
	out.label = text_field(p, path, value, "label", LABEL_MAX_BYTES, required = true) or_return
	out.help = text_field(p, path, value, "help", HELP_MAX_BYTES) or_return
	out.required = bool_field(p, path, value, "required") or_return

	switch out.type {
	case .Text, .Long_Text: parse_text_limits(p, path, value, out) or_return
	case .Number: parse_number_limits(p, path, value, out) or_return
	case .Choice, .Multi_Choice: parse_options(p, path, value, out) or_return
	case .Date: parse_date_limits(p, path, value, out) or_return
	case .File: parse_file_limits(p, path, value, out) or_return
	case .Toggle, .Secret:
	}
	return parse_default(p, path, value, out)
}

@(private)
count_field :: proc(p: ^Parser, path: string, object: ^Json_Value, key: string, least, most: int) -> (count: Maybe(int), ok: bool) {
	value := json_member(object, key)
	if value == nil do return nil, true
	n, valid := count_parse(value.text, most)
	if value.kind != .Number || !valid || n < least do return nil, fail(p, path_key(p, path, key), "must be a whole number from %d to %d", least, most)
	return n, true
}

@(private)
number_field :: proc(p: ^Parser, path: string, object: ^Json_Value, key: string) -> (number: Maybe(f64), ok: bool) {
	value := json_member(object, key)
	if value == nil do return nil, true
	n, valid := number_parse(value.text)
	if value.kind != .Number || !valid do return nil, fail(p, path_key(p, path, key), "must be a number between -1e15 and 1e15")
	return n, true
}

@(private)
parse_text_limits :: proc(p: ^Parser, path: string, value: ^Json_Value, out: ^Input) -> bool {
	out.min_length = count_field(p, path, value, "minLength", 0, VALUE_MAX_BYTES) or_return
	out.max_length = count_field(p, path, value, "maxLength", 1, VALUE_MAX_BYTES) or_return
	if low, has_low := out.min_length.?; has_low {
		if high, has_high := out.max_length.?; has_high && low > high do return fail(p, path_key(p, path, "minLength"), "is larger than maxLength")
	}
	out.pattern = text_field(p, path, value, "pattern", PATTERN_MAX_BYTES) or_return
	out.pattern_hint = text_field(p, path, value, "patternHint", HELP_MAX_BYTES) or_return
	if out.pattern != "" {
		pattern: Pattern
		if !pattern_parse(out.pattern, &pattern) {
			// The text holds "{n,m}": pass it as an argument so fmt does not read it as a placeholder.
			return fail(p, path_key(p, path, "pattern"), "%s", "is not a supported pattern: use characters, classes like [a-z], \\d, \\w, '.', and ? * + {n,m}; no groups, '|' or anchors")
		}
	} else if out.pattern_hint != "" {
		return fail(p, path_key(p, path, "patternHint"), "needs a pattern")
	}
	return true
}

@(private)
parse_number_limits :: proc(p: ^Parser, path: string, value: ^Json_Value, out: ^Input) -> bool {
	out.min = number_field(p, path, value, "min") or_return
	out.max = number_field(p, path, value, "max") or_return
	out.step = number_field(p, path, value, "step") or_return
	if low, has_low := out.min.?; has_low {
		if high, has_high := out.max.?; has_high && low > high do return fail(p, path_key(p, path, "min"), "is larger than max")
	}
	if step, has_step := out.step.?; has_step && step <= 0 do return fail(p, path_key(p, path, "step"), "must be larger than 0")
	out.unit = text_field(p, path, value, "unit", UNIT_MAX_BYTES) or_return
	return true
}

@(private)
parse_options :: proc(p: ^Parser, path: string, value: ^Json_Value, out: ^Input) -> bool {
	at := path_key(p, path, "options")
	options := json_member(value, "options")
	if options == nil do return fail(p, at, "is required")
	list_value(p, at, options, MAX_OPTIONS) or_return
	if len(options.items) == 0 do return fail(p, at, "must not be empty")
	out.options = make_list(p, string, len(options.items)) or_return
	for &item, i in options.items {
		item_path := path_index(p, at, i)
		text := string_value(p, item_path, &item, OPTION_MAX_BYTES) or_return
		// A blank option could never be told apart from "nothing chosen".
		if strings.trim_space(text) == "" do return fail(p, item_path, "must not be empty")
		for earlier in out.options[:i] do if earlier == text do return fail(p, item_path, "is listed twice")
		out.options[i] = text
	}
	return true
}

@(private)
parse_date_limits :: proc(p: ^Parser, path: string, value: ^Json_Value, out: ^Input) -> bool {
	date_field :: proc(p: ^Parser, path: string, object: ^Json_Value, key: string) -> (date: string, ok: bool) {
		value := json_member(object, key)
		if value == nil do return "", true
		if value.kind != .String || !date_valid(value.text) do return "", fail(p, path_key(p, path, key), "must be a real date written YYYY-MM-DD")
		return value.text, true
	}
	out.min_date = date_field(p, path, value, "min") or_return
	out.max_date = date_field(p, path, value, "max") or_return
	if out.min_date != "" && out.max_date != "" && out.min_date > out.max_date do return fail(p, path_key(p, path, "min"), "is later than max")
	return true
}

@(private)
parse_file_limits :: proc(p: ^Parser, path: string, value: ^Json_Value, out: ^Input) -> bool {
	out.max_files = count_field(p, path, value, "maxFiles", 1, MAX_FILES) or_return
	out.max_size_mb = count_field(p, path, value, "maxSizeMb", 1, MAX_FILE_MB) or_return
	accept := json_member(value, "accept")
	if accept == nil do return true
	at := path_key(p, path, "accept")
	list_value(p, at, accept, MAX_ACCEPT) or_return
	if len(accept.items) == 0 do return fail(p, at, "must not be empty")
	out.accept = make_list(p, string, len(accept.items)) or_return
	for &item, i in accept.items {
		if item.kind != .String || !extension_valid(item.text) do return fail(p, path_index(p, at, i), "must be a lower-case file ending such as .png")
		out.accept[i] = item.text
	}
	return true
}

// parse_default reads a default and holds it to the same rules as a submitted value.
@(private)
parse_default :: proc(p: ^Parser, path: string, value: ^Json_Value, out: ^Input) -> bool {
	default := json_member(value, "default")
	if default == nil do return true
	at := path_key(p, path, "default")
	out.has_default = true
	submitted: Input_Value
	#partial switch out.type {
	case .Text, .Long_Text, .Choice, .Date:
		if default.kind != .String do return fail(p, at, "must be text")
		out.default_text = default.text
		submitted = out.default_text
	case .Number:
		if default.kind != .Number do return fail(p, at, "must be a number")
		out.default_text = default.text
		submitted = out.default_text
	case .Toggle:
		if default.kind != .Bool do return fail(p, at, "must be true or false")
		out.default_flag = default.boolean
		submitted = out.default_flag
	case .Multi_Choice:
		list_value(p, at, default, MAX_OPTIONS) or_return
		out.default_list = make_list(p, string, len(default.items)) or_return
		for &item, i in default.items {
			if item.kind != .String do return fail(p, path_index(p, at, i), "must be text")
			out.default_list[i] = item.text
		}
		submitted = out.default_list
	case: return fail(p, at, "is not allowed for this type")
	}
	if problem := check_value(out, submitted, p.arena); problem.reason != .None {
		return fail(p, at, "does not meet this input's own rules: %s", problem_message(out, problem, p.arena))
	}
	return true
}
