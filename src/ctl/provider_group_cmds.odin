package main

// `ham-ctl provider-group list|show|create|update|delete|preview|clear-cooldowns`
// (REQ-PG-6) over /api/v1/provider-groups, plus the shared --provider-group /
// --strategy flag reader used by the instance, chain, fleet and action commands.
//
// One REST contract serves both transports: a user token calls the Hub directly
// and an instance token goes through the Bridge's agent.rest.request relay.
// PUT replaces the whole group (name, description, strategy and entries), so
// update takes the same flags as create plus --expected-revision.

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import contracts "odin_test:contracts"
import httpc "odin_test:lib/httpc"

CTL_PROVIDER_GROUP_USAGE :: "usage: ham-ctl provider-group list | show <id> | create --name <n> --entry <spec>... | update <id> --expected-revision <n> --name <n> --entry <spec>... | delete <id> [--expected-revision <n>] | preview <id> --bridge <id> [--agent <id>] [--strategy <s>] | clear-cooldowns --bridge <id> [--provider <p>] [--profile <id>] [--model <m>]"

// Ctl_Provider_Group_Write is the POST/PUT body. expected_revision is omitted on
// create (the Hub refuses it there).
Ctl_Provider_Group_Write :: struct {
	name:              string                           `json:"name"`,
	description:       string                           `json:"description"`,
	strategy:          string                           `json:"strategy,omitempty"`,
	entries:           []contracts.Provider_Group_Entry `json:"entries"`,
	expected_revision: Maybe(int)                       `json:"expected_revision,omitempty"`,
}

Ctl_Provider_Group_Preview :: struct {
	bridge_id: string `json:"bridge_id"`,
	agent_id:  string `json:"agent_id,omitempty"`,
	strategy:  string `json:"strategy,omitempty"`,
}

Ctl_Provider_Group_Cooldowns_Clear :: struct {
	bridge_id:        string `json:"bridge_id"`,
	provider:         string `json:"provider,omitempty"`,
	provider_profile: string `json:"provider_profile,omitempty"`,
	model:            string `json:"model,omitempty"`,
}

// ctl_option_values returns every value of a repeated value flag, in order.
ctl_option_values :: proc(args: []string, name: string, allocator := context.temp_allocator) -> []string {
	values := make([dynamic]string, allocator)
	for i := 0; i + 1 < len(args); i += 1 {
		if args[i] == name {
			append(&values, args[i + 1])
			i += 1
		}
	}
	return values[:]
}

// ctl_provider_group_strategy_valid accepts "" (the group's own strategy) or a
// known strategy name.
ctl_provider_group_strategy_valid :: proc(strategy: string) -> bool {
	if strategy == "" do return true
	_, known := contracts.provider_group_strategy_parse(strategy)
	return known
}

// ctl_provider_group_entry parses one --entry: `provider` alone, or
// comma-separated key=value pairs with keys provider, profile, model and
// transport (pty|acp), e.g. `provider=claude,profile=work,model=opus`.
// Key=value keeps model ids that contain ':' or '/' unambiguous.
ctl_provider_group_entry :: proc(spec: string, position: int) -> (contracts.Provider_Group_Entry, bool, string) {
	entry := contracts.Provider_Group_Entry{position = position}
	text := strings.trim_space(spec)
	if text == "" do return {}, false, "--entry must not be empty"
	if !strings.contains(text, "=") {
		entry.provider = text
		return entry, true, ""
	}
	for part in strings.split(text, ",", context.temp_allocator) {
		pair := strings.trim_space(part)
		eq := strings.index_byte(pair, '=')
		if eq <= 0 do return {}, false, fmt.tprintf("--entry %q: expected key=value pairs", spec)
		key, value := strings.trim_space(pair[:eq]), strings.trim_space(pair[eq + 1:])
		switch key {
		case "provider":         entry.provider = value
		case "profile", "provider_profile": entry.provider_profile = value
		case "model":            entry.model = value
		case "transport":
			if value != "" && !contracts.runtime_transport_valid(value) do return {}, false, fmt.tprintf("--entry %q: transport must be pty or acp", spec)
			entry.transport = value
		case:
			return {}, false, fmt.tprintf("--entry %q: unknown key %q (provider, profile, model, transport)", spec, key)
		}
	}
	if entry.provider == "" do return {}, false, fmt.tprintf("--entry %q: provider is required", spec)
	return entry, true, ""
}

