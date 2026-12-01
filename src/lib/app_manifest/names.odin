package app_manifest

import "core:strconv"
import "core:strings"
import "core:unicode/utf8"

// Grammar checks. Each takes untrusted text and returns only a verdict, so callers decide what
// may be echoed.

// name_valid accepts a process, role or volume name: a-z first, then a-z, 0-9 and inner dashes.
// Underscores are excluded so a process name maps to exactly one NINJY_SVC_<NAME> variable.
name_valid :: proc(name: string) -> bool {
	if len(name) == 0 || len(name) > NAME_MAX_BYTES do return false
	for i in 0 ..< len(name) {
		switch name[i] {
		case 'a' ..= 'z':
		case '0' ..= '9': if i == 0 do return false
		case '-': if i == 0 || i == len(name) - 1 do return false
		case: return false
		}
	}
	return true
}

// input_name_valid accepts a script input name: a-z first, then a-z, 0-9 and underscores.
input_name_valid :: proc(name: string) -> bool {
	if len(name) == 0 || len(name) > NAME_MAX_BYTES do return false
	for i in 0 ..< len(name) {
		switch name[i] {
		case 'a' ..= 'z':
		case '0' ..= '9', '_': if i == 0 do return false
		case: return false
		}
	}
	return true
}

// env_name_valid accepts a portable upper-case environment variable name.
env_name_valid :: proc(name: string) -> bool {
	if len(name) == 0 || len(name) > NAME_MAX_BYTES do return false
	for i in 0 ..< len(name) {
		switch name[i] {
		case 'A' ..= 'Z':
		case '0' ..= '9', '_': if i == 0 do return false
		case: return false
		}
	}
	return true
}

@(private, rodata)
RESERVED_ENV_NAMES := [?]string{"PORT", "PATH", "HOME", "USER", "LOGNAME", "SHELL", "PWD", "TMPDIR", "IFS", "ENV", "BASH_ENV"}
@(private, rodata)
RESERVED_ENV_PREFIXES := [?]string{"NINJY_", "HEIMDALL_", "HAM_", "LD_", "DYLD_", "XDG_"}

// env_name_reserved reports names set by the platform or the host. A manifest may not claim them.
env_name_reserved :: proc(name: string) -> bool {
	for reserved in RESERVED_ENV_NAMES do if name == reserved do return true
	for prefix in RESERVED_ENV_PREFIXES do if strings.has_prefix(name, prefix) do return true
	return false
}

// has_control reports control characters (C0, DEL, C1) and the invisible characters that
// reorder or break displayed text.
has_control :: proc(text: string, allow_lines := false) -> bool {
	for r in text {
		switch r {
		case '\n', '\r', '\t': if !allow_lines do return true
		case 0 ..= 0x08, 0x0b, 0x0c, 0x0e ..= 0x1f, 0x7f ..= 0x9f: return true
		case 0x2028, 0x2029, 0x202a ..= 0x202e, 0x2066 ..= 0x2069, 0xfeff: return true
		}
	}
	return false
}

// path_problem explains why a value that becomes a path component is unsafe, or returns "".
path_problem :: proc(value: string) -> string {
	if value == "" do return "must not be empty"
	if !utf8.valid_string(value) do return "must be valid UTF-8"
	if has_control(value) do return "must not contain control characters"
	if value[0] == '/' || value[0] == '\\' || value[0] == '~' do return "must not be an absolute path"
	if len(value) >= 2 && value[1] == ':' do return "must not be an absolute path"
	if value == "." || strings.contains(value, "..") do return "must not contain '..'"
	if strings.contains_any(value, "/\\") do return "must be a plain name without path separators"
	return ""
}

// file_name_valid accepts one plain file name. Dots inside a name are fine; path parts are not.
file_name_valid :: proc(name: string) -> bool {
	if len(name) == 0 || len(name) > FILE_NAME_MAX_BYTES || name == "." || name == ".." do return false
	return utf8.valid_string(name) && !has_control(name) && !strings.contains_any(name, "/\\")
}

