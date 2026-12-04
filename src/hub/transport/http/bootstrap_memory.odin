package http

import "core:encoding/json"

// A missing setting leaves PATCH unchanged; zero is an explicit reset.
// A present non-integer is marked invalid rather than silently resetting it.
memory_budget_from_body :: proc(body: string) -> (int, bool) {
	obj: json.Object
	if json.unmarshal_string(body, &obj, allocator = context.temp_allocator) != nil do return -1, true
	raw, present := obj["memory_budget_bytes"]
	if !present do return 0, false
	value, ok := raw.(json.Integer)
	if !ok || i64(int(value)) != i64(value) do return -1, true
	return int(value), true
}
