package agent

// F11 drift check: the Hub's copies of agent scaffolding (what it lists in a
// bootstrap manifest and serves by hash) must equal the compiled copies the
// bridge renders from. A bridge ignores the Hub's copy and logs the mismatch,
// so a difference here means agents and the Hub disagree about the scaffolding.

import "core:sync"
import "core:testing"
import contracts "odin_test:contracts"
import "odin_test:hub/domain"

@(test)
test_hub_scaffolding_matches_compiled_copies :: proc(t: ^testing.T) {
	// Reads fragment-cache entries; the catalog eviction test overfills the cache.
	sync.rw_mutex_shared_lock(&fragment_cache_test_lock)
	defer sync.rw_mutex_shared_unlock(&fragment_cache_test_lock)
	// AGENTS.md templates, served as a content-addressed blob.
	for id in ([]string{"", domain.TEMPLATE_WORKER_ID, domain.TEMPLATE_COORDINATOR_ID, domain.TEMPLATE_BOT_ID, domain.TEMPLATE_BOT_WEB_ID, "tmpl_custom"}) {
		compiled := contracts.agent_scaffold_agents_template(id)
		h := bootstrap_template_hash(id)
		defer delete(h)
		testing.expectf(t, h == contracts.agent_scaffold_hash(compiled, context.temp_allocator), "template hash for %q", id)
		body, ok := hub_fragment_cache_get(h)
		testing.expectf(t, ok && body == compiled, "served template for %q differs from the compiled copy", id)
	}
	testing.expect(t, contracts.agent_scaffold_agents_template(domain.TEMPLATE_BOT_ID) == BOOTSTRAP_BOT_AGENTS_TEMPLATE)
	testing.expect(t, contracts.agent_scaffold_agents_template("") == BOOTSTRAP_AGENTS_TEMPLATE)

	// Built-in skills, listed in every manifest and served by hash.
	skills := make([dynamic]Skill_Manifest_Item, context.temp_allocator)
	bootstrap_append_static_skills(&skills)
	testing.expect_value(t, len(skills), len(contracts.AGENT_SCAFFOLD_SKILLS))
	for item in skills {
		compiled, known := contracts.agent_scaffold_skill(item.name)
		testing.expectf(t, known, "Hub lists skill %q that the bridge does not compile", item.name)
		body, ok := hub_fragment_cache_get(item.hash)
		testing.expectf(t, ok && body == compiled && item.hash == contracts.agent_scaffold_hash(compiled, context.temp_allocator), "skill %q differs from the compiled copy", item.name)
	}

	// Built-in template persona/instructions sent as AGENTS.md variables, and the
	// template ids both sides switch on.
	ids := [?][2]string{
		{domain.TEMPLATE_COORDINATOR_ID, contracts.AGENT_TEMPLATE_COORDINATOR_ID},
		{domain.TEMPLATE_WORKER_ID, contracts.AGENT_TEMPLATE_WORKER_ID},
		{domain.TEMPLATE_REVIEWER_ID, contracts.AGENT_TEMPLATE_REVIEWER_ID},
		{domain.TEMPLATE_SOLOIST_ID, contracts.AGENT_TEMPLATE_SOLOIST_ID},
		{domain.TEMPLATE_BOT_ID, contracts.AGENT_TEMPLATE_BOT_ID},
		{domain.TEMPLATE_BOT_WEB_ID, contracts.AGENT_TEMPLATE_BOT_WEB_ID},
		{domain.TEMPLATE_EMPTY_ID, contracts.AGENT_TEMPLATE_EMPTY_ID},
		{domain.TEMPLATE_CURATOR_ID, contracts.AGENT_TEMPLATE_CURATOR_ID},
	}
	for pair in ids {
		testing.expect_value(t, pair[0], pair[1])
		compiled, is_builtin := contracts.agent_scaffold_builtin_template(pair[0])
		if !is_builtin do continue
		persona, instructions := bootstrap_template_identity_fields(nil, domain.Agent{template_id = pair[0]})
		testing.expectf(t, persona == compiled.persona && instructions == compiled.instructions, "template %q persona/instructions differ from the compiled copy", pair[0])
	}
}