// url_path_problem checks a health path: an origin-relative URL path, never a URL or a file path.
url_path_problem :: proc(value: string) -> string {
	if value == "" || value[0] != '/' do return "must be a URL path that starts with '/'"
	if len(value) > URL_PATH_MAX_BYTES do return "is too long"
	if len(value) > 1 && value[1] == '/' do return "must start with a single '/'"
	if strings.contains(value, "..") do return "must not contain '..'"
	for i in 0 ..< len(value) {
		switch value[i] {
		case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9', '/', '-', '_', '.', '~', '?', '=', '&', ',', ':', '@', '+':
		case 0 ..= 0x1f, 0x7f: return "must not contain control characters"
		case: return "may only use letters, digits and / - _ . ~ ? = & , : @ +"
		}
	}
	return ""
}

// date_valid accepts a real calendar date written YYYY-MM-DD.
date_valid :: proc(text: string) -> bool {
	if len(text) != 10 || text[4] != '-' || text[7] != '-' do return false
	for i in 0 ..< len(text) {
		if i == 4 || i == 7 do continue
		if text[i] < '0' || text[i] > '9' do return false
	}
	year := int(text[0] - '0') * 1000 + int(text[1] - '0') * 100 + int(text[2] - '0') * 10 + int(text[3] - '0')
	month := int(text[5] - '0') * 10 + int(text[6] - '0')
	day := int(text[8] - '0') * 10 + int(text[9] - '0')
	if year < 1 || month < 1 || month > 12 || day < 1 do return false
	days := [12]int{31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31}
	limit := days[month - 1]
	if month == 2 && year % 4 == 0 && (year % 100 != 0 || year % 400 == 0) do limit = 29
	return day <= limit
}

// extension_valid accepts a lower-case file suffix such as ".png" or ".tar.gz".
extension_valid :: proc(text: string) -> bool {
	if len(text) < 2 || len(text) > EXTENSION_MAX_BYTES || text[0] != '.' do return false
	for i in 1 ..< len(text) {
		switch text[i] {
		case 'a' ..= 'z', '0' ..= '9':
		case '.': if text[i - 1] == '.' || i == len(text) - 1 do return false
		case: return false
		}
	}
	return true
}

// number_lexeme_valid accepts exactly the JSON number grammar.
number_lexeme_valid :: proc(text: string) -> bool {
	digits :: proc(text: string, at: int) -> int {
		i := at
		for i < len(text) && text[i] >= '0' && text[i] <= '9' do i += 1
		return i
	}
	i := 0
	if i < len(text) && text[i] == '-' do i += 1
	whole := digits(text, i)
	if whole == i || (text[i] == '0' && whole > i + 1) do return false
	i = whole
	if i < len(text) && text[i] == '.' {
		end := digits(text, i + 1)
		if end == i + 1 do return false
		i = end
	}
	if i < len(text) && (text[i] == 'e' || text[i] == 'E') {
		i += 1
		if i < len(text) && (text[i] == '+' || text[i] == '-') do i += 1
		end := digits(text, i)
		if end == i do return false
		i = end
	}
	return i == len(text)
}

// number_parse reads a bounded decimal number. Values past NUMBER_MAX are refused, so neither
// infinity nor integers a double cannot hold exactly get through.
number_parse :: proc(text: string) -> (value: f64, ok: bool) {
	if len(text) > NUMBER_MAX_BYTES || !number_lexeme_valid(text) do return 0, false
	value, ok = strconv.parse_f64(text)
	if !ok || !(value >= -NUMBER_MAX && value <= NUMBER_MAX) do return 0, false
	return value, true
}

// count_parse reads an unsigned decimal integer in 0..=limit, checking before it multiplies.
count_parse :: proc(text: string, limit: int) -> (value: int, ok: bool) {
	if len(text) == 0 || (len(text) > 1 && text[0] == '0') do return 0, false
	for i in 0 ..< len(text) {
		if text[i] < '0' || text[i] > '9' do return 0, false
		digit := int(text[i] - '0')
		if value > (limit - digit) / 10 do return 0, false
		value = value * 10 + digit
	}
	return value, true
}

// utf16_length counts as the browser form does, so both sides agree on length limits.
utf16_length :: proc(text: string) -> (count: int) {
	for r in text do count += 2 if r > 0xffff else 1
	return
}
