package app

import "core:strings"

// A stored result answered again for an identical request. A repeated create adds
// replayed: true, because its changed still tells the first call's outcome; the
// receipt itself and every other tool's result stay as they are.
mcp_replay :: proc(tool,stored:string)->string {
	if !strings.has_suffix(tool,".create") || len(stored)<3 || !strings.has_suffix(stored,"}") do return stored
	return strings.concatenate({stored[:len(stored)-1],`,"replayed":true}`},context.temp_allocator)
}
