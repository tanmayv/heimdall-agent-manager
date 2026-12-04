package contracts

import "core:strings"

MEMORY_USAGE_BATCH_MAX :: 256
MEMORY_USAGE_PATH :: "/api/v1/bridge/memory-usage"
MEMORY_ARCHIVE_DEFAULT_DAYS :: 90

// One successful operation reports its counts without content or query text.
// Use Retrieved for results actually returned by recall or inserted into prior
// work, not candidates. Use Delivered for full entries written into MEMORY.md.
Memory_Usage_Kind :: enum { Delivered, Retrieved, Cited }
Memory_Usage_Delta :: struct {
	memory_id: string,
	delivered, retrieved, cited: i64,
}
Memory_Usage_Report :: struct {
	deltas: []Memory_Usage_Delta,
}

memory_usage_id_byte :: proc(c: byte) -> bool {
	return c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c >= '0' && c <= '9' || c == '_' || c == '-'
}

memory_usage_id_valid :: proc(id: string) -> bool {
	if len(id) < 5 || len(id) > 128 || !strings.has_prefix(id, "mem_") do return false
	for c in transmute([]byte)id do if !memory_usage_id_byte(c) do return false
	return true
}

MEMORY_ARCHIVE_SUGGESTIONS_PATH :: "/api/v1/bridge/memory-archive-suggestions"
Memory_Archive_Metadata :: struct {
	memory_id, status, created_at, updated_at: string,
	retrieved, cited: i64,
}
Memory_Archive_Page :: struct {
	memories: []Memory_Archive_Metadata,
	next_id: string,
}
Memory_Archive_Suggestions :: struct {
	memories: []Memory_Archive_Metadata,
}

// Lease write receipt. These are the byte extents in the request that survived
// the committed write, never handoff text or IDs derived on the Hub. Details
// live only in the stored facet and exclude the overwritten nested summary.
Memory_Citation_Receipt :: struct {
	summary_bytes: int,
	summary_trimmed: bool,
	details_saved: bool,
	// -1 means no string extent (none, or verbatim non-string next_steps).
	next_steps_bytes: int,
}
