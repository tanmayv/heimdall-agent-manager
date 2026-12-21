package main

// ham-ctl skill (docs/plans/skills-catalog-and-usage.md §3.4).
//
// Agent mode (inside a Bridge-launched agent): list and show only, through the
// bridge's agent.skill.list / agent.skill.show. Sealed fields are opened with
// the bridge keyring, as for memories. Agents cannot install (REQ-SKILL-9);
// they propose a `--type skill` memory instead.
//
// User mode (`ham-ctl skill ...` outside an agent, or `ham-ctl hub skills ...`,
// with --hub-url and --user-token): list, show, install, uninstall, enable,
// disable and usage over the owner REST routes. Output is the Hub's JSON as
// returned (sealed fields stay sealed). Creating or importing skills from the
// CLI is deferred (plan Q6): use the web UI.

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "odin_test:contracts"
import httpc "odin_test:lib/httpc"

CTL_SKILL_AGENT_REFUSAL :: "agents cannot install, uninstall, enable or disable skills, or read usage; ask the user, or propose a skill with `ham-ctl memory propose --type skill`"
CTL_SKILL_SCOPE_USAGE :: "choose exactly one scope: --global, --project <id>, --template <id> or --agent <agt_id>"

// ---- agent mode ---------------------------------------------------------

Ctl_Skill_List_Params :: struct {
	installed: bool   `json:"installed,omitempty"`,
	source:    string `json:"source,omitempty"`,
	status:    string `json:"status,omitempty"`,
	q:         string `json:"q,omitempty"`,
	cursor:    string `json:"cursor,omitempty"`,
	limit:     int    `json:"limit,omitempty"`,
}

Ctl_Skill_Show_Params :: struct {
	slug:     string `json:"slug"`,
	revision: int    `json:"revision,omitempty"`,
}

// ctl_skill_agent_call returns the agent RPC method and params for an agent
// verb; ok is false with a message for refused or malformed calls. Pure.
ctl_skill_agent_call :: proc(verb: string, tokens, args: []string) -> (method, params: string, ok: bool, message: string) {
	switch verb {
	case "", "list":
		p := Ctl_Skill_List_Params{
			installed = has_flag(args, "--installed"),
			source    = option_value(args, "--source", ""),
			status    = option_value(args, "--status", ""),
			q         = option_value(args, "--query", option_value(args, "--q", "")),
			cursor    = option_value(args, "--cursor", ""),
		}
		limit, limit_ok := ctl_skill_int_flag(args, "--limit")
		if !limit_ok do return "", "", false, "--limit must be a positive integer"
		p.limit = limit
		data, _ := json.marshal(p, allocator = context.temp_allocator)
		return "agent.skill.list", string(data), true, ""
	case "show":
		slug := pos(tokens, 1)
		if slug == "" do slug = option_value(args, "--slug", "")
		if slug == "" do return "", "", false, "usage: ham-ctl skill show <slug> [--revision <n>]"
		revision, rev_ok := ctl_skill_int_flag(args, "--revision")
		if !rev_ok do return "", "", false, "--revision must be a positive integer"
		data, _ := json.marshal(Ctl_Skill_Show_Params{slug = slug, revision = revision}, allocator = context.temp_allocator)
		return "agent.skill.show", string(data), true, ""
	case "install", "uninstall", "enable", "disable", "usage", "create", "import":
		return "", "", false, CTL_SKILL_AGENT_REFUSAL
	}
	return "", "", false, "usage: ham-ctl skill <list|show> (see ham-ctl skill --help)"
}

ctl_v2_skill :: proc(endpoint, token: string, tokens, args: []string) {
	verb := pos(tokens, 0)
	if verb == "help" { print_help_skill(); return }
	method, params, ok, message := ctl_skill_agent_call(verb, tokens, args)
	if !ok { fmt.println(ctl_error_json(message)); os.exit(2) }
	// Same opening path as memories: the bridge keyring decrypts every sealed
	// string field of the reply (title, description, body, files).
	ctl_agent_memory_call_and_decrypt(endpoint, token, method, params, args)
}

