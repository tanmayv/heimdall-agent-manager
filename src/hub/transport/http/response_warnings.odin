package http

import "core:strings"

// with_response_warnings appends `"warnings":[items…]` (each item raw JSON) to
// a JSON object response body. "" leaves the body unchanged.
with_response_warnings :: proc(data: string, items: ..string) -> string {
	body := strings.trim_space(data)
	if len(items) == 0 || len(body) < 2 || body[len(body) - 1] != '}' do return data
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, body[:len(body) - 1])
	if strings.trim_space(body[1:len(body) - 1]) != "" do strings.write_byte(&b, ',')
	strings.write_string(&b, `"warnings":[`)
	written := 0
	for it in items {
		if strings.trim_space(it) == "" do continue
		if written > 0 do strings.write_byte(&b, ',')
		strings.write_string(&b, it)
		written += 1
	}
	if written == 0 do return data
	strings.write_string(&b, "]}")
	return strings.to_string(b)
}
