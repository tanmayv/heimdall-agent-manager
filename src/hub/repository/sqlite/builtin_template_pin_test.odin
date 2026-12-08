package sqlite

import "core:testing"
import contracts "odin_test:contracts"
import iface "odin_test:hub/repository/iface"

// F11: bridges render built-in role templates from their compiled copies
// (contracts.agent_scaffold_builtin_template). A built-in row that migrations
// keep in the templates table (tmpl_curator, seeded by 035) must equal the
// compiled copy, or the Hub's template API and the agent's AGENTS.md disagree.
@(test)
test_migrated_builtin_templates_match_compiled_copies :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	defer free_all(context.temp_allocator)
	conn, opened, _ := open(":memory:")
	if !testing.expect(t, opened) do return
	defer close(&conn)
	migrated, err := run_migrations(&conn)
	if !testing.expect(t, migrated, err.message) do return
	impl: Content_Repo_SQLite
	repo := new_content_repository(&impl, &conn)
	rows, list_err := iface.content_list_templates(&repo, "")
	if !testing.expect(t, list_err.code == .None) do return
	saw_curator := false
	for row in rows {
		if !row.is_system do continue
		compiled, builtin := contracts.agent_scaffold_builtin_template(row.template_id)
		if !testing.expectf(t, builtin, "%s: system template row without a compiled copy", row.template_id) do continue
		saw_curator ||= row.template_id == contracts.AGENT_TEMPLATE_CURATOR_ID
		testing.expectf(t, row.persona == compiled.persona, "%s: migrated persona differs from the compiled copy", row.template_id)
		testing.expectf(t, row.instructions == compiled.instructions, "%s: migrated instructions differ from the compiled copy", row.template_id)
		testing.expectf(t, row.name == compiled.name && row.description == compiled.description, "%s: migrated name/description differ", row.template_id)
	}
	testing.expect(t, saw_curator, "tmpl_curator row is migrated")
}