// ctl_skill_int_flag reads an optional positive integer flag; absent is 0.
ctl_skill_int_flag :: proc(args: []string, flag: string) -> (int, bool) {
	raw := option_value(args, flag, "")
	if raw == "" do return 0, true
	n, parsed := strconv.parse_int(raw, 10)
	if !parsed || n < 1 do return 0, false
	return n, true
}

// ---- user mode ----------------------------------------------------------

// ctl_skill_scope reads the one install scope flag.
ctl_skill_scope :: proc(args: []string) -> (kind, id: string, ok: bool) {
	count := 0
	if has_flag(args, "--global") { kind = contracts.SKILL_INSTALL_SCOPE_WIRE[.Global]; count += 1 }
	pairs := [?]struct{flag: string, scope: contracts.Skill_Install_Scope}{
		{"--project", .Project}, {"--template", .Template}, {"--agent", .Agent},
	}
	for p in pairs {
		if !has_flag(args, p.flag) do continue
		value := option_value(args, p.flag, "")
		if value == "" || strings.has_prefix(value, "--") do return "", "", false
		kind, id = contracts.SKILL_INSTALL_SCOPE_WIRE[p.scope], value
		count += 1
	}
	return kind, id, count == 1
}

// ctl_skill_user_request builds the single request of a user verb. Verbs that
// change one existing install (uninstall, enable, disable) first look it up:
// for them this returns the lookup and lookup=true. Pure.
ctl_skill_user_request :: proc(verb: string, tokens, args: []string) -> (req: Ctl_Request, lookup: bool, ok: bool, message: string) {
	slug := pos(tokens, 1)
	switch verb {
	case "", "list":
		q := ctl_query_make()
		ctl_query_add(&q, "source", option_value(args, "--source", ""))
		ctl_query_add(&q, "status", option_value(args, "--status", ""))
		if has_flag(args, "--installed") do ctl_query_add(&q, "installed", "true")
		ctl_query_add(&q, "q", option_value(args, "--query", option_value(args, "--q", "")))
		ctl_query_add(&q, "cursor", option_value(args, "--cursor", ""))
		ctl_query_add(&q, "limit", option_value(args, "--limit", ""))
		return {method = .GET, path = ctl_api("skills"), query = q[:]}, false, true, ""
	case "show":
		if slug == "" do return {}, false, false, "usage: ham-ctl skill show <slug> [--revision <n>]"
		q := ctl_query_make()
		ctl_query_add(&q, "revision", option_value(args, "--revision", ""))
		return {method = .GET, path = ctl_api("skills", slug), query = q[:]}, false, true, ""
	case "install":
		if slug == "" do return {}, false, false, "usage: ham-ctl skill install <slug> (--global | --project <id> | --template <id> | --agent <agt_id>) [--pin <revision>] [--disabled]"
		kind, id, scope_ok := ctl_skill_scope(args)
		if !scope_ok do return {}, false, false, CTL_SKILL_SCOPE_USAGE
		pin, pin_ok := ctl_skill_int_flag(args, "--pin")
		if !pin_ok do return {}, false, false, "--pin must be a positive revision number"
		body := contracts.Skill_Install_Write{slug = slug, scope_kind = kind, scope_id = id, enabled = !has_flag(args, "--disabled"), pinned_revision = i64(pin)}
		return {method = .PUT, path = ctl_api("skill-installs"), body = httpc.json_body(body)}, false, true, ""
	case "uninstall", "enable", "disable":
		if install_id := option_value(args, "--install-id", ""); verb == "uninstall" && install_id != "" {
			return {method = .DELETE, path = ctl_api("skill-installs", install_id)}, false, true, ""
		}
		if slug == "" do return {}, false, false, fmt.tprintf("usage: ham-ctl skill %s <slug> (--global | --project <id> | --template <id> | --agent <agt_id>)", verb)
		kind, id, scope_ok := ctl_skill_scope(args)
		if !scope_ok do return {}, false, false, CTL_SKILL_SCOPE_USAGE
		q := ctl_query_make()
		ctl_query_add(&q, "skill", slug)
		ctl_query_add(&q, "scope_kind", kind)
		ctl_query_add(&q, "scope_id", id)
		return {method = .GET, path = ctl_api("skill-installs"), query = q[:]}, true, true, ""
	case "usage":
		q := ctl_query_make()
		ctl_query_add(&q, "skill", slug if slug != "" else option_value(args, "--skill", ""))
		ctl_query_add(&q, "agent_id", option_value(args, "--agent", option_value(args, "--agent-id", "")))
		if has_flag(args, "--events") {
			ctl_query_add(&q, "cursor", option_value(args, "--cursor", ""))
			ctl_query_add(&q, "limit", option_value(args, "--limit", ""))
			return {method = .GET, path = ctl_api("skill-usage", "events"), query = q[:]}, false, true, ""
		}
		group := option_value(args, "--group-by", "")
		if group != "" {
			if _, valid := contracts.skill_usage_group_parse(group); !valid do return {}, false, false, "--group-by must be one of day, skill, agent, provider, chain"
		}
		ctl_query_add(&q, "provider", option_value(args, "--provider", ""))
		ctl_query_add(&q, "from", option_value(args, "--from", ""))
		ctl_query_add(&q, "to", option_value(args, "--to", ""))
		ctl_query_add(&q, "group_by", group)
		return {method = .GET, path = ctl_api("skill-usage"), query = q[:]}, false, true, ""
	case "create", "import":
		return {}, false, false, "creating and importing skills is done in the web UI (Skills > Add skill); the CLI has no owner-side sealing path"
	}
	return {}, false, false, "usage: ham-ctl skill <list|show|install|uninstall|enable|disable|usage> (see ham-ctl skill --help)"
}