// ctl_provider_group_write_body builds a create (revision 0) or update body.
// Entries come from repeated --entry flags (positions follow flag order) or
// from --entries-file holding a JSON array of entry objects.
ctl_provider_group_write_body :: proc(args: []string, update: bool) -> (Ctl_Provider_Group_Write, bool, string) {
	body := Ctl_Provider_Group_Write{
		name        = strings.trim_space(option_value(args, "--name", "")),
		description = option_value(args, "--description", ""),
		strategy    = strings.trim_space(option_value(args, "--strategy", "")),
	}
	if body.name == "" do return {}, false, "--name is required"
	if !ctl_provider_group_strategy_valid(body.strategy) do return {}, false, "--strategy must be round_robin, lru, mru or ordered"
	specs := ctl_option_values(args, "--entry")
	file_text, has_file := ctl_read_json_file_flag(args, "--entries-file")
	if has_file && len(specs) > 0 do return {}, false, "use either --entry or --entries-file, not both"
	if has_file {
		if json.unmarshal_string(file_text, &body.entries, .JSON, context.temp_allocator) != nil do return {}, false, "--entries-file must hold a JSON array of entries"
		for &entry, i in body.entries do if entry.position == 0 do entry.position = i
	} else {
		entries := make([dynamic]contracts.Provider_Group_Entry, context.temp_allocator)
		for spec, i in specs {
			entry, ok, message := ctl_provider_group_entry(spec, i)
			if !ok do return {}, false, message
			append(&entries, entry)
		}
		body.entries = entries[:]
	}
	if len(body.entries) == 0 do return {}, false, "at least one --entry (or --entries-file) is required"
	if update {
		revision, ok := ctl_provider_group_revision(args)
		if !ok || revision < 1 do return {}, false, "update requires --expected-revision <n> (the group's current revision)"
		body.expected_revision = revision
	}
	return body, true, ""
}

ctl_provider_group_revision :: proc(args: []string) -> (int, bool) {
	text := strings.trim_space(option_value(args, "--expected-revision", ""))
	if text == "" do return 0, false
	revision, ok := strconv.parse_int(text, 10)
	return revision, ok
}

// ctl_provider_group_request maps a verb to its REST request. Pure, so the
// tests check the wire shape without a Hub.
ctl_provider_group_request :: proc(verb, id: string, args: []string) -> (Ctl_Request, bool, string) {
	context.allocator = context.temp_allocator
	needs_id :: proc(verb, id: string) -> (bool, string) {
		if strings.trim_space(id) == "" do return false, fmt.tprintf("provider-group %s needs a <provider-group-id>", verb)
		return true, ""
	}
	switch verb {
	case "", "list":
		return {method = .GET, path = ctl_api("provider-groups")}, true, ""
	case "show", "get":
		if ok, message := needs_id(verb, id); !ok do return {}, false, message
		return {method = .GET, path = ctl_api("provider-groups", id)}, true, ""
	case "create":
		body, ok, message := ctl_provider_group_write_body(args, false)
		if !ok do return {}, false, message
		return {method = .POST, path = ctl_api("provider-groups"), body = httpc.json_body(body)}, true, ""
	case "update":
		if ok, message := needs_id(verb, id); !ok do return {}, false, message
		body, ok, message := ctl_provider_group_write_body(args, true)
		if !ok do return {}, false, message
		return {method = .PUT, path = ctl_api("provider-groups", id), body = httpc.json_body(body)}, true, ""
	case "delete":
		if ok, message := needs_id(verb, id); !ok do return {}, false, message
		query := make([dynamic]httpc.Query_Param)
		if has_flag(args, "--expected-revision") {
			revision, ok := ctl_provider_group_revision(args)
			if !ok || revision < 1 do return {}, false, "--expected-revision must be a positive integer"
			ctl_query_add(&query, "expected_revision", fmt.tprint(revision))
		}
		return {method = .DELETE, path = ctl_api("provider-groups", id), query = query[:]}, true, ""
	case "preview", "resolve-preview":
		if ok, message := needs_id(verb, id); !ok do return {}, false, message
		body := Ctl_Provider_Group_Preview{
			bridge_id = strings.trim_space(option_value(args, "--bridge-id", option_value(args, "--bridge", ""))),
			agent_id  = strings.trim_space(option_value(args, "--agent-id", option_value(args, "--agent", ""))),
			strategy  = strings.trim_space(option_value(args, "--strategy", "")),
		}
		if body.bridge_id == "" do return {}, false, "preview needs --bridge <bridge-id>"
		if !ctl_provider_group_strategy_valid(body.strategy) do return {}, false, "--strategy must be round_robin, lru, mru or ordered"
		return {method = .POST, path = ctl_api("provider-groups", id, "resolve-preview"), body = httpc.json_body(body)}, true, ""
	case "clear-cooldowns":
		body := Ctl_Provider_Group_Cooldowns_Clear{
			bridge_id        = strings.trim_space(option_value(args, "--bridge-id", option_value(args, "--bridge", ""))),
			provider         = strings.trim_space(option_value(args, "--provider", "")),
			provider_profile = strings.trim_space(option_value(args, "--profile", "")),
			model            = strings.trim_space(option_value(args, "--model", "")),
		}
		if body.bridge_id == "" do return {}, false, "clear-cooldowns needs --bridge <bridge-id>"
		return {method = .POST, path = ctl_api("provider-groups", "cooldowns", "clear"), body = httpc.json_body(body)}, true, ""
	}
	return {}, false, CTL_PROVIDER_GROUP_USAGE
}

