package app_manifest

import "core:fmt"
import "core:mem"
import "core:strings"
import "core:testing"

@(private = "file")
message_of :: proc(def: Input, value: Input_Value) -> string {
	def := def
	if def.name == "" do def.name = "f"
	if def.label == "" do def.label = "Field"
	errors, ok := check_values({def}, {{def.name, value}})
	defer value_errors_destroy(errors)
	if ok != (len(errors) == 0) do return "ok and errors disagree"
	return strings.clone(errors[0].message, context.temp_allocator) if !ok else ""
}

@(test)
test_values_match_the_form :: proc(t: ^testing.T) {
	Case :: struct {def: Input, value: Input_Value, message: string}
	options := []string{"a", "b"}
	cases := []Case{
		{{type = .Text, required = true}, "x", ""},
		{{type = .Text, required = true}, "", "Field is required."},
		{{type = .Text, required = true}, "  ", "Field is required."},
		{{type = .Text}, "", ""},
		{{type = .Text}, "a\nb", "Contains characters that are not allowed."},
		{{type = .Text}, "a\xff", "Contains characters that are not allowed."},
		{{type = .Text}, true, "This is the wrong kind of value."},
		{{type = .Text, min_length = 3}, "  ", "Use at least 3 characters."},
		{{type = .Text, max_length = 2}, "abc", "Use at most 2 characters."},
		{{type = .Text, max_length = 1}, "😀", "Use at most 1 characters."}, // two UTF-16 units
		{{type = .Text, pattern = "[a-z]+"}, "abc", ""},
		{{type = .Text, pattern = "[a-z]+"}, "ab1", "Not in the expected format."},
		{{type = .Text, pattern = "[a-z]+", pattern_hint = "Letters."}, "ab1", "Letters."},
		{{type = .Long_Text}, "a\n\tb", ""},
		{{type = .Long_Text}, "a\x00b", "Contains characters that are not allowed."},
		{{type = .Number}, "12", ""},
		{{type = .Number}, "-1.5e2", ""},
		{{type = .Number}, "0x10", "Enter a number."},
		{{type = .Number}, "nan", "Enter a number."},
		{{type = .Number}, "inf", "Enter a number."},
		{{type = .Number}, "1e999", "Enter a number."},
		{{type = .Number}, "1 2", "Enter a number."},
		{{type = .Number, min = 100, unit = "px"}, "99", "Must be at least 100 px."},
		{{type = .Number, max = 100}, "101", "Must be at most 100."},
		{{type = .Number, min = 100, step = 10}, "110", ""},
		{{type = .Number, min = 100, step = 10}, "105", "Must go up in steps of 10 from 100."},
		{{type = .Number, min = 0, step = 0.1}, "0.3", ""},
		{{type = .Choice, options = options}, "a", ""},
		{{type = .Choice, options = options}, "c", "Choose from the options."},
		{{type = .Choice, options = options, required = true}, "", "Choose an option."},
		{{type = .Multi_Choice, options = options}, []string{"a", "b"}, ""},
		{{type = .Multi_Choice, options = options}, []string{"c"}, "Choose from the options."},
		{{type = .Multi_Choice, options = options}, []string{"a", "a"}, "An option is chosen twice."},
		{{type = .Multi_Choice, options = options}, []string{"a", "b", "a"}, "Choose from the options."},
		{{type = .Multi_Choice, options = options}, "a", "This is the wrong kind of value."},
		{{type = .Multi_Choice, options = options, required = true}, []string{}, "Choose at least one option."},
		{{type = .Toggle, required = true}, false, ""},
		{{type = .Toggle}, "true", "This is the wrong kind of value."},
		{{type = .Date}, "2028-02-29", ""},
		{{type = .Date}, "2026-02-31", "Enter a real date."},
		{{type = .Date}, "2026-2-1", "Enter a real date."},
		{{type = .Date, min_date = "2026-01-02"}, "2026-01-01", "Must be 2026-01-02 or later."},
		{{type = .Date, max_date = "2026-01-02"}, "2026-01-03", "Must be 2026-01-02 or earlier."},
		{{type = .File, required = true}, []File_Info{}, "Choose at least one file."},
		{{type = .File, accept = {".jpg"}}, []File_Info{{"A.JPG", 5}}, ""},
		{{type = .File, accept = {".jpg", ".png"}}, []File_Info{{"a.gif", 5}}, "File 1 is not an accepted type (.jpg, .png)."},
		{{type = .File, max_files = 1}, []File_Info{{"a", 1}, {"b", 1}}, "Choose at most 1 file(s)."},
		{{type = .File, max_size_mb = 1}, []File_Info{{"a", 1024 * 1024}}, ""},
		{{type = .File, max_size_mb = 1}, []File_Info{{"a", 1024 * 1024 + 1}}, "File 1 is larger than 1 MB."},
		{{type = .File}, []File_Info{{"a", -1}}, "File 1 is larger than 1024 MB."},
		{{type = .File}, []File_Info{{"a", 1}, {"A", 1}}, "File 2 has the same name as another file."},
		{{type = .File}, []File_Info{{"../a", 1}}, "File 1 does not have a usable name."},
		{{type = .File}, []File_Info{{"/etc/passwd", 1}}, "File 1 does not have a usable name."},
		{{type = .File}, []File_Info{{"..", 1}}, "File 1 does not have a usable name."},
		{{type = .File}, []File_Info{{"a\nb", 1}}, "File 1 does not have a usable name."},
		{{type = .File}, []File_Info{{"", 1}}, "File 1 does not have a usable name."},
		{{type = .Secret, required = true}, "", "Field is required."},
		{{type = .Secret, required = true}, nil, "Field is required."},
		{{type = .Secret}, "line1\nline2", ""},
		{{type = .Secret}, "a\x00b", "Contains characters that are not allowed."},
		{{type = .Secret}, nil, ""},
	}
	for c, i in cases {
		got := message_of(c.def, c.value)
		testing.expectf(t, got == c.message, "case %d (%v): %q, wanted %q", i, c.def.type, got, c.message)
	}
	big := strings.repeat("x", VALUE_MAX_BYTES + 1, context.temp_allocator)
	testing.expect_value(t, message_of({type = .Text}, big), "Use at most 32768 bytes.")
	testing.expect_value(t, message_of({type = .Secret}, big), "Use at most 32768 bytes.")
}

