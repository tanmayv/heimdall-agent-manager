package app_manifest

import "core:fmt"
import "core:math"
import "core:mem"
import "core:strings"
import "core:unicode/utf8"

// Checking submitted values.
//
// Messages are built only from the manifest's own text and limits. A submitted value, file name
// or unknown field name never appears in one, so an error is safe to log, store and show even
// when someone types a secret into the wrong field.

File_Info :: struct {
	name:       string,
	size_bytes: i64,
}

// Input_Value is what a form holds. Numbers and dates are text, as typed.
Input_Value :: union {
	string,
	bool,
	[]string,
	[]File_Info,
}

Submitted :: struct {
	name:  string,
	value: Input_Value,
}

// Value_Error is one problem. `input` is "" when it concerns the submission as a whole.
Value_Error :: struct {
	input:   string,
	message: string,
}

value_errors_destroy :: proc(errors: []Value_Error, allocator := context.allocator) {
	for err in errors {
		delete(err.input, allocator)
		delete(err.message, allocator)
	}
	delete(errors, allocator)
}

// check_values holds a submission to a script's inputs. Defaults are not filled in: the caller
// submits what the form held, and a missing value counts as empty. `ok` alone decides; it is
// false even if memory ran out before an error could be recorded.
check_values :: proc(inputs: []Input, submitted: []Submitted, allocator := context.allocator) -> (errors: []Value_Error, ok: bool) {
	list := make([dynamic]Value_Error, allocator)
	ok = true
	add :: proc(list: ^[dynamic]Value_Error, ok: ^bool, input, message: string, allocator: mem.Allocator) {
		ok^ = false
		entry := Value_Error{strings.clone(input, allocator), message}
		if _, err := append(list, entry); err != nil {
			delete(entry.input, allocator)
			delete(entry.message, allocator)
		}
	}
	if len(submitted) > MAX_INPUTS {
		add(&list, &ok, "", fmt.aprintf("More than %d values were submitted.", MAX_INPUTS, allocator = allocator), allocator)
		return list[:], ok
	}
	for entry, i in submitted {
		known := false
		for input in inputs do if input.name == entry.name do known = true
		if !known {
			add(&list, &ok, "", fmt.aprintf("Submitted value %d is not one of this script's inputs.", i + 1, allocator = allocator), allocator)
			continue
		}
		for earlier in submitted[:i] do if earlier.name == entry.name {
			add(&list, &ok, entry.name, strings.clone("This value was submitted twice.", allocator), allocator)
			break
		}
	}
	for &input in inputs {
		value: Input_Value
		for entry in submitted do if entry.name == input.name {
			value = entry.value
			break
		}
		problem := check_value(&input, value, allocator)
		if problem.reason != .None do add(&list, &ok, input.name, problem_message(&input, problem, allocator), allocator)
	}
	shrink(&list)
	return list[:], ok
}

@(private)
Reason :: enum {
	None, Wrong_Type, Required, Too_Large, Bad_Text, Too_Short, Too_Long, Pattern,
	Not_Number, Below, Above, Step, Not_Date, Early, Late, Not_Option, Option_Twice,
	Too_Many_Files, File_Name, File_Twice, File_Type, File_Size, Memory,
}

// Problem holds no text from the value, only a reason and a position.
@(private)
Problem :: struct {
	reason: Reason,
	index:  int,
}

@(private)
check_value :: proc(def: ^Input, value: Input_Value, allocator: mem.Allocator) -> Problem {
	if value == nil do return {reason = .Required} if def.required && def.type != .Toggle else {}
	switch def.type {
	case .Toggle:
		if _, is_bool := value.(bool); !is_bool do return {reason = .Wrong_Type}
		return {}
	case .Multi_Choice:
		chosen, is_list := value.([]string)
		if !is_list do return {reason = .Wrong_Type}
		if len(chosen) == 0 do return {reason = .Required} if def.required else {}
		return check_chosen(def, chosen)
	case .File:
		files, is_files := value.([]File_Info)
		if !is_files do return {reason = .Wrong_Type}
		if len(files) == 0 do return {reason = .Required} if def.required else {}
		return check_files(def, files)
	case .Text, .Long_Text, .Number, .Choice, .Date, .Secret:
		text, is_text := value.(string)
		if !is_text do return {reason = .Wrong_Type}
		if text == "" do return {reason = .Required} if def.required else {}
		if len(text) > VALUE_MAX_BYTES do return {reason = .Too_Large}
		if !utf8.valid_string(text) || strings.index_byte(text, 0) >= 0 do return {reason = .Bad_Text}
		// Whitespace is content: only the required check trims.
		if def.required && strings.trim_space(text) == "" do return {reason = .Required}
		return check_text(def, text, allocator)
	}
	return {reason = .Wrong_Type}
}

