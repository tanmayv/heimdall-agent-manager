package app_manifest

// A submission is one JSON object of a script's inputs, as the Hub stores it and the bridge gets it:
// text, numbers and dates are strings, a toggle is a boolean, a multi-choice is a list of strings, a
// file input is a list of {"name","size"}, and a secret input is {"secret":true}. A secret's value
// is never part of it.

SUBMISSION_MAX_BYTES :: 64 * 1024

// parse_inputs_text reads the `inputs` list of one script, as a manifest holds it.
parse_inputs_text :: proc(text: string, allocator := context.allocator) -> (inputs: []Input, ok: bool) {
	p := Parser{arena = allocator, text = text}
	list := json_document(&p) or_return
	return parse_inputs(&p, "inputs", &list)
}

// parse_submission checks the shape of a submission and returns its values. Every given secret is
// listed in `secrets` and is not in `values`. An error never repeats a value. All results use
// `allocator`, which should be an arena.
parse_submission :: proc(inputs: []Input, text: string, allocator := context.allocator) -> (values: []Submitted, secrets: []string, problem: Value_Error, ok: bool) {
	whole := Value_Error{message = "The inputs must be one JSON object of at most 64 KiB."}
	p := Parser{arena = allocator, text = text}
	root, parsed := json_document(&p)
	if !parsed || root.kind != .Object do return nil, nil, whole, false

	list := make([dynamic]Submitted, allocator)
	names := make([dynamic]string, allocator)
	for &member in root.members {
		input: ^Input
		for &candidate in inputs do if candidate.name == member.key do input = &candidate
		if input == nil do return nil, nil, {"", "A submitted value is not one of this script's inputs."}, false
		if input.type == .Secret {
			marker := json_member(&member.value, "secret") if member.value.kind == .Object else nil
			if marker == nil || len(member.value.members) != 1 || marker.kind != .Bool || !marker.boolean {
				return nil, nil, {input.name, "A secret is sent sealed, never with the other inputs."}, false
			}
			append(&names, input.name)
			continue
		}
		value, shaped := submitted_value(&p, &member.value)
		if !shaped do return nil, nil, {input.name, "This is the wrong kind of value."}, false
		append(&list, Submitted{input.name, value})
	}
	return list[:], names[:], {}, true
}

@(private = "file")
submitted_value :: proc(p: ^Parser, raw: ^Json_Value) -> (value: Input_Value, ok: bool) {
	#partial switch raw.kind {
	case .String: return raw.text, true
	case .Bool: return raw.boolean, true
	case .Array:
		// An empty list means the same for both kinds: nothing chosen.
		if len(raw.items) == 0 do return nil, true
		texts := make([dynamic]string, p.arena)
		files := make([dynamic]File_Info, p.arena)
		for &item in raw.items {
			#partial switch item.kind {
			case .String: append(&texts, item.text)
			case .Object:
				name, size := json_member(&item, "name"), json_member(&item, "size")
				if name == nil || size == nil || len(item.members) != 2 || name.kind != .String || size.kind != .Number do return nil, false
				bytes := count_parse(size.text, MAX_FILE_MB * 1024 * 1024) or_return
				append(&files, File_Info{name.text, i64(bytes)})
			case: return nil, false
			}
		}
		if len(texts) > 0 && len(files) > 0 do return nil, false
		if len(files) > 0 do return files[:], true
		return texts[:], true
	}
	return nil, false
}

// check_submission holds a submission to the script's rules. With `secret_values` nil only the
// presence of a secret is checked, as on the Hub, which never sees one.
check_submission :: proc(inputs: []Input, text: string, secret_values: [][2]string, allocator := context.allocator) -> (values: []Submitted, problem: Value_Error, ok: bool) {
	given, names, shape, parsed := parse_submission(inputs, text, allocator)
	if !parsed do return nil, shape, false
	all := make([dynamic]Submitted, allocator)
	append(&all, ..given)
	for name in names {
		value := "set"
		if secret_values != nil {
			value = ""
			for pair in secret_values do if pair[0] == name do value = pair[1]
		}
		append(&all, Submitted{name, value})
	}
	errors, valid := check_values(inputs, all[:], allocator)
	if valid do return given, {}, true
	if len(errors) == 0 do return nil, {"", "Not enough memory to check the inputs."}, false
	return nil, errors[0], false
}
