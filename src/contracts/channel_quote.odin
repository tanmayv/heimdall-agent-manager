package contracts

import "core:strings"

CHANNEL_QUOTE_PREVIEW_RUNES :: 240

// Open the authenticated original locally, then bound its preview at a rune
// boundary. No provider-supplied text, encryption tokens, or HTML is needed.
channel_quote_preview :: proc(body: string, allocator := context.temp_allocator) -> string {
	text := strings.trim_space(body)
	n := 0
	for _, at in text {
		if n==CHANNEL_QUOTE_PREVIEW_RUNES do return strings.concatenate({text[:at],"…"},allocator)
		n+=1
	}
	return strings.clone(text,allocator)
}
