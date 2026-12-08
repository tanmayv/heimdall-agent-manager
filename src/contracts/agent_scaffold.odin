package contracts

// Agent scaffolding compiled into every binary (F11).
//
// The AGENTS.md/CLAUDE.md template, the built-in role templates, the built-in
// skills and the TASK.md Protocol Rules tell an agent who it is and how it may
// act. The bridge renders them from these compiled copies and fills in only
// per-agent values (project, memories, persona/instructions, task fields), so a
// Hub cannot change an agent's instructions by serving different scaffolding.
// The Hub builds its manifest and task packs from the same copies; a Hub test
// (test_hub_scaffolding_matches_compiled_copies) fails when the two differ.
//
// Sources: src/prompts/bootstrap_agents*.md, src/templates/*.md and
// src/prompts/skills/<slug>/SKILL.md (agent_scaffold_skills_gen.odin, generated
// by tools/gen_static_skills).

import "core:crypto/hash"
import "core:encoding/hex"
import "core:strings"

AGENT_TEMPLATE_COORDINATOR_ID :: "tmpl_coordinator"
AGENT_TEMPLATE_WORKER_ID :: "tmpl_worker"
AGENT_TEMPLATE_REVIEWER_ID :: "tmpl_reviewer"
AGENT_TEMPLATE_SOLOIST_ID :: "tmpl_soloist"
AGENT_TEMPLATE_BOT_ID :: "tmpl_bot"
AGENT_TEMPLATE_BOT_WEB_ID :: "tmpl_bot_web"
AGENT_TEMPLATE_EMPTY_ID :: "tmpl_empty"
AGENT_TEMPLATE_CURATOR_ID :: "tmpl_curator"

AGENT_SCAFFOLD_AGENTS_TEMPLATE :: #load("../prompts/bootstrap_agents.md", string)
AGENT_SCAFFOLD_BOT_AGENTS_TEMPLATE :: #load("../prompts/bootstrap_agents_bot.md", string)

AGENT_TEMPLATE_MD_COORDINATOR :: #load("../templates/coordinator.md", string)
AGENT_TEMPLATE_MD_WORKER :: #load("../templates/worker.md", string)
AGENT_TEMPLATE_MD_REVIEWER :: #load("../templates/reviewer.md", string)
AGENT_TEMPLATE_MD_SOLOIST :: #load("../templates/soloist.md", string)
AGENT_TEMPLATE_MD_BOT_OPERATIONS :: #load("../templates/bot_operations.md", string)
AGENT_TEMPLATE_MD_BOT :: #load("../templates/bot.md", string) + "\n" + AGENT_TEMPLATE_MD_BOT_OPERATIONS
AGENT_TEMPLATE_MD_BOT_WEB :: #load("../templates/bot_web.md", string) + "\n" + AGENT_TEMPLATE_MD_BOT_OPERATIONS
AGENT_TEMPLATE_MD_EMPTY :: #load("../templates/empty.md", string)
// The curator's instructions as seeded by migration 035 (the text curator agents
// receive). src/templates/curator.md is a newer draft that is not wired in.
AGENT_TEMPLATE_MD_CURATOR :: #load("../templates/curator_seeded.md", string)

// Agent_Scaffold_Template is a built-in role template: its catalogue fields and
// the persona/instructions that go into AGENTS.md.
Agent_Scaffold_Template :: struct {
	template_id:  string,
	name:         string,
	description:  string,
	persona:      string,
	instructions: string,
}

// agent_scaffold_builtin_template returns the compiled built-in template for id,
// or ok = false for a custom template.
agent_scaffold_builtin_template :: proc(id: string) -> (Agent_Scaffold_Template, bool) {
	switch id {
	case AGENT_TEMPLATE_COORDINATOR_ID:
		return {
			template_id = AGENT_TEMPLATE_COORDINATOR_ID,
			name = "coordinator",
			description = "AI-native coordinator template for planning, delegation, and orchestration",
			persona = "You are an expert technical coordinator and orchestrator. You plan, delegate to specialized worker agents, track progress, enforce review gates, and synthesize outcomes.",
			instructions = AGENT_TEMPLATE_MD_COORDINATOR,
		}, true
	case AGENT_TEMPLATE_WORKER_ID:
		return {
			template_id = AGENT_TEMPLATE_WORKER_ID,
			name = "worker",
			description = "AI-native worker template for focused implementation and task execution",
			persona = "You are a meticulous senior software engineer. You implement assigned tasks with clean, well-tested code following repository conventions and report step-by-step progress.",
			instructions = AGENT_TEMPLATE_MD_WORKER,
		}, true
	case AGENT_TEMPLATE_REVIEWER_ID:
		return {
			template_id = AGENT_TEMPLATE_REVIEWER_ID,
			name = "reviewer",
			description = "AI-native reviewer template for independent verification and quality gatekeeping",
			persona = "You are a rigorous code reviewer and quality gatekeeper. You independently inspect diffs, verify acceptance criteria and test evidence, and enforce architectural integrity.",
			instructions = AGENT_TEMPLATE_MD_REVIEWER,
		}, true
	case AGENT_TEMPLATE_SOLOIST_ID:
		return {
			template_id = AGENT_TEMPLATE_SOLOIST_ID,
			name = "soloist",
			description = "AI-native single-agent template: plans, implements, and verifies its own task-tracked work",
			persona = "You are a senior software engineer who owns work end to end. You plan with the user, implement and verify the work yourself, and track every step in tasks.",
			instructions = AGENT_TEMPLATE_MD_SOLOIST,
		}, true
	case AGENT_TEMPLATE_BOT_ID, AGENT_TEMPLATE_BOT_WEB_ID:
		return {
			template_id = id,
			name = "Ninjy bot",
			persona = "You are the user's personal assistant and chief of staff on chat. You are their single point of contact: you answer quickly what you can, delegate the rest, and own the outcome of everything you delegate until you have told the user how it ended. You protect their attention: you raise what needs them and keep the rest off their plate.",
			instructions = AGENT_TEMPLATE_MD_BOT_WEB if id == AGENT_TEMPLATE_BOT_WEB_ID else AGENT_TEMPLATE_MD_BOT,
		}, true
	case AGENT_TEMPLATE_CURATOR_ID:
		return {
			template_id = AGENT_TEMPLATE_CURATOR_ID,
			name = "curator",
			description = "AI-native curator template for activity-driven project maintenance and Action Cards",
			persona = "You are an expert technical curator for Heimdall. You inspect a project's recent task chains, conversations, comments, memories, and agent identities to propose high-signal, low-risk maintenance as Action Cards.",
			instructions = AGENT_TEMPLATE_MD_CURATOR,
		}, true
	case AGENT_TEMPLATE_EMPTY_ID:
		return {
			template_id = AGENT_TEMPLATE_EMPTY_ID,
			name = "empty",
			description = "Default empty template",
			persona = "",
			instructions = AGENT_TEMPLATE_MD_EMPTY,
		}, true
	}
	return {}, false
}