@(private)
check_text :: proc(def: ^Input, text: string, allocator: mem.Allocator) -> Problem {
	#partial switch def.type {
	case .Text, .Long_Text:
		if has_control(text, allow_lines = def.type == .Long_Text) do return {reason = .Bad_Text}
		length := utf16_length(text)
		if low, has := def.min_length.?; has && length < low do return {reason = .Too_Short}
		if high, has := def.max_length.?; has && length > high do return {reason = .Too_Long}
		if def.pattern == "" do return {}
		pattern: Pattern
		if !pattern_parse(def.pattern, &pattern) do return {reason = .Pattern}
		matched, ok := pattern_matches(&pattern, text, allocator)
		if !ok do return {reason = .Memory}
		if !matched do return {reason = .Pattern}
	case .Number:
		n, ok := number_parse(text)
		if !ok do return {reason = .Not_Number}
		low, has_low := def.min.?
		if has_low && n < low do return {reason = .Below}
		if high, has := def.max.?; has && n > high do return {reason = .Above}
		if step, has := def.step.?; has {
			steps := (n - (low if has_low else 0)) / step
			if math.abs(steps - math.round(steps)) > 1e-6 do return {reason = .Step}
		}
	case .Choice:
		for option in def.options do if option == text do return {}
		return {reason = .Not_Option}
	case .Date:
		if !date_valid(text) do return {reason = .Not_Date}
		if def.min_date != "" && text < def.min_date do return {reason = .Early}
		if def.max_date != "" && text > def.max_date do return {reason = .Late}
	}
	return {}
}

@(private)
check_chosen :: proc(def: ^Input, chosen: []string) -> Problem {
	if len(chosen) > len(def.options) do return {reason = .Not_Option}
	for choice, i in chosen {
		known := false
		for option in def.options do if option == choice do known = true
		if !known do return {reason = .Not_Option}
		for earlier in chosen[:i] do if earlier == choice do return {reason = .Option_Twice}
	}
	return {}
}

@(private)
check_files :: proc(def: ^Input, files: []File_Info) -> Problem {
	if len(files) > (def.max_files.? or_else MAX_FILES) do return {reason = .Too_Many_Files}
	limit := i64(def.max_size_mb.? or_else MAX_FILE_MB) * 1024 * 1024
	for file, i in files {
		if !file_name_valid(file.name) do return {.File_Name, i}
		// Same name in any case would overwrite the other file in the run's folder.
		for earlier in files[:i] do if strings.equal_fold(earlier.name, file.name) do return {.File_Twice, i}
		accepted := len(def.accept) == 0
		for suffix in def.accept do if has_suffix_fold(file.name, suffix) do accepted = true
		if !accepted do return {.File_Type, i}
		if file.size_bytes < 0 || file.size_bytes > limit do return {.File_Size, i}
	}
	return {}
}

@(private)
has_suffix_fold :: proc(text, suffix: string) -> bool {
	return len(text) >= len(suffix) && strings.equal_fold(text[len(text) - len(suffix):], suffix)
}

// problem_message renders a problem from the definition alone.
@(private)
problem_message :: proc(def: ^Input, problem: Problem, allocator: mem.Allocator) -> string {
	space := " " if def.unit != "" else ""
	text: string
	switch problem.reason {
	case .None:
	case .Wrong_Type: text = "This is the wrong kind of value."
	case .Required:
		#partial switch def.type {
		case .File: text = "Choose at least one file."
		case .Multi_Choice: text = "Choose at least one option."
		case .Choice: text = "Choose an option."
		case: return fmt.aprintf("%s is required.", def.label, allocator = allocator)
		}
	case .Too_Large: return fmt.aprintf("Use at most %d bytes.", VALUE_MAX_BYTES, allocator = allocator)
	case .Bad_Text: text = "Contains characters that are not allowed."
	case .Too_Short: return fmt.aprintf("Use at least %d characters.", def.min_length.? or_else 0, allocator = allocator)
	case .Too_Long: return fmt.aprintf("Use at most %d characters.", def.max_length.? or_else 0, allocator = allocator)
	case .Pattern: text = def.pattern_hint if def.pattern_hint != "" else "Not in the expected format."
	case .Not_Number: text = "Enter a number."
	case .Below: return fmt.aprintf("Must be at least %v%s%s.", def.min.? or_else 0, space, def.unit, allocator = allocator)
	case .Above: return fmt.aprintf("Must be at most %v%s%s.", def.max.? or_else 0, space, def.unit, allocator = allocator)
	case .Step: return fmt.aprintf("Must go up in steps of %v%s%s from %v.", def.step.? or_else 0, space, def.unit, def.min.? or_else 0, allocator = allocator)
	case .Not_Date: text = "Enter a real date."
	case .Early: return fmt.aprintf("Must be %s or later.", def.min_date, allocator = allocator)
	case .Late: return fmt.aprintf("Must be %s or earlier.", def.max_date, allocator = allocator)
	case .Not_Option: text = "Choose from the options."
	case .Option_Twice: text = "An option is chosen twice."
	case .Too_Many_Files: return fmt.aprintf("Choose at most %d file(s).", def.max_files.? or_else MAX_FILES, allocator = allocator)
	case .File_Name: return fmt.aprintf("File %d does not have a usable name.", problem.index + 1, allocator = allocator)
	case .File_Twice: return fmt.aprintf("File %d has the same name as another file.", problem.index + 1, allocator = allocator)
	case .File_Type:
		list, _ := strings.join(def.accept, ", ", allocator)
		defer delete(list, allocator)
		return fmt.aprintf("File %d is not an accepted type (%s).", problem.index + 1, list, allocator = allocator)
	case .File_Size: return fmt.aprintf("File %d is larger than %d MB.", problem.index + 1, def.max_size_mb.? or_else MAX_FILE_MB, allocator = allocator)
	case .Memory: text = "Not enough memory to check this value."
	}
	return strings.clone(text, allocator)
}