// ctl_provider_group_command runs `ham-ctl provider-group <verb> [id]`; cmd
// starts after the group token.
ctl_provider_group_command :: proc(cmd: []string, args: []string) {
	verb := pos(cmd, 0)
	if verb == "help" || has_flag(args, "--help") || has_flag(args, "-h") { print_provider_group_help(); return }
	req, ok, message := ctl_provider_group_request(verb, option_value(args, "--provider-group", pos(cmd, 1)), args)
	if !ok { fmt.println(ctl_error_json(message)); os.exit(2) }
	ctl_capability_request(req, args)
}

// ctl_provider_group_flags reads --provider-group / --strategy for commands
// that place an instance. has_group reports that --provider-group was given
// (its value may be "" to clear a group where the command supports that).
ctl_provider_group_flags :: proc(args: []string) -> (group, strategy: string, has_group, ok: bool, message: string) {
	has_group = has_flag(args, "--provider-group")
	group = strings.trim_space(option_value(args, "--provider-group", ""))
	strategy = strings.trim_space(option_value(args, "--strategy", ""))
	if strategy != "" && group == "" do return "", "", false, false, "--strategy needs a non-empty --provider-group"
	if !ctl_provider_group_strategy_valid(strategy) do return "", "", false, false, "--strategy must be round_robin, lru, mru or ordered"
	return group, strategy, has_group, true, ""
}

// ctl_append_provider_group_fields adds provider_group_id / _strategy to an
// agent-mode params object, exiting with a usage error on a bad combination.
ctl_append_provider_group_fields :: proc(fields: ^[dynamic]string, args: []string) {
	group, strategy, _, ok, message := ctl_provider_group_flags(args)
	if !ok { fmt.println(ctl_error_json(message)); os.exit(2) }
	if group != "" do append(fields, json_kv("provider_group_id", group))
	if strategy != "" do append(fields, json_kv("provider_group_strategy", strategy))
}

print_provider_group_help :: proc() {
	fmt.println(`ham-ctl provider-group — Provider Groups: ordered lists of provider/profile/model
entries; an instance on a group launches the entry the strategy picks and fails
over to the next one on quota or auth errors.

  list                                   List your groups.
  show <id>                              One group with its entries and revision.
  create --name <n> --entry <spec>... [--description <d>] [--strategy <s>]
  update <id> --expected-revision <n> --name <n> --entry <spec>... [--description <d>] [--strategy <s>]
                                         Replaces the whole group.
  delete <id> [--expected-revision <n>]  Refused while instances, fleets, bots or rules use it.
  preview <id> --bridge <id> [--agent <id>] [--strategy <s>]
                                         Which entry would launch now, and why others are skipped.
  clear-cooldowns --bridge <id> [--provider <p>] [--profile <id>] [--model <m>]
                                         Forget recorded quota/auth faults on a bridge.

  --entry <spec>     provider alone (codex) or key=value pairs:
                     provider=claude,profile=work,model=opus,transport=acp
  --entries-file <f> JSON array of {provider, provider_profile, model, transport}.
  --strategy <s>     round_robin | lru | mru | ordered

Instances, chains, fleets and action rules take --provider-group <id> [--strategy <s>]
in place of --provider/--model.

EXAMPLES
  ham-ctl provider-group create --name main --strategy ordered --entry provider=claude,profile=work --entry codex
  ham-ctl provider-group preview pg_123 --bridge brg_abc
  ham-ctl agents instance reconfigure inst_123 --provider-group pg_123`)
}