@(test)
test_submission_as_a_whole :: proc(t: ^testing.T) {
	inputs := []Input{{name = "a", label = "A", type = .Text, required = true}, {name = "b", label = "B", type = .Toggle}}
	errors, ok := check_values(inputs, {{"a", "x"}})
	testing.expect(t, ok && len(errors) == 0)
	value_errors_destroy(errors)

	errors, ok = check_values(inputs, {{"b", true}})
	testing.expect(t, !ok && len(errors) == 1 && errors[0].input == "a" && errors[0].message == "A is required.")
	value_errors_destroy(errors)

	errors, ok = check_values(inputs, {{"a", "x"}, {"a", "y"}})
	testing.expect(t, !ok && len(errors) == 1 && errors[0].input == "a" && strings.contains(errors[0].message, "twice"))
	value_errors_destroy(errors)

	many := make([]Submitted, MAX_INPUTS + 1)
	defer delete(many)
	errors, ok = check_values(inputs, many)
	testing.expect(t, !ok && len(errors) == 1 && errors[0].input == "")
	value_errors_destroy(errors)
}

@(test)
test_errors_never_carry_submitted_text :: proc(t: ^testing.T) {
	marker :: "hunter2"
	inputs := []Input{
		{name = "token", label = "Token", type = .Secret, required = true},
		{name = "text", label = "Text", type = .Text, max_length = 2, pattern = "x"},
		{name = "number", label = "Number", type = .Number},
		{name = "choice", label = "Choice", type = .Choice, options = {"a"}},
		{name = "many", label = "Many", type = .Multi_Choice, options = {"a"}},
		{name = "date", label = "Date", type = .Date},
		{name = "file", label = "File", type = .File, accept = {".png"}},
		{name = "toggle", label = "Toggle", type = .Toggle},
	}
	errors, ok := check_values(inputs, {
		{"token", marker + "\x00"}, {"text", marker}, {"number", marker}, {"choice", marker},
		{"many", []string{marker}}, {"date", marker}, {"file", []File_Info{{marker, 1}}}, {"toggle", marker},
		{marker, marker}, // a secret typed as a field name
		{"token", marker},
	})
	defer value_errors_destroy(errors)
	testing.expect(t, !ok)
	testing.expect_value(t, len(errors), len(inputs) + 2)
	for err in errors {
		testing.expectf(t, !strings.contains(err.message, marker), "%s: %s", err.input, err.message)
		testing.expect(t, !strings.contains(err.input, marker))
	}
}