// ctl_skill_install_from_lookup reads the one install a scoped
// GET /api/v1/skill-installs returned.
ctl_skill_install_from_lookup :: proc(body: string) -> (contracts.Skill_Install, bool) {
	envelope: struct { data: []contracts.Skill_Install `json:"data"` }
	if json.unmarshal_string(body, &envelope, allocator = context.temp_allocator) != nil do return {}, false
	if len(envelope.data) != 1 do return {}, false
	return envelope.data[0], true
}

// ctl_skill_followup is the write after a lookup. uninstall needs the existing
// install; enable/disable keep its pin, and with no install at that scope
// create one (disable then records an exclusion, plan §2.4). Pure.
ctl_skill_followup :: proc(verb, slug, kind, id: string, existing: contracts.Skill_Install, found: bool) -> (Ctl_Request, bool, string) {
	if verb == "uninstall" {
		if !found do return {}, false, "no install of this skill at that scope"
		return {method = .DELETE, path = ctl_api("skill-installs", existing.install_id)}, true, ""
	}
	body := contracts.Skill_Install_Write{slug = slug, scope_kind = kind, scope_id = id, enabled = verb == "enable", pinned_revision = existing.pinned_revision if found else 0}
	return {method = .PUT, path = ctl_api("skill-installs"), body = httpc.json_body(body)}, true, ""
}

ctl_skill_user_run :: proc(hub: Ctl_Hub, tokens, args: []string) {
	verb := pos(tokens, 0)
	if verb == "help" { print_help_skill(); return }
	req, lookup, ok, message := ctl_skill_user_request(verb, tokens, args)
	if !ok { fmt.println(ctl_error_json(message)); os.exit(2) }
	if !lookup { ctl_hub_request(hub, req); return }
	body, status, fetched := ctl_hub_fetch(hub, req, context.temp_allocator)
	if !fetched { fmt.println(CTL_HUB_REQUEST_FAILED); os.exit(1) }
	if status < 200 || status >= 300 { fmt.println(body); os.exit(1) }
	existing, found := ctl_skill_install_from_lookup(body)
	kind, id, _ := ctl_skill_scope(args)
	next, next_ok, next_msg := ctl_skill_followup(verb, pos(tokens, 1), kind, id, existing, found)
	if !next_ok { fmt.println(ctl_error_json(next_msg)); os.exit(1) }
	ctl_hub_request(hub, next)
}

