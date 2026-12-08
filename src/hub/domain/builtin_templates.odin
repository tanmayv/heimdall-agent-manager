package domain

import contracts "odin_test:contracts"

// Built-in template bodies are compiled into contracts (src/templates/*.md via
// contracts.agent_scaffold_builtin_template), the single source of truth for
// built-in template content: the template API and the bootstrap AGENTS.md both
// resolve built-in IDs there, so stale rows seeded into the templates table by
// older migrations (032) never shadow an edited .md file, and the bridge renders
// the same persona/instructions from its own copy (F11).
TEMPLATE_MD_COORDINATOR :: contracts.AGENT_TEMPLATE_MD_COORDINATOR
TEMPLATE_MD_WORKER :: contracts.AGENT_TEMPLATE_MD_WORKER
TEMPLATE_MD_REVIEWER :: contracts.AGENT_TEMPLATE_MD_REVIEWER
TEMPLATE_MD_SOLOIST :: contracts.AGENT_TEMPLATE_MD_SOLOIST
TEMPLATE_BOT_OPERATIONS :: contracts.AGENT_TEMPLATE_MD_BOT_OPERATIONS
TEMPLATE_MD_BOT :: contracts.AGENT_TEMPLATE_MD_BOT
TEMPLATE_MD_BOT_WEB :: contracts.AGENT_TEMPLATE_MD_BOT_WEB
TEMPLATE_MD_EMPTY :: contracts.AGENT_TEMPLATE_MD_EMPTY

// builtin_template returns the built-in template for id, or ok = false when id is
// not a compiled-in template. tmpl_curator is compiled too; its migration-035 row
// stays in the templates table and must equal the compiled copy (drift test).
builtin_template :: proc(id: string) -> (Template, bool) {
	b, ok := contracts.agent_scaffold_builtin_template(id)
	if !ok do return {}, false
	return Template{
		template_id = b.template_id,
		is_system = true,
		name = b.name,
		description = b.description,
		persona = b.persona,
		instructions = b.instructions,
	}, true
}