@(test)
test_patterns :: proc(t: ^testing.T) {
	Case :: struct {pattern, text: string, want: bool}
	cases := []Case{
		{"[a-zA-Z0-9_-]*", "web-1_A", true}, {"[a-zA-Z0-9_-]*", "a b", false},
		{"a?b+c*", "bb", true}, {"a?b+c*", "ac", false},
		{"\\d{4}-\\d{2}", "2026-12", true}, {"\\d{4}-\\d{2}", "2026-1", false},
		{"a{2,3}", "a", false}, {"a{2,3}", "aaa", true}, {"a{2,3}", "aaaa", false}, {"a{2,}", "aaaaa", true}, {"a{0}b", "b", true},
		{".*x.*", "aaxbb", true}, {".*x.*", "aabb", false}, {".", "\u2028", false}, {"..", "😀", true}, {".", "😀", false},
		{"[^/]+", "é", true}, {"[^/]+", "a/b", false}, {"\\w+", "é", false}, {"\\W", "é", true}, {"[\\D]", "5", false},
		{"[\\]\\-]+", "]-", true}, {"\\.\\*", ".*", true}, {"[a-]+", "a-a", true}, {"a+a+a+", "aa", false}, {"a*a*a*b", "aaaa", false},
	}
	for c in cases {
		pattern: Pattern
		if !testing.expectf(t, pattern_parse(c.pattern, &pattern), "refused %q", c.pattern) do continue
		got, ok := pattern_matches(&pattern, c.text, context.allocator)
		testing.expectf(t, ok && got == c.want, "%q on %q: %v", c.pattern, c.text, got)
	}
	for bad in ([]string{
		"", "(a)", "a|b", "^a", "a$", "*a", "a**", "a+?", "a{", "a{}", "a{,3}", "a{3,2}", "a{1001}", "a{99999999999999999999}",
		"a{1,2,3}", "[", "[]", "[^]", "[a", "[[a]", "[z-a]", "[\\d-z]", "[a-\\d]", "[a-[]", "\\", "[\\", "[a-\\", "\\b", "\\1", "\\s", "\\x41", "a]", "a}", "é", "[é]", "[a-é]", "[\\é]", "\\é", "a{é}", "[\xff]", "#\n",
	}) {
		pattern: Pattern
		testing.expectf(t, !pattern_parse(bad, &pattern), "accepted %q", bad)
	}
	pattern: Pattern
	testing.expect(t, !pattern_parse(strings.repeat("a", PATTERN_MAX_ITEMS + 1, context.temp_allocator), &pattern))
	// The classic exponential case stays cheap: 64 items over the longest value.
	testing.expect(t, pattern_parse(strings.repeat("a*", PATTERN_MAX_ITEMS, context.temp_allocator), &pattern))
	long := strings.concatenate({strings.repeat("a", VALUE_MAX_BYTES - 1, context.temp_allocator), "b"}, context.temp_allocator)
	matched, ok := pattern_matches(&pattern, long, context.allocator)
	testing.expect(t, ok && !matched)
}

// Running out of memory must refuse, at every allocation, and never leak.
@(test)
test_out_of_memory_fails_closed :: proc(t: ^testing.T) {
	Limited :: struct {backing: mem.Allocator, left: int}
	limited_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
		l := (^Limited)(data)
		#partial switch mode {
		case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
			if l.left <= 0 do return nil, .Out_Of_Memory
			l.left -= 1
		}
		return l.backing.procedure(l.backing.data, mode, size, alignment, old, old_size, loc)
	}
	text := `{"version":1,"name":"N","volumes":{"v":{"shared":true}},"processes":{"p":{"run":"x","role":"w","volumes":{"v":"V"}}},"scripts":{"a":{"run":"x","role":"w","needs":["p"],"volumes":{"v":"V"},"inputs":[{"name":"f","label":"F","type":"choice","options":["a","b"]}]}}}`
	for budget in 0 ..< 12 {
		l := Limited{context.allocator, budget}
		m, err, ok := parse(text, mem.Allocator{limited_proc, &l})
		if ok {
			testing.expect(t, m.name == "N" && len(m.scripts) == 1 && len(m.scripts[0].inputs) == 1 && len(m.scripts[0].inputs[0].options) == 2)
			manifest_destroy(&m)
		} else {
			error_destroy(err)
		}
	}
	inputs := []Input{{name = "a", label = "A", type = .Text, pattern = "x+"}}
	for budget in 0 ..< 12 {
		l := Limited{context.allocator, budget}
		allocator := mem.Allocator{limited_proc, &l}
		errors, ok := check_values(inputs, {{"a", fmt.tprint("yyy")}}, allocator)
		testing.expect(t, !ok)
		value_errors_destroy(errors, allocator)
	}
}