// ctl_skill_user_mode serves top-level `ham-ctl skill ...` outside an agent.
ctl_skill_user_mode :: proc(cmd, args: []string) {
	tokens := cmd[1:] if len(cmd) > 0 else cmd
	if has_flag(args, "--help") || has_flag(args, "-h") { print_help_skill(); return }
	hub_url := hub_user_mode_url(args)
	user_token := hub_user_mode_token(args)
	if ctl_user_token_removed(user_token) do return
	if hub_url == "" || user_token == "" {
		fmt.println(ctl_error_json("skill commands outside an agent need --hub-url and --user-token (or HAM_HUB_URL/HEIMDALL_HUB_URL and HAM_HUB_USER_TOKEN/HEIMDALL_USER_TOKEN)"))
		os.exit(2)
	}
	ctl_skill_user_run(ctl_hub_make(strings.trim_right(hub_url, "/"), user_token), tokens, args)
}

print_help_skill :: proc() {
	fmt.println("ham-ctl skill — browse the skill catalog (built-in, memory and added skills)")
	fmt.println("")
	fmt.println("AGENT VERBS (inside a Bridge-launched agent)")
	fmt.println("  list [--installed] [--source builtin|memory|user|imported] [--status active|archived]")
	fmt.println("       [--query <slug text>] [--cursor <slug>] [--limit <n>]")
	fmt.println("      List skills with source, revision, installs, loads_30d and last_used_at.")
	fmt.println("  show <slug> [--revision <n>]")
	fmt.println("      Show one skill: body (decrypted), files, installs and per-bridge delivery.")
	fmt.println("  Agents cannot install skills. To add one, propose it for the user's approval:")
	fmt.println("      ham-ctl memory propose --type skill --title <title> --body <SKILL.md body>")
	fmt.println("")
	fmt.println("USER VERBS (--hub-url + --user-token, or ham-ctl hub skills ...)")
	fmt.println("  list | show            As above; output keeps sealed fields sealed.")
	fmt.println("  install <slug> (--global | --project <id> | --template <id> | --agent <agt_id>) [--pin <rev>] [--disabled]")
	fmt.println("  uninstall <slug> <scope flag>   (or uninstall --install-id <ski_id>)")
	fmt.println("  enable <slug> <scope flag>      Turn an install on (keeps its pin).")
	fmt.println("  disable <slug> <scope flag>     Turn it off; at a narrower scope this excludes it there.")
	fmt.println("  usage [<slug>] [--agent <agt_id>] [--provider <p>] [--from <day|time>] [--to <day|time>]")
	fmt.println("        [--group-by day|skill|agent|provider|chain]")
	fmt.println("      Loads and deliveries, grouped, with per-provider tracking quality.")
	fmt.println("  usage [<slug>] --events [--agent <agt_id>] [--cursor <seq>] [--limit <n>]")
	fmt.println("      Recent raw load events (90-day retention), newest first.")
	fmt.println("  Creating and importing skills is done in the web UI.")
	fmt.println("")
	fmt.println("EXAMPLES")
	fmt.println("  ham-ctl skill list --installed")
	fmt.println("  ham-ctl skill show pdf-tools")
	fmt.println("  ham-ctl skill install pdf-tools --project proj_123 --hub-url https://hub.example --user-token hut_...")
	fmt.println("  ham-ctl skill disable pdf-tools --template tmpl_reviewer")
	fmt.println("  ham-ctl skill usage pdf-tools --group-by agent --from 2026-12-01")
}