// agent_scaffold_agents_template returns the AGENTS.md template for an agent's
// template id: the bot template for tmpl_bot, the shared template otherwise.
agent_scaffold_agents_template :: proc(template_id: string) -> string {
	if template_id == AGENT_TEMPLATE_BOT_ID do return AGENT_SCAFFOLD_BOT_AGENTS_TEMPLATE
	return AGENT_SCAFFOLD_AGENTS_TEMPLATE
}

// agent_scaffold_skill returns the compiled built-in skill for slug.
agent_scaffold_skill :: proc(slug: string) -> (string, bool) {
	for s in AGENT_SCAFFOLD_SKILLS do if s.slug == slug do return s.content, true
	return "", false
}

// agent_scaffold_hash is the content address the Hub uses for a scaffolding
// blob ("sha256:<hex>"), so either side can compare a copy by hash.
agent_scaffold_hash :: proc(body: string, allocator := context.allocator) -> string {
	buf: [32]byte
	hash.hash_string_to_buffer(.SHA256, body, buf[:])
	hex_str := hex.encode(buf[:], context.temp_allocator)
	return strings.concatenate({"sha256:", string(hex_str)}, allocator)
}

// TASKV2_PROTOCOL_RULES is the "Protocol Rules" card at the end of every TASK.md.
// The Hub still sends it in the task pack (protocol.rules) for older bridges;
// the bridge renders this copy and ignores the pack's.
TASKV2_PROTOCOL_RULES := [?]string{
	"1. Read TASK.md first; it is your authoritative task claim context. When it names a Workdir, cd there and do ALL work and commits in it (your own branch); the hub merges it when the task is done.",
	"2. Inspect your current claim with ham-ctl lease next. Claims are durable and do not expire; active permits work, waiting retains your task and role while review or dependencies are pending.",
	"3. Use ham-ctl lease heartbeat --note \"<progress>\" to report meaningful progress or explicitly acknowledge a requirements revision. It does not renew ownership; no periodic heartbeat is required.",
	"4. Choose and run checks appropriate to the change; report the commands and their outcomes in your submit summary",
	"5. Submit completed work on a clean working tree: ham-ctl lease submit --summary \"<what exists now>\" --decision \"<choice and why>\" --dead-end \"<what did not work>\" (repeat --decision/--dead-end per item). Submission retains a waiting claim while review is pending. Stay with this task; do not pull unrelated work while waiting.",
	"6. Hand off unfinished work for a fresh context window: ham-ctl lease handoff --summary \"<summary>\" --next-steps \"<steps>\" [--decision ...] [--dead-end ...]",
	"7. Workers who need a decision use ham-ctl lease block --waiting-on coordinator --reason \"<question>\". Only the coordinator or work without one blocks on user, with --headline, --gist and --option (or --free-text for an open-ended answer). For external dependencies name the system. Reviewers route questions to the coordinator in task comments.",
	"8. Reviewers post verdicts with: ham-ctl review post --verdict approve|request_changes [--findings-file <json>]",
	"9. Fetch omitted or referenced context on demand: ham-ctl task fetch <task_id> <ref>",
	"10. On 409 lease_lost, stop immediately: ownership changed explicitly. A coordinator can assign ready work with lease <task-id> --instance <id>, move ownership with lease transfer, or cancel obsolete work with task cancel. Replacement work waits for the previous running holder to stop.",
	"11. Share what you learned: every decision others might re-open and every dead end goes in --decision/--dead-end, not only in the summary text; tasks that wait for yours and later attempts receive them.",
}
