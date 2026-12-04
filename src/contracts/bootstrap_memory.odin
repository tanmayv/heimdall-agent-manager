package contracts

// Zero means inherit. Agent overrides take precedence over template defaults.
BOOTSTRAP_MEMORY_DEFAULT_BYTES :: 12_000
BOOTSTRAP_MEMORY_MIN_BYTES :: 21 // len("# Applicable Memories")

bootstrap_memory_budget_valid :: proc(bytes: int) -> bool {
	return bytes == 0 || bytes >= BOOTSTRAP_MEMORY_MIN_BYTES
}

// Content-addressed entries_hash blob in a MEMORY_MD manifest file. Titles
// and bodies remain vault envelopes on the Hub. The Bridge renders Markdown.
Bootstrap_Memory_Blob :: struct {
	agent_id: string,
	agent_budget_bytes: int,
	template_budget_bytes: int,
	entries: []Bootstrap_Memory_Entry,
}

Bootstrap_Memory_Entry :: struct {
	id, title, body, created_at: string,
	habit: bool,
	agent, project, template, bridge: bool,
}
