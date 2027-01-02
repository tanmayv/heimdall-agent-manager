package main

import os_random "odin_test:lib/os_random"
import "core:fmt"
import contracts "odin_test:contracts"
import "core:net"
import "core:os"
import "core:slice"
import "core:strconv"
import base64 "core:encoding/base64"
import json "core:encoding/json"
import taskseal "odin_test:lib/taskseal"
import "core:strings"
import jsonx "odin_test:lib/jsonx"
import "core:time"
import "core:unicode/utf8"
import local_socket "odin_test:lib/local_socket"
import vault "odin_test:lib/vault"
import channelvault "odin_test:lib/channelvault"
import httpc "odin_test:lib/httpc"

// ── agent mode: local Bridge endpoint client (RTE2E-7) ───────────────────────
// Agent mode talks ONLY to the local Bridge endpoint over JSONL v1 using the
// local agent token. It never holds or sends a Hub URL or Hub credential; the
// Bridge is the sole runtime process with Hub access and relays on the agent's
// behalf. Endpoint discovery: --bridge-endpoint / HEIMDALL_BRIDGE_ENDPOINT.
// Token discovery: --agent-token / HEIMDALL_AGENT_TOKEN, only where the bridge
// cannot identify the calling process (ctl_agent_ready).

// Agent API v2 dispatch (docs/agent-api-redesign.md). Groups: bridge, agents
// (identity|template|instance), task-chain, task, chat, memory, artifact,
// context, start-success, sleep (`ham-ctl agent sleep`, agent_sleep_cmds.odin). Positional ids; one flag per concept. The legacy
// `agent` prefix is still accepted (idx skips it) but not required.
ctl_agent_mode :: proc(cmd: []string, args: []string) {
	idx := 0
	if len(cmd) > 0 && cmd[0] == "agent" do idx = 1
	if idx >= len(cmd) || has_flag(args, "--help") || has_flag(args, "-h") || (idx < len(cmd) && cmd[idx] == "help") { print_agent_help(cmd[idx:]); return }
	resource := cmd[idx]
	rest := cmd[idx + 1:] // positional tokens after the group
	action := ""
	if len(rest) > 0 do action = rest[0]
	if action == "help" || has_flag(args, "--help") { print_agent_help(cmd[idx:]); return }
	endpoint := agent_mode_endpoint(args)
	token := agent_mode_token(args)
	if resource == "secure-form" {
		ctl_secure_form(endpoint, token, action, args)
		return
	}
	if !ctl_agent_ready(endpoint, token) {
		fmt.println(`{"ok":false,"message":"agent mode requires ` + CTL_AGENT_CREDENTIALS_HINT + `"}`)
		return
	}
	switch resource {
	case "voice": ctl_agent_voice(endpoint, token, rest, args); return
	case "stream": ctl_stream(endpoint, token, rest, args); return
	case "browser": ctl_browser(endpoint, token, args); return
	case "automations": ctl_v2_automations(endpoint, token, rest, args); return
	case "context":       ctl_agentmode_context(endpoint, token, args); return
	case "start-success": ctl_agent_call(endpoint, token, "agent.start_success", "{}"); return
	case "bridge":        ctl_v2_bridge(endpoint, token, rest, args); return
	case "agents":        ctl_v2_agents(endpoint, token, rest, args); return
	case "task-chain", "task-chains", "chain", "chains": ctl_v2_task_chain(endpoint, token, rest, args); return
	case "task", "tasks": ctl_v2_task(endpoint, token, rest, args); return
	case "lease":         ctl_v2_lease(endpoint, token, rest, args); return
	case "repos":         ctl_agent_repos(endpoint, token, rest, args); return
	case "delivery":      ctl_agent_delivery(endpoint, token, rest, args); return
	case "review":        ctl_v2_review(endpoint, token, rest, args); return
	case "workflow", "workflows": ctl_v2_workflow(endpoint, token, rest, args); return
	case "events": ctl_v2_events(endpoint, token, rest, args); return
	case "sleep": ctl_agent_sleep(endpoint, token, args); return
	case "channel", "channels": ctl_v2_channel(endpoint, token, rest, args); return
	case "chat", "chats", "conversation", "conversations": ctl_v2_chat(endpoint, token, rest, args); return
	case "topic":         ctl_v2_topic(endpoint, token, rest, args); return
	case "memory":        ctl_v2_memory(endpoint, token, rest, args); return
	case "skill", "skills": ctl_v2_skill(endpoint, token, rest, args); return
	case "artifact", "artifacts": ctl_v2_artifact(endpoint, token, rest, args); return
	case "cards", "card":         ctl_v2_cards(endpoint, token, rest, args); return
	case "action", "actions":     ctl_v2_action(endpoint, token, rest, args); return
	case "recall":        ctl_agentmode_recall(endpoint, token, rest, args); return
	case "search":        ctl_agentmode_search(endpoint, token, rest, args); return
	case "shell":         ctl_agentmode_shell(endpoint, token, rest, args); return
	case "issue", "issues": ctl_issues_command(cmd[idx:], args); return
	case "vault":           ctl_vault_command(cmd[idx:], args); return
	case "project", "projects": ctl_projects_command(cmd[idx:], args); return
	case "app", "apps": ctl_app_command(cmd[idx:], args); return
	}
	print_agent_help(cmd[idx:])
}

// ---- search -------------------------------------------------------------
// Agent mode calls the Bridge's agent.search RPC. Default, mixed and local
// scopes stay local. Only explicit Hub-only scopes use the legacy lexical relay.
// Output is one page in the raw JSON envelope. User-mode search is unchanged.
ctl_agentmode_search :: proc(endpoint, token: string, tokens, args: []string) {
	// REQ-CLI-4: reject unrecognised flags before searching. Agent mode shares the
	// validator with user mode (src/ctl/search.odin) so the two accepted surfaces
	// cannot drift; agent_mode=true swaps --json for --cursor/--since.
	if bad := search_validate_flags(args, true); bad != "" {
		search_reject_unknown_flag(bad, true)
		return
	}
	query := pos(tokens, 0)
	if strings.trim_space(query) == "" {
		fmt.println(`{"ok":false,"message":"search requires a query: ham-ctl search <query> [--scope csv] [--limit N] [--cursor C] [--task-ids csv] [--chain-ids csv] [--project-ids csv] [--conversation-ids csv] [--not-in-task-ids csv] [--not-in-chain-ids csv] [--not-in-project-ids csv] [--not-in-conversation-ids csv] [--exclude text]"}`)
		return
	}
	fields := make([dynamic]string)
	defer delete(fields)
	append(&fields, json_kv("query", query))
	// scopes maps to the REST `types` param; the hub reads it as `scopes`.
	if v := option_value(args, "--scope", ""); v != "" do append(&fields, json_kv("scopes", v))
	// limit is a JSON number (json_int on the hub); emit raw when provided.
	if v := option_value(args, "--limit", ""); v != "" do append(&fields, json_kv_raw("limit", v))
	if v := option_value(args, "--cursor", option_value(args, "--since", "")); v != "" do append(&fields, json_kv("cursor", v))
	if v := option_value(args, "--task-ids", ""); v != "" do append(&fields, json_kv("task_ids", v))
	if v := option_value(args, "--chain-ids", ""); v != "" do append(&fields, json_kv("chain_ids", v))
	if v := option_value(args, "--project-ids", ""); v != "" do append(&fields, json_kv("project_ids", v))
	if v := option_value(args, "--conversation-ids", ""); v != "" do append(&fields, json_kv("conversation_ids", v))
	if v := option_value(args, "--not-in-task-ids", ""); v != "" do append(&fields, json_kv("not_in_task_ids", v))
	if v := option_value(args, "--not-in-chain-ids", ""); v != "" do append(&fields, json_kv("not_in_chain_ids", v))
	if v := option_value(args, "--not-in-project-ids", ""); v != "" do append(&fields, json_kv("not_in_project_ids", v))
	if v := option_value(args, "--not-in-conversation-ids", ""); v != "" do append(&fields, json_kv("not_in_conversation_ids", v))
	if v := option_value(args, "--exclude", ""); v != "" do append(&fields, json_kv("exclude", v))
	ctl_agent_call(endpoint, token, "agent.search", json_object_from_slice(fields[:]))
}

// ctl_shell_uint_flag returns the value of a non-negative integer flag as a bare
// numeric string suitable for json_kv_raw, falling back to `fallback` when the flag
// is absent, empty, or not all digits — so a typo like `--offset x` degrades to the
// default instead of producing invalid JSON on the wire.
ctl_shell_uint_flag :: proc(args: []string, name, fallback: string) -> string {
	v := strings.trim_space(option_value(args, name, ""))
	if v == "" do return fallback
	for ch in v {
		if ch < '0' || ch > '9' do return fallback
	}
	return v
}

// pos returns positional token i (0-based) from the group's remaining tokens, or
// "" if absent. tokens[0] is the verb; ids are typically tokens[1].
pos :: proc(tokens: []string, i: int) -> string {
	if i < len(tokens) do return tokens[i]
	return ""
}

// ---- bridge -------------------------------------------------------------
ctl_v2_bridge :: proc(endpoint, token: string, tokens, args: []string) {
	verb := pos(tokens, 0)
	switch verb {
	case "fleet":
		ctl_bridge_fleet(pos(tokens,1),option_value(args,"--bridge",pos(tokens,2)),option_value(args,"--application",pos(tokens,3)),args)
	case "", "list":
		scope := option_value(args, "--scope", "all")
		ctl_agent_call(endpoint, token, "agent.bridge.list", json_object(json_kv("scope", scope)))
	case "providers":
		bid := option_value(args, "--bridge", pos(tokens, 1))
		if bid != "" { ctl_agent_call(endpoint, token, "agent.bridge.providers", json_object(json_kv("bridge_id", bid))) }
		else { ctl_agent_call(endpoint, token, "agent.bridge.providers", "{}") }
	case "provider-status":
		// Per-provider status of one bridge, including providers[].acp_availability
		// (GET /api/v1/bridges/{id}/provider-status).
		bid := option_value(args, "--bridge", pos(tokens, 1))
		if bid == "" { print_agent_help([]string{"bridge"}); return }
		ctl_agent_call_exit(endpoint, token, "agent.bridge.providers", json_object(json_kv("bridge_id", bid)))
	case:
		print_agent_help([]string{"bridge"})
	}
}

// ---- agents (identity | template | instance + lifecycle) ----------------
ctl_v2_agents :: proc(endpoint, token: string, tokens, args: []string) {
	verb := pos(tokens, 0)
	switch verb {
	case "", "list":
		ctl_agent_call(endpoint, token, "agent.agents.list", "{}")
	case "identity":
		sub := pos(tokens, 1)
		if sub == "show" || sub == "update" {
			req, valid, message := ctl_agents_identity_request(sub, pos(tokens, 2), args)
			if !valid { fmt.println(ctl_error_json(message)); os.exit(2) }
			ctl_capability_request(req, args)
			return
		}
		if sub == "create" {
			name := option_value(args, "--name", "")
			if name == "" { print_agent_help([]string{"agents"}); return }
			fields := make([dynamic]string)
			append(&fields, json_kv("name", name))
			if v := option_value(args, "--template", ""); v != "" do append(&fields, json_kv("template_id", v))
			if v := option_value(args, "--provider", ""); v != "" do append(&fields, json_kv("provider", v))
			if v := option_value(args, "--model", ""); v != "" do append(&fields, json_kv("model", v))
			if v := option_value(args, "--slug", ""); v != "" do append(&fields, json_kv("slug", v))
			if v := option_value(args, "--instructions", ""); v != "" do append(&fields, json_kv("instructions", v))
			ctl_agent_call(endpoint, token, "agent.agents.create", json_object_from_slice(fields[:]))
			return
		}
		print_agent_help([]string{"agents"})
	case "template":
		sub := pos(tokens, 1)
		if sub == "" || sub == "list" { ctl_agent_call(endpoint, token, "agent.agents.template_list", "{}"); return }
		if sub == "create" {
			name := option_value(args, "--name", "")
			if name == "" { print_agent_help([]string{"agents"}); return }
			fields := make([dynamic]string)
			append(&fields, json_kv("name", name))
			if v := option_value(args, "--description", ""); v != "" do append(&fields, json_kv("description", v))
			if v := option_value(args, "--persona", ""); v != "" do append(&fields, json_kv("persona", v))
			if v := option_value(args, "--instructions", ""); v != "" do append(&fields, json_kv("instructions", v))
			ctl_agent_call(endpoint, token, "agent.agents.template_create", json_object_from_slice(fields[:]))
			return
		}
		print_agent_help([]string{"agents"})
	case "instance":
		sub := pos(tokens, 1)
		if sub == "" || sub == "list" {
			fields := make([dynamic]string)
			if v := option_value(args, "--agent", ""); v != "" do append(&fields, json_kv("agent_id", v))
			if has_flag(args, "--live") do append(&fields, json_kv_raw("live", "true"))
			ctl_agent_call(endpoint, token, "agent.agents.instance_list", json_object_from_slice(fields[:]))
			return
		}
		inst := pos(tokens, 2)
		switch sub {
		case "reconfigure":
			if inst == "" { print_agent_help([]string{"agents"}); return }
			// Fill unspecified fields from the current instance (instance_reconfigure.odin).
			current_response, reachable := ctl_agent_local_call(endpoint, token, "agent.agents.instance_get", json_object(json_kv("instance_id", inst)))
			if !reachable { fmt.println(`{"ok":false,"message":"local Bridge endpoint is not reachable"}`); os.exit(1) }
			current, current_ok, current_message := ctl_instance_config_from_response(current_response)
			if !current_ok { fmt.println(ctl_error_json(current_message)); os.exit(1) }
			params, valid, message := ctl_reconfigure_params(inst, current, args, ctl_reconfigure_idempotency_key(args))
			if !valid { fmt.println(ctl_error_json(message)); os.exit(2) }
			ctl_agent_call_exit(endpoint, token, "agent.agents.instance_reconfigure", params)
			return
		case "reconfigurations":
			if inst == "" { print_agent_help([]string{"agents"}); return }
			ctl_agent_call_exit(endpoint, token, "agent.agents.instance_reconfigurations", json_object(json_kv("instance_id", inst)))
			return
		case "cancel-reconfiguration":
			if inst == "" { print_agent_help([]string{"agents"}); return }
			list_response, reachable := ctl_agent_local_call(endpoint, token, "agent.agents.instance_reconfigurations", json_object(json_kv("instance_id", inst)))
			if !reachable { fmt.println(`{"ok":false,"message":"local Bridge endpoint is not reachable"}`); os.exit(1) }
			params, valid, message := ctl_cancel_reconfiguration_params(inst, list_response)
			if !valid { fmt.println(ctl_error_json(message)); os.exit(1) }
			ctl_agent_call_exit(endpoint, token, "agent.agents.instance_reconfiguration_cancel", params)
			return
		}
		print_agent_help([]string{"agents"})
	case "new-instance":
		agent_id := pos(tokens, 1)
		if agent_id == "" { print_agent_help([]string{"agents"}); return }
		fields := make([dynamic]string)
		append(&fields, json_kv("agent_id", agent_id))
		if v := option_value(args, "--project", ""); v != "" do append(&fields, json_kv("project_id", v))
		if v := option_value(args, "--bridge", ""); v != "" do append(&fields, json_kv("bridge_id", v))
		if v := option_value(args, "--provider", ""); v != "" do append(&fields, json_kv("provider", v))
		if v := option_value(args, "--model", ""); v != "" do append(&fields, json_kv("model", v))
		if v := option_value(args, "--chain", ""); v != "" do append(&fields, json_kv("chain_id", v))
		ctl_append_provider_group_fields(&fields, args)
		ctl_agent_call(endpoint, token, "agent.agents.new_instance", json_object_from_slice(fields[:]))
	case "force-stop", "force-restart":
		inst := pos(tokens, 1)
		if inst == "" { print_agent_help([]string{"agents"}); return }
		method := "agent.agents.instance_force_stop" if verb == "force-stop" else "agent.agents.instance_force_restart"
		ctl_agent_call_exit(endpoint, token, method, ctl_instance_lifecycle_params(verb, inst, args))
	case "start", "stop", "restart":
		inst := pos(tokens, 1)
		if inst == "" { print_agent_help([]string{"agents"}); return }
		method := "agent.agents.instance_start"
		if verb == "stop" do method = "agent.agents.instance_stop"
		if verb == "restart" do method = "agent.agents.instance_restart"
		ctl_agent_call(endpoint, token, method, ctl_instance_lifecycle_params(verb, inst, args))
	case:
		print_agent_help([]string{"agents"})
	}
}

// ---- task-chain ---------------------------------------------------------
ctl_v2_task_chain :: proc(endpoint, token: string, tokens, args: []string) {
	verb := pos(tokens, 0)
	switch verb {
	case "", "list":
		fields := make([dynamic]string)
		defer delete(fields)
		if has_flag(args, "--mine") do append(&fields, json_kv_raw("coordinated_by_me", "true"))
		if has_flag(args, "--pinned") do append(&fields, json_kv_raw("pinned", "true"))
		if v := option_value(args, "--project", ""); v != "" do append(&fields, json_kv("project_id", v))
		ctl_agent_call_and_decrypt(endpoint, token, "agent.task_chain.list", json_object_from_slice(fields[:]), args)
	case "create":
		title := option_value(args, "--title", pos(tokens, 1))
		if title == "" { print_agent_help([]string{"task-chain"}); return }
		params := ctl_agentmode_task_chain_create_params(args, pos(tokens, 1))
		defer delete(params)
		ctl_agent_call(endpoint, token, "agent.task_chain.create", params)
	case "show":
		cid := option_value(args, "--chain", pos(tokens, 1))
		if cid != "" { ctl_agent_call_and_decrypt(endpoint, token, "agent.task_chain.show", json_object(json_kv("chain_id", cid)), args) }
		else { ctl_agent_call_and_decrypt(endpoint, token, "agent.task_chain.show", "{}", args) }
	case "set-title":
		title := option_value(args, "--title", pos(tokens, 1))
		if title == "" { print_agent_help([]string{"task-chain"}); return }
		// REQ-VCAP-4: check the PLAINTEXT budget before encrypting, so the error
		// is in the units the caller controls (the Hub only sees ciphertext).
		if !is_vault_armored(title) && !ctl_check_plaintext_cap("chain title", title, CTL_CHAIN_TITLE_MAX_BYTES) { os.exit(1) }
		keyring := ctl_vault_keyring_for_write(args)
		if !is_vault_armored(title) {
			title = ctl_seal_or_exit(title, keyring)
		}
		fields := make([dynamic]string)
		defer delete(fields)
		append(&fields, json_kv("title", title))
		if v := option_value(args, "--chain", ""); v != "" do append(&fields, json_kv("chain_id", v))
		ctl_agent_call(endpoint, token, "agent.task_chain.set_title", json_object_from_slice(fields[:]))
	case "set-description":
		// Any authenticated agent of the owner; pass "" to clear. --chain defaults to your chain.
		desc := option_value(args, "--description", pos(tokens, 1))
		if has_flag(args, "--stdin") { data, err := os.read_entire_file("/dev/stdin", context.allocator); if err == nil do desc = string(data) }
		// REQ-VCAP-4: check the PLAINTEXT budget before encrypting, so the error
		// is in the units the caller controls (the Hub only sees ciphertext).
		if !is_vault_armored(desc) && !ctl_check_plaintext_cap("chain description", desc, CTL_CHAIN_DESCRIPTION_MAX_BYTES) { os.exit(1) }
		keyring := ctl_vault_keyring_for_write(args)
		if desc != "" && !is_vault_armored(desc) {
			desc = ctl_seal_or_exit(desc, keyring)
		}
		fields := make([dynamic]string)
		defer delete(fields)
		append(&fields, json_kv("description", desc))
		if v := option_value(args, "--chain", ""); v != "" do append(&fields, json_kv("chain_id", v))
		ctl_agent_call(endpoint, token, "agent.task_chain.set_description", json_object_from_slice(fields[:]))
	case "update":
		// Chain cap (REQ-SCHED-34): coordinator only, enforced hub-side.
		fields := ctl_chain_cap_fields(args)
		defer delete(fields)
		if len(fields) == 0 { print_agent_help([]string{"task-chain"}); return }
		if v := option_value(args, "--chain", pos(tokens, 1)); v != "" do append(&fields, json_kv("chain_id", v))
		ctl_agent_call(endpoint, token, "agent.task_chain.update", json_object_from_slice(fields[:]))
	case "set-status", "status":
		status := option_value(args, "--status", pos(tokens, 1))
		if status == "" { print_agent_help([]string{"task-chain"}); return }
		fields := make([dynamic]string)
		defer delete(fields)
		append(&fields, json_kv("status", status))
		if v := option_value(args, "--chain", ""); v != "" do append(&fields, json_kv("chain_id", v))
		ctl_agent_call(endpoint, token, "agent.task_chain.set_status", json_object_from_slice(fields[:]))
	case "knowledge-check":
		// REQ-TOPQ-5: show the chain's knowledge check, or close it.
		params := ctl_knowledge_check_params(args, pos(tokens, 1))
		if params == "" { print_agent_help([]string{"task-chain"}); os.exit(2) }
		ctl_agent_call_and_decrypt(endpoint, token, "agent.task_chain.knowledge_check", params, args)
	case "archive-readiness":
		id, after := chain_archive_cli_params(args,pos(tokens,1))
		ctl_agent_call_and_decrypt(endpoint,token,"agent.task_chain.archive_readiness",json_object(json_kv("chain_id",id),json_kv("after",after)),args)
	case "archive":
		cid := option_value(args, "--chain", pos(tokens, 1))
		fields := make([dynamic]string)
		defer delete(fields)
		append(&fields, json_kv("status", "archived"))
		if cid != "" do append(&fields, json_kv("chain_id", cid))
		ctl_agent_call(endpoint, token, "agent.task_chain.set_status", json_object_from_slice(fields[:]))
	case "unarchive":
		cid := option_value(args, "--chain", pos(tokens, 1))
		fields := make([dynamic]string)
		defer delete(fields)
		append(&fields, json_kv("status", "active"))
		if cid != "" do append(&fields, json_kv("chain_id", cid))
		ctl_agent_call(endpoint, token, "agent.task_chain.set_status", json_object_from_slice(fields[:]))
	case "publish":
		// Any authenticated agent of the owner (enforced hub-side). Flips Draft -> Published and
		// cascades Published to its tasks, which is what makes them schedulable.
		cid := option_value(args, "--chain", pos(tokens, 1))
		if cid == "" { print_agent_help([]string{"task-chain"}); return }
		// Task System v2: publish validates every task's brief; a 422
		// brief_incomplete is rendered per task (taskv2_cmds.odin) and exits 1.
		response, ok := ctl_agent_local_call(endpoint, token, "agent.task_chain.publish", json_object(json_kv("chain_id", cid)))
		if !ok { fmt.println(`{"ok":false,"message":"local Bridge endpoint is not reachable"}`); os.exit(1) }
		ctl_publish_print_and_exit(response)
	case "pin":
		cid := option_value(args, "--chain", pos(tokens, 1))
		if cid == "" { print_agent_help([]string{"task-chain"}); return }
		ctl_agent_call(endpoint, token, "agent.task_chain.pin", json_object(json_kv("chain_id", cid), json_kv_raw("pinned", "true")))
	case "unpin":
		cid := option_value(args, "--chain", pos(tokens, 1))
		if cid == "" { print_agent_help([]string{"task-chain"}); return }
		ctl_agent_call(endpoint, token, "agent.task_chain.pin", json_object(json_kv("chain_id", cid), json_kv_raw("pinned", "false")))
	case "directory", "directories":
		ctl_task_chains_command(tokens, args)
	case "fleet", "fleets":
		ctl_v2_task_chain_fleet(endpoint, token, tokens[1:], args)
	case "token-usage", "usage":
		ctl_task_chain_token_usage(Ctl_Transport{kind = .Agent, agent_endpoint = endpoint, agent_token = token}, tokens[1:], args)
	case "summary", "set-summary":
		ctl_v2_task_chain_summary(endpoint, token, tokens[1:], args)
	case "propose":
		ctl_v2_task_chain_propose(endpoint, token, tokens[1:], args)
	case "decide", "proposal":
		cid := option_value(args, "--chain", option_value(args, "--chain-id", pos(tokens, 1)))
		decision := strings.trim_space(option_value(args, "--decision", ""))
		if cid == "" || (decision != "approve" && decision != "reject") {
			fmt.println(`{"ok":false,"message":"task-chain decide requires --chain <id> --decision approve|reject [--reason <text>]"}`)
			os.exit(1)
		}
		body := Ctl_Proposal_Decide_Body{decision = decision, reason = option_value(args, "--reason", "")}
		params := ctl_agent_rest_params_or_exit({method = .POST, path = ctl_api("task-chains", cid, "proposal", "decide"), body = httpc.json_body(body)})
		ctl_agent_call_task(endpoint, token, "agent.rest.request", params, args)
	case "graph", "depend", "remove-dependency", "scope", "complete":
		// Mixed-work graph verbs: same parser as user mode, relayed through the
		// authenticated agent.work.* Bridge routes (Hub enforces same-owner access and data guards).
		ctl_mixed_work_command(Ctl_Transport{kind = .Agent, agent_endpoint = endpoint, agent_token = token}, verb, args, pos(tokens, 1))
	case:
		print_agent_help([]string{"task-chain"})
	}
}

ctl_v2_task_chain_fleet :: proc(endpoint, token: string, tokens, args: []string) {
	if has_flag(args, "--help") || has_flag(args, "-h") || (len(tokens) > 0 && tokens[0] == "help") {
		print_help_task_chain_fleet()
		return
	}
	sub := pos(tokens, 0)
	if sub == "" || sub == "list" {
		chain_id := pos(tokens, 1)
		if chain_id == "" do chain_id = option_value(args, "--chain", option_value(args, "--chain-id", ""))
		if chain_id == "" {
			res, ok := ctl_agent_local_call(endpoint, token, "agent.context.get", "{}")
			if ok {
				chain_id = extract_json_string_unescaped(res, "chain_id", "")
			}
		}
		if chain_id == "" {
			fmt.println("usage: ham-ctl task-chain fleet list <chain-id>")
			return
		}
		ctl_agent_rest(endpoint, token, {method = .GET, path = ctl_api("task-chains", chain_id, "fleets")})
		return
	}
	if sub == "pause" || sub == "resume" {
		// REQ-TV2-5: stop/restart NEW dispatch to a row; live leases continue.
		chain_id := pos(tokens, 1)
		if chain_id == "" do chain_id = option_value(args, "--chain", option_value(args, "--chain-id", ""))
		if chain_id == "" {
			if res, ok := ctl_agent_local_call(endpoint, token, "agent.context.get", "{}"); ok do chain_id = extract_json_string_unescaped(res, "chain_id", "")
		}
		agent_id := option_value(args, "--agent", option_value(args, "--agent-id", ""))
		if chain_id == "" || agent_id == "" {
			fmt.printfln("usage: ham-ctl task-chain fleet %s [<chain-id>] --agent <agent_id>", sub)
			return
		}
		ctl_agent_rest(endpoint, token, {method = .POST, path = ctl_api("task-chains", chain_id, "fleets", agent_id, sub)})
		return
	}
	if sub == "set" {
		chain_id := pos(tokens, 1)
		if chain_id == "" do chain_id = option_value(args, "--chain", option_value(args, "--chain-id", ""))
		if chain_id == "" {
			res, ok := ctl_agent_local_call(endpoint, token, "agent.context.get", "{}")
			if ok {
				chain_id = extract_json_string_unescaped(res, "chain_id", "")
			}
		}
		agent_id := option_value(args, "--agent", option_value(args, "--agent-id", ""))
		bm_file, _ := ctl_read_json_file_flag(args, "--bridge-models-file")
		body, body_ok := ctl_v2_fleet_set_body(args, bm_file)
		if chain_id == "" || agent_id == "" || !body_ok {
			fmt.println("usage: ham-ctl task-chain fleet set <chain-id> --agent <agent_id> --capacity <N> [--bridge <id>] [--provider <p>] [--model <m>] [--provider-group <pg_id> [--strategy <s>]] [--bridge-models <json>]")
			return
		}
		ctl_agent_rest(endpoint, token, {method = .PUT, path = ctl_api("task-chains", chain_id, "fleets", agent_id), body = httpc.json_body(body)})
		return
	}
	// Fallback: if sub is a chain_id
	chain_id := sub
	ctl_agent_rest(endpoint, token, {method = .GET, path = ctl_api("task-chains", chain_id, "fleets")})
}

// ---- task (one command per action) --------------------------------------
ctl_v2_task :: proc(endpoint, token: string, tokens, args: []string) {
	verb := pos(tokens, 0)
	switch verb {
	case "", "list":
		fields := make([dynamic]string)
		if v := option_value(args, "--chain", ""); v != "" do append(&fields, json_kv("chain_id", v))
		ctl_agent_call_task(endpoint, token, "agent.task.list", json_object_from_slice(fields[:]), args)
	case "show":
		tid := pos(tokens, 1)
		if tid == "" { print_agent_help([]string{"task"}); return }
		fields := make([dynamic]string)
		append(&fields, json_kv("task_id", tid))
		if v := option_value(args, "--chain", ""); v != "" do append(&fields, json_kv("chain_id", v))
		ctl_agent_call_task(endpoint, token, "agent.task.show", json_object_from_slice(fields[:]), args)
	case "comments":
		tid := pos(tokens, 1)
		if tid == "" { print_agent_help([]string{"task"}); return }
		fields := make([dynamic]string)
		append(&fields, json_kv("task_id", tid))
		if v := option_value(args, "--chain", ""); v != "" do append(&fields, json_kv("chain_id", v))
		if v := option_value(args, "--last", ""); v != "" do append(&fields, json_kv("last", v))
		ctl_agent_call_task(endpoint, token, "agent.task.comments", json_object_from_slice(fields[:]), args)
	case "create":
		title := option_value(args, "--title", "")
		if title == "" { print_agent_help([]string{"task"}); return }
		// REQ-CLI-2: --priority was advertised on create, accepted, and never sent.
		// Reject a bad value here rather than forwarding it — silently seating an
		// unrecognised priority at p2 is the defect this fixes, not the fix.
		if v := option_value(args, "--priority", ""); v != "" {
			if !ctl_valid_task_priority(v) {
				fmt.printfln("usage: --priority must be one of p0, p1, p2 (got %q)", v)
				return
			}
		}
		if !ctl_task_reviewer_flags_valid(args, false) do return
		if !ctl_task_create_assignee_valid(args) do return
		params := ctl_agentmode_task_create_params(args)
		ctl_agent_call(endpoint, token, "agent.task.create", params)
	case "comment":
		tid := pos(tokens, 1)
		body := option_value(args, "--body", "")
		if has_flag(args, "--stdin") { data, err := os.read_entire_file("/dev/stdin", context.allocator); if err == nil do body = string(data) }
		if tid == "" || body == "" { print_agent_help([]string{"task"}); return }
		params := ctl_agentmode_task_comment_params(tid, body, args)
		ctl_agent_call(endpoint, token, "agent.task.comment", params)
	case "depend":
		tid := pos(tokens, 1)
		on := option_value(args, "--on", option_value(args, "--depends-on", ""))
		if tid == "" { print_agent_help([]string{"task"}); return }
		kind, prereq, msg := ctl_task_depend_target(on)
		switch kind {
		case .Invalid:
			ctl_print_error_exit(msg)
		case .Task:
			ctl_agent_call_task(endpoint, token, "agent.task.depend", json_object(json_kv("task_id", tid), json_kv("depends_on_task_id", prereq)), args)
		case .Workflow_Run:
			// A whole workflow run is a chain-level graph prerequisite (the canonical
			// mixed-work edge), not a ticket row: route through agent.work.depend.
			ctl_agent_call_task(endpoint, token, "agent.work.depend", ctl_task_depend_workflow_params(option_value(args, "--chain", ""), tid, prereq), args)
		}
	case "update":
		// Edit an already-created task: title/description/priority/assignee/
		// reviewers/dependencies/brief. Relayed as a PATCH to the task; only the
		// fields you pass are changed (the hub merges brief fields too). --reviewer
		// and --depends-on are comma-separated and REPLACE the whole list.
		tid := pos(tokens, 1)
		if tid == "" { print_agent_help([]string{"task"}); return }
		if !ctl_task_reviewer_flags_valid(args, true) do return
		params := ctl_agentmode_task_update_params(tid, args)
		ctl_agent_call(endpoint, token, "agent.task.update", params)
	case "publish":
		// Coordinator only. 422 brief_incomplete is rendered per task (taskv2_cmds.odin).
		tid := pos(tokens, 1)
		if tid == "" { print_agent_help([]string{"task"}); return }
		ctl_v2_task_publish(endpoint, token, tid, args)
	case "unblock":
		tid := pos(tokens, 1)
		if tid == "" { print_agent_help([]string{"task"}); return }
		ctl_v2_task_publish(endpoint, token, tid, args, unblock = true)
	case "hold", "release":
		// Owner or any of its agents (REQ-TV2-5, REQ-AUTHZ-2): hold stops new dispatch and asks a
		// current holder to checkpoint; release lets the task dispatch again.
		tid := pos(tokens, 1)
		if tid == "" { print_agent_help([]string{"task"}); return }
		ctl_v2_task_hold(endpoint, token, tid, args, release = verb == "release")
    case "control", "inspect", "reopen", "release-owner", "rereview", "force-complete", "resume":
        ctl_print_error_exit("unsupported task command; use task cancel <task-id> or lease transfer <task-id> --instance <id>")
    case "cancel":
        tid := pos(tokens, 1)
        if tid == "" { print_agent_help([]string{"task"}); return }
        ctl_v2_task_action(endpoint, token, tid, args, "cancel", ctl_v2_task_cancel_body(args))
	case "recheck":
		// Owner or any of its agents: recompute gate, readiness, dispatch and merge-back.
		tid := pos(tokens, 1)
		if tid == "" { print_agent_help([]string{"task"}); return }
		ctl_v2_task_action(endpoint, token, tid, args, "recheck", ctl_empty_object_body())
	case "fetch":
		ctl_v2_task_fetch(endpoint, token, tokens, args)
	case "token-usage", "usage":
		// Read-only (REQ-TTU-4): the task's token usage, work and review kept separate.
		ctl_task_token_usage(Ctl_Transport{kind = .Agent, agent_endpoint = endpoint, agent_token = token}, tokens[1:], args)
	case "readiness":
		// Read-only: per-edge prerequisite state, merge state and why it is unsatisfied.
		tid := pos(tokens, 1)
		if tid == "" { print_agent_help([]string{"task"}); return }
		ctl_agent_call_task(endpoint, token, "agent.task.readiness", json_object(json_kv("task_id", tid)), args)
	case:
		print_agent_help([]string{"task"})
	}
}

// ---- chat (send --to user|<instance-id>, read) --------------------------
ctl_v2_chat :: proc(endpoint, token: string, tokens, args: []string) {
	verb := pos(tokens, 0)
	switch verb {
	case "", "read":
		ctl_agentmode_chat_fetch(endpoint, token, "read", args)
	case "send":
		to := option_value(args, "--to", "")
		body := option_value(args, "--body", "")
		if has_flag(args, "--stdin") { data, err := os.read_entire_file("/dev/stdin", context.allocator); if err == nil do body = string(data) }
		if to == "" || body == "" { print_agent_help([]string{"chat"}); return }
		// to == "user" or an agent-instance-id; the bridge routes accordingly.
		params := ctl_agentmode_channel_reply_params(endpoint,token,to,body,args)
		ctl_agent_call_task(endpoint, token, "agent.chat.send", params, args)
	case "set-title":
		// DEPRECATED (REQ-TN-E): renames the agent's OWN bound conversation. Kept so
		// existing callers do not break; agents name work with `task-chain set-title`.
		title := option_value(args, "--title", pos(tokens, 1))
		if title == "" { print_agent_help([]string{"chat"}); return }
		params := ctl_agentmode_chat_set_title_params(title, args)
		ctl_agent_call_task(endpoint, token, "agent.conversation.set_title", params, args)
	case:
		print_agent_help([]string{"chat"})
	}
}

// ---- artifact -----------------------------------------------------------
ctl_v2_artifact :: proc(endpoint, token: string, tokens, args: []string) {
	verb := pos(tokens, 0)
	// artifact verbs keep their existing param shapes; only the method prefix
	// changed (artifacts -> artifact). Delegate to the shared impl.
	ctl_agentmode_artifacts_v2(endpoint, token, verb, tokens, args)
}

// ctl_v2_json_string_array builds "key":["a","b"] from a comma list.
ctl_v2_json_string_array :: proc(key, csv: string) -> string {
	parts := strings.split(csv, ",")
	defer delete(parts)
	b := strings.builder_make()
	strings.write_byte(&b, '"'); strings.write_string(&b, key); strings.write_string(&b, "\":[")
	for p, i in parts {
		if i > 0 do strings.write_byte(&b, ',')
		strings.write_byte(&b, '"'); strings.write_string(&b, strings.trim_space(p)); strings.write_byte(&b, '"')
	}
	strings.write_byte(&b, ']')
	return strings.to_string(b)
}

// collect_multi_values gathers the values for one or more flag spellings,
// supporting BOTH repeated flags (`--agent a --agent b`) AND comma-separated
// values (`--agent a,b`). Blank tokens are skipped. The returned slice is
// caller-owned. Pure (no I/O) so the memory param-builder stays unit-testable.
collect_multi_values :: proc(args: []string, names: ..string) -> [dynamic]string {
	out := make([dynamic]string)
	for i := 0; i + 1 < len(args); i += 1 {
		matched := false
		for name in names { if args[i] == name { matched = true; break } }
		if !matched do continue
		for part in strings.split(args[i + 1], ",") {
			token := strings.trim_space(part)
			if token != "" do append(&out, token)
		}
	}
	return out
}

// collect_option_labels reads the answer buttons of `chat send`. A label may hold
// a comma: --option is one label as written, and --options also takes a JSON
// array. In a comma list, ", " stays inside a label when the list also has a
// bare comma ("Yes, share it,No") or the flag is repeated; "Yes, No" alone is
// still two labels.
collect_option_labels :: proc(args: []string) -> [dynamic]string {
	LISTS := [?]string{"--options", "--expected-answers", "--choices"}
	out := make([dynamic]string)
	lists := 0
	for i := 0; i + 1 < len(args); i += 1 do if slice.contains(LISTS[:], args[i]) do lists += 1
	add :: proc(out: ^[dynamic]string, label: string) {
		if text := strings.trim_space(label); text != "" do append(out, text)
	}
	for i := 0; i + 1 < len(args); i += 1 {
		value := args[i + 1]
		if args[i] == "--option" { add(&out, value); i += 1; continue }
		if !slice.contains(LISTS[:], args[i]) do continue
		i += 1
		if strings.has_prefix(strings.trim_space(value), "[") {
			labels: []string
			if json.unmarshal(transmute([]byte)value, &labels, allocator = context.temp_allocator) == nil {
				for label in labels do add(&out, label)
				continue
			}
		}
		bare := false
		for at in 0 ..< len(value) do if value[at] == ',' && at + 1 < len(value) && value[at + 1] != ' ' do bare = true
		keep := bare || lists > 1
		start := 0
		for at in 0 ..< len(value) {
			if value[at] != ',' || (keep && at + 1 < len(value) && value[at + 1] == ' ') do continue
			add(&out, value[start:at])
			start = at + 1
		}
		add(&out, value[start:])
	}
	return out
}

// json_string_array_field builds `"key":["a","b"]` from a list of already-split
// values, JSON-escaping each. An empty list yields `"key":[]`. Pure helper used
// by the memory propose param-builder so empty vs one vs many ids are explicit.
json_string_array_field :: proc(key: string, values: []string) -> string {
	b := strings.builder_make()
	strings.write_byte(&b, '"'); json_write_string(&b, key); strings.write_string(&b, "\":[")
	for v, i in values {
		if i > 0 do strings.write_byte(&b, ',')
		strings.write_byte(&b, '"'); json_write_string(&b, v); strings.write_byte(&b, '"')
	}
	strings.write_byte(&b, ']')
	return strings.to_string(b)
}

// ctl_v2_assignee_field builds the Task System v2 `"assignee":"<agent_id>"` field.
// Instance pins were removed: only durable agent ids (agt_…) are accepted; an
// inst_… value is rejected earlier by ctl_task_reviewer_flags_valid.
ctl_v2_assignee_field :: proc(id: string) -> string {
	return json_kv("assignee", strings.trim_space(id))
}

// ctl_v2_reviewers_field builds the Task System v2 `"reviewers":[agent_id,…]`
// field from every `--reviewer` occurrence (repeatable AND comma-separated), so a
// task can carry MULTIPLE reviewers. Blank ids are skipped; `--reviewer ""` still
// emits an empty array so callers can CLEAR the reviewer list explicitly.
ctl_v2_reviewers_field :: proc(args: []string) -> string {
	ids := collect_multi_values(args, "--reviewer", "--reviewer-agent-id")
	defer delete(ids)
	return json_string_array_field("reviewers", ids[:])
}

// ctl_v2_reviewers is the reviewers list of ctl_v2_reviewers_field for a hub
// request body (temp-allocated; empty, not nil-equivalent, for `--reviewer ""`).
ctl_v2_reviewers :: proc(args: []string) -> []string {
	ids := ctl_multi_values(args, "--reviewer", "--reviewer-agent-id")
	if ids == nil do return make([]string, 0, context.temp_allocator)
	return ids
}

// ctl_task_actor_id_is_instance reports whether a --assignee/--reviewer value is a
// live instance id (inst_…), which Task System v2 no longer accepts as a task actor.
ctl_task_actor_id_is_instance :: proc(id: string) -> bool {
	return strings.has_prefix(strings.trim_space(id), "inst_")
}

ctl_task_reviewer_flags_valid :: proc(args: []string, allow_disable: bool) -> bool {
	if has_flag(args, "--require-user-approval") && has_flag(args, "--no-require-user-approval") {
		fmt.println("--require-user-approval and --no-require-user-approval are mutually exclusive")
		return false
	}
	if has_flag(args, "--no-require-user-approval") && !allow_disable {
		fmt.println("--no-require-user-approval is only valid for task update")
		return false
	}
	if has_flag(args, "--assignee-agent-instance-id") || has_flag(args, "--reviewer-agent-instance-id") {
		fmt.println("--assignee-agent-instance-id / --reviewer-agent-instance-id were removed in Task System v2: tasks target durable agent ids (agt_...), not instances; use --assignee / --reviewer <agt_id>")
		return false
	}
	if a := option_value(args, "--assignee", option_value(args, "--assignee-agent-id", "")); ctl_task_actor_id_is_instance(a) {
		fmt.printfln("--assignee must be a durable agent id (agt_...), got instance id %q: instance pins were removed in Task System v2", strings.trim_space(a))
		return false
	}
	if has_flag(args, "--reviewer") || has_flag(args, "--reviewer-agent-id") {
		ids := collect_multi_values(args, "--reviewer", "--reviewer-agent-id")
		defer delete(ids)
		for id in ids {
			// `user` asks for the owner's approval (same as --require-user-approval).
			if id == "user_proxy" {
				fmt.println("--reviewer accepts durable agent IDs (agt_...) or `user`; user_proxy was removed")
				return false
			}
			if ctl_task_actor_id_is_instance(id) {
				fmt.printfln("--reviewer must be durable agent ids (agt_...), got instance id %q: instance pins were removed in Task System v2", id)
				return false
			}
		}
	}
	if bad, ok := ctl_review_focus_flags_valid(args); !ok {
		fmt.printfln("--review-focus must be <agent-id>=<what to check>, got %q", bad)
		return false
	}
	return true
}

// ctl_task_create_assignee_valid (REQ-SCHED-3): every task names its assignee
// agent. Without --assignee the brief file must carry one; a file is checked by
// the hub (assignee_required) so it is only read once. Prints the usage error.
ctl_task_create_assignee_valid :: proc(args: []string) -> bool {
	if strings.trim_space(option_value(args, "--assignee", option_value(args, "--assignee-agent-id", ""))) != "" do return true
	if option_value(args, "--brief-file", "") != "" do return true
	fmt.println(`{"ok":false,"code":"assignee_required","message":"--assignee <agt_…> is required: every task names the agent that works it"}`)
	return false
}

agent_mode_endpoint :: proc(args: []string) -> string {
	if v := option_value(args, "--bridge-endpoint", ""); v != "" do return v
	if v := os.get_env_alloc("HEIMDALL_BRIDGE_ENDPOINT", context.allocator); v != "" do return v
	// No Bridge: a seat from `ham-ctl join` selects direct mode (direct_mode.odin).
	if ctl_direct_mode_available(args) do return CTL_DIRECT_ENDPOINT
	return ""
}

agent_mode_token :: proc(args: []string) -> string {
	if v := option_value(args, "--agent-token", ""); v != "" do return v
	if v := os.get_env_alloc("HEIMDALL_AGENT_TOKEN", context.allocator); v != "" do return v
	return ""
}

ctl_agentmode_context :: proc(endpoint, token: string, args: []string) {
	_ = args
	ctl_agent_call(endpoint, token, "agent.context.get", "{}")
}

ctl_agentmode_chat_fetch :: proc(endpoint, token, action: string, args: []string) {
	fields := make([dynamic]string)
	append(&fields, json_kv_raw("limit", option_value(args, "--limit", "50")))
	if cursor := option_value(args, "--since", option_value(args, "--cursor", "")); cursor != "" do append(&fields, json_kv("cursor", cursor))
	
	is_read := action == "read" || action == "read-messages"
	
	// Default low-noise
	unread_only := true
	receiver_only := true
	include_outgoing := false
	include_debug := false
	mark_read := is_read

	if has_flag(args, "--include-read") {
		unread_only = false
	}
	
	if has_flag(args, "--transcript") || has_flag(args, "--all") {
		unread_only = false
		receiver_only = false
		include_outgoing = true
		include_debug = true
		mark_read = false // a history view is observation, not consumption
	}
	
	if has_flag(args, "--include-outgoing") do include_outgoing = true
	if has_flag(args, "--include-debug") do include_debug = true

	if unread_only { append(&fields, json_kv_raw("unread_only", "true")) } else { append(&fields, json_kv_raw("unread_only", "false")) }
	if receiver_only { append(&fields, json_kv_raw("receiver_only", "true")) } else { append(&fields, json_kv_raw("receiver_only", "false")) }
	if mark_read { append(&fields, json_kv_raw("mark_read", "true")) } else { append(&fields, json_kv_raw("mark_read", "false")) }
	
	if include_outgoing { append(&fields, json_kv_raw("include_outgoing", "true")) } else { append(&fields, json_kv_raw("include_outgoing", "false")) }
	if include_debug { append(&fields, json_kv_raw("include_debug", "true")) } else { append(&fields, json_kv_raw("include_debug", "false")) }

	// Optional cross-agent read: read another agent's inbox (same owner user).
	// Omitted -> the hub reads the caller's own inbox exactly as before.
	target := option_value(args, "--agent-instance-id", "")
	if target != "" do append(&fields, json_kv("target_instance_id", target))

	ctl_agent_call_task(endpoint, token, "agent.chat.read", json_object_from_slice(fields[:]), args)
}

// artifact_require_ok prints a non-ok response and exits NON-ZERO (REQ-JSONX-3).
//
// Every artifact path used to `return` here, so a failed lookup printed its error and
// still exited 0:
//
//     $ ham-ctl artifact content art_doesnotexist000; echo $?
//     {"ok":false,"error":{"code":"hub_error","message":"...artifact not found..."}}
//     0
//
// A script or agent branching on the exit code read that as a clean read. Note the
// bounds-check panic was never the swallowed case -- an Odin trap exits 132, and `$?`
// only reads 0 for it inside a pipeline, where POSIX hands back the LAST command's
// status. This error path is the one that genuinely reported success on failure.
//
// SHARED by the artifact and memory command families (REQ-CTL-EXIT-1). The `memory`
// paths carried the byte-identical swallow and now call this too, so the name is the
// only artifact-specific thing left about it -- deliberately not renamed, because that
// would touch every call site and is not worth the churn.
//
// Both families kept the same asymmetry before this: an unreachable ENDPOINT already
// exited 1, while a hub response of `"ok":true` absent -- not found, not permitted, bad
// id -- printed the error and returned success. Only the endpoint half was ever right.
artifact_require_ok :: proc(response: string) {
	if strings.contains(response, `"ok":true`) do return
	fmt.println(response)
	os.exit(1)
}

// artifact_verify_written checks the POSTCONDITION of a download rather than trusting
// the write's return (REQ-JSONX-4): `artifact download` must either leave a
// byte-complete file behind or fail loudly. A short or missing file reported as a
// successful download is a defect in its own right, so it exits non-zero here.
artifact_verify_written :: proc(path: string, expected: int) {
	f, open_err := os.open(path)
	if open_err != nil {
		fmt.println(ctl_error_json("artifact was not written", json_kv("path", path)))
		os.exit(1)
	}
	defer os.close(f)
	size, size_err := os.file_size(f)
	if size_err != nil || int(size) != expected {
		fmt.printf(
			"{\"ok\":false,\"message\":\"artifact written incompletely\",\"path\":\"%s\",\"expected_bytes\":%d,\"written_bytes\":%d}\n",
			path,
			expected,
			size,
		)
		os.exit(1)
	}
}

ctl_agent_artifact_call_and_decrypt :: proc(endpoint, token, method, params_json: string, args: []string) {
	response, ok := ctl_agent_local_call(endpoint, token, method, params_json)
	if !ok { fmt.println(`{"ok":false,"message":"local Bridge endpoint is not reachable"}`); os.exit(1) }
	artifact_require_ok(response)
	keyring, key_ok := ctl_read_vault_keyring(args, context.temp_allocator)
	decrypted_json := ctl_decrypt_json_string(response, keyring, key_ok)
	defer delete(decrypted_json)
	fmt.println(decrypted_json)
	if strings.contains(response, `"ok":false`) do os.exit(1)
}

// ctl_artifact_content_size_error checks the PLAINTEXT artifact size before sealing:
// the Hub only sees the armored envelope, so the exact 15 MiB decoded limit
// (contracts.ARTIFACT_MAX_CONTENT_BYTES) can only be enforced here.
ctl_artifact_content_size_error :: proc(n: int) -> string {
	if n <= contracts.ARTIFACT_MAX_CONTENT_BYTES do return ""
	return fmt.tprintf("artifact content is too large: %d bytes, maximum is %s", n, contracts.ARTIFACT_MAX_CONTENT_LABEL)
}

ctl_agentmode_artifact_create_params :: proc(args: []string) -> string {
	name := option_value(args, "--name", "")
	kind := option_value(args, "--kind", "markdown")
	content := option_value(args, "--content", "")
	content_base64 := ""
	content_type := option_value(args, "--content-type", "")
	if flags_err := html_bundle_flags_error(args, kind); flags_err != "" {
		fmt.println(ctl_error_json(flags_err))
		os.exit(1)
	}
	if kind == HTML_BUNDLE_KIND {
		// REQ-BUNDLE-1/2: package --directory or validate --file into one ZIP with the
		// manifest; the archive bytes are sealed below exactly like any --file payload.
		bundle, bundle_err := html_bundle_package_from_args(args, context.temp_allocator)
		if bundle_err != "" {
			fmt.println(ctl_error_json(fmt.tprintf("html-bundle: %s", bundle_err)))
			os.exit(1)
		}
		for link in bundle.skipped_symlinks do fmt.eprintf("html-bundle: skipped %q (symbolic links and special files are not packed)\n", link)
		content_base64 = base64.encode(bundle.zip)
		content_type = HTML_BUNDLE_CONTENT_TYPE
	} else if file_path := option_value(args, "--file", ""); file_path != "" {
		data, err := os.read_entire_file(file_path, context.allocator)
		if err != nil {
			fmt.println(ctl_error_json(fmt.tprintf("cannot read --file %q: %v", file_path, err)))
			os.exit(1)
		}
		if size_err := ctl_artifact_content_size_error(len(data)); size_err != "" {
			fmt.println(ctl_error_json(size_err))
			os.exit(1)
		}
		content_base64 = base64.encode(data)
	}
	if has_flag(args, "--stdin") {
		data, err := os.read_entire_file("/dev/stdin", context.allocator)
		if err == nil {
			if size_err := ctl_artifact_content_size_error(len(data)); size_err != "" {
				fmt.println(ctl_error_json(size_err))
				os.exit(1)
			}
			content_base64 = base64.encode(data)
		}
	}
	if size_err := ctl_artifact_content_size_error(len(content)); content_base64 == "" && size_err != "" && !is_vault_armored(content) {
		fmt.println(ctl_error_json(size_err))
		os.exit(1)
	}
	desc := option_value(args, "--description", "")

	keyring := ctl_vault_keyring_for_write(args)
	if !is_vault_armored(name) {
		name = ctl_seal_or_exit(name, keyring)
	}
	if desc != "" && !is_vault_armored(desc) {
		desc = ctl_seal_or_exit(desc, keyring)
	}
	if content != "" && !is_vault_armored(content) {
		content = ctl_seal_or_exit(content, keyring)
	} else if content_base64 != "" {
		raw_bytes, b_err := base64.decode(content_base64, allocator = context.temp_allocator)
		if b_err == nil {
			raw_text := string(raw_bytes)
			if !is_vault_armored(raw_text) {
				enc_content := ctl_seal_or_exit(raw_text, keyring)
				content_base64 = base64.encode(transmute([]byte)enc_content, allocator = context.temp_allocator)
			}
		}
	}

	fields := make([dynamic]string)
	defer delete(fields)
	append(&fields, json_kv("name", name))
	append(&fields, json_kv("kind", kind))
	if content_base64 != "" {
		append(&fields, json_kv("content_base64", content_base64))
	} else {
		append(&fields, json_kv("content", content))
	}
	if content_type != "" do append(&fields, json_kv("content_type", content_type))
	if desc != "" do append(&fields, json_kv("description", desc))
	if p := option_value(args, "--project", option_value(args, "--project-id", "")); p != "" do append(&fields, json_kv("project_id", p))
	if ai := option_value(args, "--agent-instance", option_value(args, "--agent-instance-id", "")); ai != "" do append(&fields, json_kv("agent_instance_id", ai))
	if a := option_value(args, "--agent", option_value(args, "--agent-id", "")); a != "" do append(&fields, json_kv("agent_id", a))
	if t := option_value(args, "--task", option_value(args, "--task-id", "")); t != "" do append(&fields, json_kv("task_id", t))
	if c := option_value(args, "--chain", option_value(args, "--chain-id", "")); c != "" do append(&fields, json_kv("chain_id", c))
	return json_object_from_slice(fields[:])
}

// ctl_agentmode_artifacts_v2 is the v2 artifact dispatch: positional <artifact-id>
// and the singular `agent.artifact.*` methods.
ctl_agentmode_artifacts_v2 :: proc(endpoint, token, verb: string, tokens, args: []string) {
	switch verb {
	case "", "list":
		ctl_agent_artifact_call_and_decrypt(endpoint, token, "agent.artifact.list", ctl_agentmode_artifact_list_params(args), args)
	case "create":
		name := option_value(args, "--name", "")
		if name == "" { print_agent_help([]string{"artifact"}); return }
		params := ctl_agentmode_artifact_create_params(args)
		ctl_agent_call(endpoint, token, "agent.artifact.create", params)
	case "show":
		artifact_id := pos(tokens, 1)
		if artifact_id == "" do artifact_id = option_value(args, "--artifact-id", option_value(args, "--artifact", option_value(args, "--id", "")))
		if artifact_id == "" { print_agent_help([]string{"artifact"}); return }
		fields := make([dynamic]string)
		defer delete(fields)
		append(&fields, json_kv("artifact_id", artifact_id))
		if has_flag(args, "--with-content") do append(&fields, json_kv_raw("with_content", "true"))
		ctl_agent_artifact_call_and_decrypt(endpoint, token, "agent.artifact.show", json_object_from_slice(fields[:]), args)
	case "content", "get", "read":
		// A pinned version (@vN / --version) or a slice (--lines/--section/--file)
		// takes the local, version-aware read (REQ-ART-P2); a plain read is unchanged.
		if artifact_read_scoped(tokens, args) { artifact_run_exit(artifact_read_run(endpoint, token, tokens, args), raw = true); return }
		artifact_id := pos(tokens, 1)
		if artifact_id == "" do artifact_id = option_value(args, "--artifact-id", option_value(args, "--artifact", option_value(args, "--id", "")))
		if artifact_id == "" { print_agent_help([]string{"artifact"}); return }
		ctl_agent_artifact_content(endpoint, token, artifact_id, args)
	case "outline":
		artifact_run_exit(artifact_outline_run(endpoint, token, tokens, args))
	case "update":
		artifact_run_exit(artifact_update_run(endpoint, token, tokens, args))
	case "versions", "history":
		artifact_run_exit(artifact_versions_run(endpoint, token, tokens, args))
	case "rollback":
		artifact_run_exit(artifact_rollback_run(endpoint, token, tokens, args))
	case "patch":
		artifact_run_exit(artifact_patch_run(endpoint, token, tokens, args))
	case "comments", "threads":
		artifact_run_exit(artifact_comments_run(endpoint, token, tokens, args))
	case "comment", "reply":
		artifact_run_exit(artifact_comment_run(endpoint, token, tokens, args))
	case "mentions", "inbox":
		artifact_run_exit(artifact_mentions_run(endpoint, token, tokens, args))
	case "download":
		artifact_id := pos(tokens, 1)
		if artifact_id == "" do artifact_id = option_value(args, "--artifact-id", option_value(args, "--artifact", option_value(args, "--id", "")))
		dir := option_value(args, "--dir", option_value(args, "--out", ""))
		if artifact_id == "" || dir == "" { print_agent_help([]string{"artifact"}); return }
		ctl_agent_artifact_download(endpoint, token, artifact_id, dir, args)
	case:
		print_agent_help([]string{"artifact"})
	}
}

ctl_agentmode_artifact_list_params :: proc(args: []string) -> string {
	fields := make([dynamic]string)
	defer delete(fields)
	if p := option_value(args, "--project", option_value(args, "--project-id", "")); p != "" do append(&fields, json_kv("project_id", p))
	if ai := option_value(args, "--agent-instance", option_value(args, "--agent-instance-id", "")); ai != "" do append(&fields, json_kv("agent_instance_id", ai))
	if a := option_value(args, "--agent", option_value(args, "--agent-id", "")); a != "" do append(&fields, json_kv("agent_id", a))
	if t := option_value(args, "--task", option_value(args, "--task-id", "")); t != "" do append(&fields, json_kv("task_id", t))
	if c := option_value(args, "--chain", option_value(args, "--chain-id", "")); c != "" do append(&fields, json_kv("chain_id", c))
	if k := option_value(args, "--kind", ""); k != "" do append(&fields, json_kv("kind", k))
	if s := option_value(args, "--since", ""); s != "" do append(&fields, json_kv("since", s))
	if u := option_value(args, "--until", ""); u != "" do append(&fields, json_kv("until", u))
	if s := option_value(args, "--sort", option_value(args, "--sort-field", "")); s != "" do append(&fields, json_kv("sort", s))
	if o := option_value(args, "--order", option_value(args, "--sort-order", "")); o != "" do append(&fields, json_kv("order", o))
	if l := option_value(args, "--limit", ""); l != "" do append(&fields, json_kv_raw("limit", l))
	if cur := option_value(args, "--cursor", ""); cur != "" do append(&fields, json_kv("cursor", cur))
	if has_flag(args, "--include-deleted") do append(&fields, json_kv_raw("include_deleted", "true"))
	return json_object_from_slice(fields[:])
}

ctl_agent_artifact_content :: proc(endpoint, token, artifact_id: string, args: []string = nil) {
	response, ok := ctl_agent_local_call(endpoint, token, "agent.artifact.content", json_object(json_kv("artifact_id", artifact_id)))
	if !ok { fmt.println(`{"ok":false,"message":"local Bridge endpoint is not reachable"}`); os.exit(1) }
	artifact_require_ok(response)
	content := extract_json_string_unescaped(response, "content", "")
	keyring, key_ok := ctl_read_vault_keyring(args, context.temp_allocator)
	decrypted := ctl_decrypt_or_fallback_armored(content, keyring, key_ok, context.temp_allocator)
	fmt.print(decrypted)
}

ctl_agent_artifact_download :: proc(endpoint, token, artifact_id, dir: string, args: []string = nil) {
	meta_response, meta_ok := ctl_agent_local_call(endpoint, token, "agent.artifact.show", json_object(json_kv("artifact_id", artifact_id)))
	if !meta_ok { fmt.println(`{"ok":false,"message":"local Bridge endpoint is not reachable"}`); os.exit(1) }
	artifact_require_ok(meta_response)
	content_response, content_ok := ctl_agent_local_call(endpoint, token, "agent.artifact.content", json_object(json_kv("artifact_id", artifact_id)))
	if !content_ok { fmt.println(`{"ok":false,"message":"local Bridge endpoint is not reachable"}`); os.exit(1) }
	artifact_require_ok(content_response)
	// make_directory_all reports an error when the directory ALREADY exists, so the
	// result cannot be the failure test — treating it as one rejected every
	// pre-created --dir. What matters is the postcondition: a usable directory.
	os.make_directory_all(dir)
	if !os.is_dir(dir) { fmt.println(`{"ok":false,"message":"download directory could not be created"}`); os.exit(1) }
	ext := artifact_download_extension(meta_response, content_response)
	filename := artifact_download_random_filename(ext)
	path := path_join_agent(dir, filename)
	content := extract_json_string_unescaped(content_response, "content", "")
	keyring, key_ok := ctl_read_vault_keyring(args, context.temp_allocator)
	if is_vault_armored(content) && key_ok {
		if decrypted, res := ctl_vault_open(content, keyring, context.temp_allocator); res == .Ok {
			content = decrypted
		}
	}
	data := transmute([]byte)content
	if os.write_entire_file(path, data) != nil { fmt.println(`{"ok":false,"message":"artifact could not be written"}`); os.exit(1) }
	artifact_verify_written(path, len(data))
	b := strings.builder_make()
	strings.write_string(&b, `{"ok":true,"filename":"`); json_write_string(&b, filename)
	strings.write_string(&b, `","path":"`); json_write_string(&b, path)
	strings.write_string(&b, `","artifact_id":"`); json_write_string(&b, artifact_id)
	strings.write_string(&b, `"}`)
	fmt.println(strings.to_string(b))
}

ctl_v2_memory :: proc(endpoint, token: string, tokens, args: []string) {
	verb := pos(tokens, 0)
	switch verb {
	case "", "list":
		ctl_agent_memory_call_and_decrypt(endpoint, token, "agent.memory.list", ctl_agentmode_memory_list_params(args), args)
	case "show":
		memory_id := pos(tokens, 1)
		if memory_id == "" do memory_id = option_value(args, "--memory-id", option_value(args, "--memory", option_value(args, "--id", "")))
		if memory_id == "" { print_agent_help([]string{"memory"}); return }
		ctl_agent_memory_call_and_decrypt(endpoint, token, "agent.memory.show", json_object(json_kv("memory_id", memory_id)), args)
	case "content", "get", "read":
		memory_id := pos(tokens, 1)
		if memory_id == "" do memory_id = option_value(args, "--memory-id", option_value(args, "--memory", option_value(args, "--id", "")))
		if memory_id == "" { print_agent_help([]string{"memory"}); return }
		ctl_agent_memory_content(endpoint, token, memory_id, args)
	case "create", "update", "archive":
		req, valid, message := ctl_memory_write_request(verb, pos(tokens, 1), args)
		if !valid { fmt.println(ctl_error_json(message)); os.exit(2) }
		ctl_capability_request(req, args)
	case "propose":
		mem_type := option_value(args, "--type", "")
		title := option_value(args, "--title", "")
		if mem_type == "" || title == "" {
			fmt.println("usage: ham-ctl memory propose --type <type> --title <title> --body <text> [--description <text>] [--evidence <text>] [--supersedes <memory_id>] [--project <id> | --global] [--template <id>] [--agent <agt_id>]")
			return
		}
		if _, msg := ctl_memory_scope_flags(args); msg != "" {
			fmt.println(ctl_error_json(msg))
			os.exit(2)
		}
		params := ctl_agentmode_memory_propose_params(args)
		defer delete(params)
		ctl_agent_memory_call_and_decrypt(endpoint, token, "agent.memory.propose", params, args)
	case:
		print_agent_help([]string{"memory"})
	}
}

ctl_v2_cards :: proc(endpoint, token: string, tokens, args: []string) {
	verb := pos(tokens, 0)
	switch verb {
	case "", "list":
		ctl_agent_call(endpoint, token, "agent.cards.list", ctl_agentmode_cards_list_params(args))
	case "show", "get":
		card_id := pos(tokens, 1)
		if card_id == "" do card_id = option_value(args, "--card-id", option_value(args, "--card", option_value(args, "--id", "")))
		if card_id == "" { print_agent_help([]string{"cards"}); return }
		if has_flag(args, "--json") || has_flag(args, "--raw") {
			ctl_agent_call(endpoint, token, "agent.cards.show", json_object(json_kv("card_id", card_id)))
			return
		}
		response, ok := ctl_agent_local_call(endpoint, token, "agent.cards.show", json_object(json_kv("card_id", card_id)))
		if !ok { fmt.println(`{"ok":false,"message":"local Bridge endpoint is not reachable"}`); os.exit(1) }
		render_human_card(response)
	case "create":
		title := option_value(args, "--title", pos(tokens, 1))
		if title == "" {
			fmt.println("usage: ham-ctl cards create --title <title> [--rationale <text>] [--scope <project|global>] [--provider <provider>] [--confidence <float>] [--project <id>] [--source-refs <json>] [--operations <json>] [--guard <json>]")
			return
		}
		ctl_agent_call(endpoint, token, "agent.cards.create", ctl_agentmode_cards_create_params(title, args))
	case "discard":
		card_id := pos(tokens, 1)
		if card_id == "" do card_id = option_value(args, "--card-id", option_value(args, "--card", option_value(args, "--id", "")))
		if card_id == "" { print_agent_help([]string{"cards"}); return }
		ctl_agent_call(endpoint, token, "agent.cards.discard", json_object(json_kv("card_id", card_id)))
	case "accept":
		card_id := pos(tokens, 1)
		if card_id == "" do card_id = option_value(args, "--card-id", option_value(args, "--card", option_value(args, "--id", "")))
		if card_id == "" { print_agent_help([]string{"cards"}); return }
		ctl_agent_call(endpoint, token, "agent.cards.accept", json_object(json_kv("card_id", card_id)))
	case:
		print_agent_help([]string{"cards"})
	}
}

ctl_agentmode_action_create_params :: proc(args: []string, tokens: []string = nil) -> (string, bool) {
	type_str := option_value(args, "--type", "")
	title := option_value(args, "--title", "")
	if title == "" && tokens != nil && len(tokens) > 1 {
		title = pos(tokens, 1)
	}
	if title == "" do return "", false

	ops_json := ""
	if type_str == "memory.approve" {
		mid := option_value(args, "--memory-id", option_value(args, "--id", ""))
		if mid == "" do return "", false
		b := strings.builder_make()
		strings.write_string(&b, `[{"op":"memory.approve","memory_id":"`)
		json_write_string(&b, mid)
		strings.write_string(&b, `"}]`)
		ops_json = strings.to_string(b)
	} else if type_str == "issue.create" {
		desc := option_value(args, "--description", option_value(args, "--desc", ""))
		scope := option_value(args, "--scope", "")
		b := strings.builder_make()
		strings.write_string(&b, `[{"op":"issue.create","title":"`)
		json_write_string(&b, title)
		strings.write_string(&b, `"`)
		if desc != "" {
			strings.write_string(&b, `,"description":"`)
			json_write_string(&b, desc)
			strings.write_string(&b, `"`)
		}
		if scope != "" {
			strings.write_string(&b, `,"scope":"`)
			json_write_string(&b, scope)
			strings.write_string(&b, `"`)
		}
		strings.write_string(&b, `}]`)
		ops_json = strings.to_string(b)
	} else if type_str == "" {
		ops_json = option_value(args, "--operations", option_value(args, "--op", ""))
		if ops_json == "" do return "", false
	} else {
		ops_json = option_value(args, "--operations", option_value(args, "--op", ""))
		if ops_json == "" do return "", false
	}

	// Card title and rationale are vault content the UI decrypts (VaultText /
	// DecryptedMarkdown); they are sealed, never sent in plaintext (finding N3).
	// Operations stay readable to the hub (it executes them) EXCEPT the content
	// fields it only stores (CARD_OP_SEALED_FIELDS: issue/memory titles and bodies,
	// project name/description), which are sealed too.
	kr := ctl_vault_keyring_for_write(args)
	sealed_ops, ops_ok := ctl_seal_card_operations(ops_json, kr, context.temp_allocator)
	if !ops_ok do return "", false
	fields := make([dynamic]string)
	defer delete(fields)
	append(&fields, json_kv("title", ctl_seal_if(title, kr)))
	append(&fields, json_kv_raw("operations", sealed_ops))
	if r := option_value(args, "--rationale", ""); r != "" do append(&fields, json_kv("rationale", ctl_seal_if(r, kr)))
	if sc := option_value(args, "--scope", ""); sc != "" do append(&fields, json_kv("scope", sc))
	if p := option_value(args, "--provider", ""); p != "" do append(&fields, json_kv("provider", p))
	if c := option_value(args, "--confidence", ""); c != "" do append(&fields, json_kv_raw("confidence", c))
	if pid := option_value(args, "--project", option_value(args, "--project-id", "")); pid != "" do append(&fields, json_kv("project_id", pid))
	if sr := option_value(args, "--source-refs", ""); sr != "" do append(&fields, json_kv_raw("source_refs", sr))
	if g := option_value(args, "--guard", ""); g != "" do append(&fields, json_kv_raw("guard", g))
	if s := option_value(args, "--status", ""); s != "" do append(&fields, json_kv("status", s))
	if ttl := option_value(args, "--ttl-at", ""); ttl != "" do append(&fields, json_kv("ttl_at", ttl))
	return json_object_from_slice(fields[:]), true
}

ctl_v2_action :: proc(endpoint, token: string, tokens, args: []string) {
	verb := pos(tokens, 0)
	switch verb {
	case "create":
		params, ok := ctl_agentmode_action_create_params(args, tokens)
		if !ok {
			fmt.println("usage: ham-ctl action create (--type memory.approve --memory-id <id> --title <title> | --type issue.create --title <title> [--description <desc>] [--scope <scope>] | --title <title> --operations <json>)")
			return
		}
		ctl_agent_call(endpoint, token, "agent.cards.create", params)
	case "", "list":
		ctl_agent_call(endpoint, token, "agent.cards.list", ctl_agentmode_cards_list_params(args))
	case "show", "get":
		card_id := pos(tokens, 1)
		if card_id == "" do card_id = option_value(args, "--card-id", option_value(args, "--card", option_value(args, "--id", option_value(args, "--action-id", ""))))
		if card_id == "" { print_agent_help([]string{"action"}); return }
		if has_flag(args, "--json") || has_flag(args, "--raw") {
			ctl_agent_call(endpoint, token, "agent.cards.show", json_object(json_kv("card_id", card_id)))
			return
		}
		response, r_ok := ctl_agent_local_call(endpoint, token, "agent.cards.show", json_object(json_kv("card_id", card_id)))
		if !r_ok { fmt.println(`{"ok":false,"message":"local Bridge endpoint is not reachable"}`); os.exit(1) }
		render_human_card(response)
	case "discard":
		card_id := pos(tokens, 1)
		if card_id == "" do card_id = option_value(args, "--card-id", option_value(args, "--card", option_value(args, "--id", option_value(args, "--action-id", ""))))
		if card_id == "" { print_agent_help([]string{"action"}); return }
		ctl_agent_call(endpoint, token, "agent.cards.discard", json_object(json_kv("card_id", card_id)))
	case "accept":
		card_id := pos(tokens, 1)
		if card_id == "" do card_id = option_value(args, "--card-id", option_value(args, "--card", option_value(args, "--id", option_value(args, "--action-id", ""))))
		if card_id == "" { print_agent_help([]string{"action"}); return }
		ctl_agent_call(endpoint, token, "agent.cards.accept", json_object(json_kv("card_id", card_id)))
	case:
		print_agent_help([]string{"action"})
	}
}

ctl_agentmode_cards_list_params :: proc(args: []string) -> string {
	fields := make([dynamic]string)
	defer delete(fields)
	if s := option_value(args, "--status", ""); s != "" do append(&fields, json_kv("status", s))
	if sc := option_value(args, "--scope", ""); sc != "" do append(&fields, json_kv("scope", sc))
	if p := option_value(args, "--provider", ""); p != "" do append(&fields, json_kv("provider", p))
	if pid := option_value(args, "--project", option_value(args, "--project-id", "")); pid != "" do append(&fields, json_kv("project_id", pid))
	if l := option_value(args, "--limit", ""); l != "" do append(&fields, json_kv_raw("limit", l))
	return json_object_from_slice(fields[:])
}

ctl_agentmode_cards_create_params :: proc(title: string, args: []string) -> string {
	// Sealed like ctl_agentmode_action_create_params (finding N3).
	kr := ctl_vault_keyring_for_write(args)
	fields := make([dynamic]string)
	defer delete(fields)
	append(&fields, json_kv("title", ctl_seal_if(title, kr)))
	if r := option_value(args, "--rationale", ""); r != "" do append(&fields, json_kv("rationale", ctl_seal_if(r, kr)))
	if sc := option_value(args, "--scope", ""); sc != "" do append(&fields, json_kv("scope", sc))
	if p := option_value(args, "--provider", ""); p != "" do append(&fields, json_kv("provider", p))
	if c := option_value(args, "--confidence", ""); c != "" do append(&fields, json_kv_raw("confidence", c))
	if pid := option_value(args, "--project", option_value(args, "--project-id", "")); pid != "" do append(&fields, json_kv("project_id", pid))
	if sr := option_value(args, "--source-refs", ""); sr != "" do append(&fields, json_kv_raw("source_refs", sr))
	if ops := option_value(args, "--operations", ""); ops != "" do append(&fields, json_kv_raw("operations", ops))
	if g := option_value(args, "--guard", ""); g != "" do append(&fields, json_kv_raw("guard", g))
	if s := option_value(args, "--status", ""); s != "" do append(&fields, json_kv("status", s))
	if ttl := option_value(args, "--ttl-at", ""); ttl != "" do append(&fields, json_kv("ttl_at", ttl))
	return json_object_from_slice(fields[:])
}

// cards_op_arg pulls a string arg from an operation object, checking args.<key>
// then a top-level <key> (mirrors the hub's op_arg_string / the UI's getArg).
cards_op_arg :: proc(op_item: json.Object, key: string) -> string {
	if args, ok := op_item["args"].(json.Object); ok {
		if v, ok2 := args[key].(json.String); ok2 do return string(v)
	}
	if v, ok := op_item[key].(json.String); ok do return string(v)
	return ""
}

// cards_op_fallback_label derives a friendly CLI label for the ops that need one
// when a card omits the per-op `label` (parity with the UI's formatOpLabel). Returns
// "" for ops it doesn't special-case, so the caller falls back to the raw op name.
cards_op_fallback_label :: proc(op_name: string, op_item: json.Object) -> string {
	switch op_name {
	case "agent.update":
		id := cards_op_arg(op_item, "agent_id"); if id == "" do id = cards_op_arg(op_item, "id")
		return fmt.tprintf("Edit agent %s", id) if id != "" else "Edit agent"
	case "agent.delete":
		id := cards_op_arg(op_item, "agent_id"); if id == "" do id = cards_op_arg(op_item, "id")
		return fmt.tprintf("Archive agent %s", id) if id != "" else "Archive agent"
	case "project.delete":
		id := cards_op_arg(op_item, "project_id"); if id == "" do id = cards_op_arg(op_item, "id")
		return fmt.tprintf("Archive project %s", id) if id != "" else "Archive project"
	}
	return ""
}

render_human_card :: proc(body: string) {
	val, err := json.parse(transmute([]byte)body)
	if err != .None {
		fmt.println(body)
		return
	}
	defer json.destroy_value(val)

	root, is_obj := val.(json.Object)
	if !is_obj {
		fmt.println(body)
		return
	}

	if ok_val, has_ok := root["ok"].(json.Boolean); has_ok && !bool(ok_val) {
		fmt.println(body)
		return
	}

	card_obj := root
	if data_obj, has_data := root["data"].(json.Object); has_data {
		card_obj = data_obj
	}

	card_id := ""
	if s, ok := card_obj["card_id"].(json.String); ok do card_id = string(s)
	if card_id == "" {
		if s, ok := card_obj["id"].(json.String); ok do card_id = string(s)
	}
	if card_id == "" {
		fmt.println(body)
		return
	}

	title := ""
	if s, ok := card_obj["title"].(json.String); ok do title = string(s)

	status := ""
	if s, ok := card_obj["status"].(json.String); ok do status = string(s)

	scope := ""
	if s, ok := card_obj["scope"].(json.String); ok do scope = string(s)

	provider := ""
	if s, ok := card_obj["provider"].(json.String); ok do provider = string(s)

	rationale := ""
	if s, ok := card_obj["rationale"].(json.String); ok do rationale = string(s)

	project_id := ""
	if s, ok := card_obj["project_id"].(json.String); ok do project_id = string(s)

	ttl_at := ""
	if s, ok := card_obj["ttl_at"].(json.String); ok do ttl_at = string(s)

	confidence: f64 = 1.0
	if f, ok := card_obj["confidence"].(json.Float); ok do confidence = f
	else if i, ok := card_obj["confidence"].(json.Integer); ok do confidence = f64(i)

	fmt.printfln("Card:       %s", card_id)
	fmt.printfln("Title:      %s", title)
	fmt.printfln("Status:     %s", status)
	if scope != "" do fmt.printfln("Scope:      %s", scope)
	if provider != "" do fmt.printfln("Provider:   %s", provider)
	if confidence < 0.9999 || confidence > 1.0001 {
		fmt.printfln("Confidence: %.2f", confidence)
	}
	if project_id != "" do fmt.printfln("Project:    %s", project_id)
	if ttl_at != "" do fmt.printfln("TTL:        %s", ttl_at)
	if rationale != "" do fmt.printfln("Rationale:  %s", rationale)

	ops, has_ops := card_obj["operations"].(json.Array)
	if has_ops && len(ops) > 0 {
		fmt.println("")
		fmt.printfln("Operations (%d):", len(ops))
		for op_val, idx in ops {
			op_item, ok := op_val.(json.Object)
			if !ok do continue
			op_name := ""
			if s, ok2 := op_item["op"].(json.String); ok2 do op_name = string(s)
			if op_name == "" {
				if s, ok2 := op_item["type"].(json.String); ok2 do op_name = string(s)
			}
			label := ""
			if s, ok2 := op_item["label"].(json.String); ok2 do label = string(s)
			if label == "" do label = cards_op_fallback_label(op_name, op_item)

			if label != "" && op_name != "" {
				fmt.printfln("  %d. %s [%s]", idx + 1, label, op_name)
			} else if label != "" {
				fmt.printfln("  %d. %s", idx + 1, label)
			} else if op_name != "" {
				fmt.printfln("  %d. %s", idx + 1, op_name)
			} else {
				fmt.printfln("  %d. (unnamed operation)", idx + 1)
			}
		}
	} else {
		fmt.println("")
		fmt.println("Operations: (none)")
	}
}

ctl_agentmode_memory :: proc(endpoint, token: string, tokens, args: []string) {
	ctl_v2_memory(endpoint, token, tokens, args)
}

ctl_decrypt_memory_json :: proc(raw_json: string, keyring: ^vault.Vault_Keyring, key_configured: bool, allocator := context.allocator) -> string {
	return ctl_decrypt_issues_json(raw_json, keyring, key_configured, allocator)
}

ctl_agent_memory_call_and_decrypt :: proc(endpoint, token, method, params_json: string, args: []string) {
	response, ok := ctl_agent_local_call(endpoint, token, method, params_json)
	if !ok { fmt.println(`{"ok":false,"message":"local Bridge endpoint is not reachable"}`); os.exit(1) }
	artifact_require_ok(response)
	keyring, key_ok := ctl_read_vault_keyring(args, context.temp_allocator)
	decrypted_json := ctl_decrypt_memory_json(response, keyring, key_ok)
	defer delete(decrypted_json)
	fmt.println(decrypted_json)
}

ctl_agent_memory_content :: proc(endpoint, token, memory_id: string, args: []string = nil) {
	response, ok := ctl_agent_local_call(endpoint, token, "agent.memory.content", json_object(json_kv("memory_id", memory_id)))
	if !ok { fmt.println(`{"ok":false,"message":"local Bridge endpoint is not reachable"}`); os.exit(1) }
	artifact_require_ok(response)
	content := extract_json_string_unescaped(response, "content", "")
	keyring, key_ok := ctl_read_vault_keyring(args, context.temp_allocator)
	decrypted := ctl_decrypt_or_fallback_armored(content, keyring, key_ok, context.temp_allocator)
	fmt.print(decrypted)
}

ctl_agentmode_memory_list_params :: proc(args: []string) -> string {
	fields := make([dynamic]string)
	defer delete(fields)
	if s := option_value(args, "--status", ""); s != "" do append(&fields, json_kv("status", s))
	if t := option_value(args, "--type", ""); t != "" do append(&fields, json_kv("type", t))
	if l := option_value(args, "--limit", ""); l != "" do append(&fields, json_kv_raw("limit", l))

	agent_ids := collect_multi_values(args, "--agent-id", "--agent-ids", "--agent", "--agents"); defer delete(agent_ids)
	if len(agent_ids) > 0 do append(&fields, json_string_array_field("agent_ids", agent_ids[:]))

	project_ids := collect_multi_values(args, "--project-id", "--project-ids", "--project", "--projects"); defer delete(project_ids)
	if len(project_ids) > 0 do append(&fields, json_string_array_field("project_ids", project_ids[:]))

	bridge_ids := collect_multi_values(args, "--bridge-id", "--bridge-ids", "--bridge", "--bridges"); defer delete(bridge_ids)
	if len(bridge_ids) > 0 do append(&fields, json_string_array_field("bridge_ids", bridge_ids[:]))

	template_ids := collect_multi_values(args, "--template-id", "--template-ids", "--template", "--templates"); defer delete(template_ids)
	if len(template_ids) > 0 do append(&fields, json_string_array_field("template_ids", template_ids[:]))

	return json_object_from_slice(fields[:])
}

// Recognize scope flags once, without interpreting a text option's value as
// a flag. A mistyped legacy option must not turn into a broader default.
ctl_memory_scope_flags :: proc(args: []string) -> (scope: contracts.Memory_Scope_Input, error: string) {
	for i := 0; i < len(args); i += 1 {
		arg := args[i]
		flag := arg
		if eq := strings.index_byte(arg, '='); eq >= 0 do flag = arg[:eq]
		switch flag {
		case "--agent-ids", "--agents", "--project-id", "--project-ids", "--projects", "--bridge-id", "--bridge-ids", "--bridge", "--bridges", "--template-id", "--template-ids", "--templates":
			return {}, "Legacy targeting cannot be written. Use --project <id> or --global, with optional --template <id> and --agent <id>."
		case "--project", "--template", "--agent", "--agent-id":
			if flag != arg || i + 1 >= len(args) || args[i+1] == "" || strings.has_prefix(args[i+1], "--") || strings.contains(args[i+1], ",") {
				return {}, "Use one id with --project, --template or --agent."
			}
			i += 1
			switch flag {
			case "--project":
				if scope.scope != "" do return {}, "Choose one --project or --global."
				scope.scope = contracts.MEMORY_SCOPE_PROJECT
				scope.project_id = args[i]
			case "--template":
				if scope.template_id != "" do return {}, "Choose at most one --template."
				scope.template_id = args[i]
			case:
				if scope.agent_id != "" do return {}, "Choose at most one --agent."
				scope.agent_id = args[i]
			}
		case "--global":
			if flag != arg || scope.scope != "" do return {}, "Choose one --project or --global."
			scope.scope = contracts.MEMORY_SCOPE_GLOBAL
		case "--type", "--title", "--description", "--body", "--evidence", "--supersedes", "--bridge-endpoint", "--agent-token", "--hub-url", "--user-token", "--token", "--as":
			if flag == arg do i += 1
		}
	}
	return
}

ctl_agentmode_memory_propose_params :: proc(args: []string) -> string {
	allocator := context.allocator
	context.allocator = context.temp_allocator
	fields := make([dynamic]string)
	mem_type := option_value(args, "--type", "")
	title := option_value(args, "--title", "")
	desc := option_value(args, "--description", "")
	body := option_value(args, "--body", "")
	ev := option_value(args, "--evidence", "")

	title, desc, body, ev = ctl_memory_seal_fields(args, title, desc, body, ev)

	append(&fields, json_kv("type", mem_type))
	append(&fields, json_kv("title", title))
	if desc != "" do append(&fields, json_kv("description", desc))
	append(&fields, json_kv("body", body))
	if ev != "" do append(&fields, json_kv("evidence", ev))
	if id := option_value(args, "--supersedes", ""); id != "" do append(&fields, json_kv("supersedes", id))

	scope, _ := ctl_memory_scope_flags(args)
	if scope.scope != "" do append(&fields, json_kv("scope", scope.scope))
	if scope.project_id != "" do append(&fields, json_kv("project_id", scope.project_id))
	if scope.template_id != "" do append(&fields, json_kv("template_id", scope.template_id))
	if scope.agent_id != "" do append(&fields, json_kv("agent_id", scope.agent_id))

	return strings.clone(json_object_from_slice(fields[:]), allocator)
}

ctl_agentmode_task_chain_create_params :: proc(args: []string, positional_title: string = "") -> string {
	title := option_value(args, "--title", positional_title)
	desc := option_value(args, "--description", "")
	if has_flag(args, "--stdin") {
		data, err := os.read_entire_file("/dev/stdin", context.allocator)
		if err == nil do desc = string(data)
	}
	keyring := ctl_vault_keyring_for_write(args)
	if title != "" && !is_vault_armored(title) {
		title = ctl_seal_or_exit(title, keyring)
	}
	if desc != "" && !is_vault_armored(desc) {
		desc = ctl_seal_or_exit(desc, keyring)
	}
	fields := make([dynamic]string)
	defer delete(fields)
	append(&fields, json_kv("title", title))
	if desc != "" do append(&fields, json_kv("description", desc))
	// Every chain is mixed_work (the hub refuses other kinds), so that is the default.
	append(&fields, json_kv("kind", option_value(args, "--kind", "mixed_work")))
	if coord := option_value(args, "--coordinator", option_value(args, "--coordinator-agent-id", "")); coord != "" {
		append(&fields, json_kv("coordinator_agent_id", coord))
	}
	if bridge := option_value(args, "--bridge", option_value(args, "--bridge-id", "")); bridge != "" {
		append(&fields, json_kv("bridge_id", bridge))
	}
	if project := option_value(args, "--project", option_value(args, "--project-id", "")); project != "" {
		append(&fields, json_kv("project_id", project))
	}
	if provider := option_value(args, "--provider", ""); provider != "" {
		append(&fields, json_kv("provider", provider))
	}
	if model := option_value(args, "--model", ""); model != "" {
		append(&fields, json_kv("model", model))
	}
	if profile := option_value(args, "--provider-profile", ""); profile != "" {
		append(&fields, json_kv("provider_profile", profile))
	}
	ctl_append_provider_group_fields(&fields, args)
	return json_object_from_slice(fields[:])
}

ctl_agentmode_task_create_params :: proc(args: []string) -> string {
	title := option_value(args, "--title", "")
	desc := option_value(args, "--description", "")
	keyring := ctl_vault_keyring_for_write(args)
	if title != "" && !is_vault_armored(title) {
		title = ctl_seal_or_exit(title, keyring)
	}
	if desc != "" && !is_vault_armored(desc) {
		desc = ctl_seal_or_exit(desc, keyring)
	}
	fields := make([dynamic]string)
	append(&fields, json_kv("title", title))
	if desc != "" do append(&fields, json_kv("description", desc))
	if v := option_value(args, "--chain", ""); v != "" do append(&fields, json_kv("chain_id", v))
	if v := option_value(args, "--priority", ""); v != "" do append(&fields, json_kv("priority", v))
	if a := option_value(args, "--assignee", ""); a != "" do append(&fields, ctl_v2_assignee_field(a))
	if has_flag(args, "--reviewer") do append(&fields, ctl_v2_reviewers_field(args))
	if has_flag(args, "--require-user-approval") do append(&fields, `"requires_user_approval":true`)
	if deps, present := ctl_task_depends_on_flag(args, "--depends-on"); present && deps != "" do append(&fields, ctl_v2_json_string_array("depends_on", deps))
	if b := option_value(args, "--bridge", ""); b != "" do append(&fields, json_kv("bridge_id", b))
	ctl_task_create_repo_fields(&fields, args)
	// Task System v2 brief: --goal/--acceptance/--input/--review-focus over an
	// optional --brief-file base (taskv2_cmds.odin).
	if brief, replace, ok := ctl_task_brief_value(args); ok {
		append(&fields, json_kv_raw("brief", ctl_json_text(ctl_seal_create_brief(brief, keyring))))
		if replace == true do append(&fields, `"replace_brief":true`)
	}
	return json_object_from_slice(fields[:])
}

ctl_agentmode_task_comment_params :: proc(tid: string, body: string, args: []string) -> string {
	comment_body := body
	keyring := ctl_vault_keyring_for_write(args)
	if comment_body != "" && !is_vault_armored(comment_body) {
		comment_body = ctl_seal_or_exit(comment_body, keyring)
	}
	fields := make([dynamic]string)
	append(&fields, json_kv("task_id", tid))
	append(&fields, json_kv("body", comment_body))
	if notify := option_value(args, "--notify", ""); notify != "" do append(&fields, ctl_v2_json_string_array("notify", notify))
	return json_object_from_slice(fields[:])
}

ctl_agentmode_task_update_params :: proc(tid: string, args: []string) -> string {
	title := option_value(args, "--title", "")
	desc := option_value(args, "--description", "")
	keyring := ctl_vault_keyring_for_write(args)
	if title != "" && !is_vault_armored(title) {
		title = ctl_seal_or_exit(title, keyring)
	}
	if desc != "" && !is_vault_armored(desc) {
		desc = ctl_seal_or_exit(desc, keyring)
	}
	fields := make([dynamic]string)
	append(&fields, json_kv("task_id", tid))
    if revision:=ctl_requirements_revision_flag(args,"--expected-requirements-revision");revision>0 do append(&fields,json_kv_raw("expected_requirements_revision",fmt.tprintf("%d",revision)))
    if reason:=option_value(args,"--reason","");reason!="" do append(&fields,json_kv("requirements_reason",ctl_seal_or_exit(reason,keyring)))
    if id:=option_value(args,"--request-id","");id!="" do append(&fields,json_kv("request_id",id))
	if v := option_value(args, "--chain", ""); v != "" do append(&fields, json_kv("chain_id", v))
	if title != "" do append(&fields, json_kv("title", title))
	if desc != "" do append(&fields, json_kv("description", desc))
	if v := option_value(args, "--priority", ""); v != "" do append(&fields, json_kv("priority", v))
	if a := option_value(args, "--assignee", ""); a != "" do append(&fields, ctl_v2_assignee_field(a))
	if has_flag(args, "--reviewer") do append(&fields, ctl_v2_reviewers_field(args))
	if has_flag(args, "--require-user-approval") do append(&fields, `"requires_user_approval":true`)
	if has_flag(args, "--no-require-user-approval") do append(&fields, `"requires_user_approval":false`)
	if deps, present := ctl_task_depends_on_flag(args, "--depends-on"); present do append(&fields, ctl_v2_json_string_array("depends_on", deps))
	if has_flag(args, "--bridge") do append(&fields, json_kv("bridge_id", option_value(args, "--bridge", "")))
	// brief fields are sent only when given; the hub merges them into the stored brief.
    if brief,replace,ok:=ctl_task_brief_value(args);ok {
        sealed:=ctl_requirement_brief_sealed(brief,args)
        encoded,_:=json.marshal(sealed,allocator=context.temp_allocator)
        append(&fields,json_kv_raw("brief",string(encoded)))
        if replace!=nil do append(&fields,`"replace_brief":true`)
    }
	return json_object_from_slice(fields[:])
}

// ctl_chat_send_reply_to validates --reply-to <message_id>: the user message a
// reply answers (overrides the Hub's consumed-input reply origin). Only a reply
// to the user takes it. Returns ("", "") when absent.
ctl_chat_send_reply_to :: proc(to: string, args: []string) -> (id: string, invalid: string) {
	if !has_flag(args, "--reply-to") do return "", ""
	id = strings.trim_space(option_value(args, "--reply-to", ""))
	if id == "" || strings.has_prefix(id, "--") do return "", "--reply-to requires a message id"
	if to != "user" do return "", "--reply-to applies only to --to user"
	return id, ""
}

// ctl_chat_send_chains reads --chain <chain_id> (repeatable or comma-separated):
// the task chains a message to the user is about.
ctl_chat_send_chains :: proc(to: string, args: []string) -> (ids: [dynamic]string, invalid: string) {
	if !has_flag(args, "--chain") do return
	ids = collect_multi_values(args, "--chain")
	if to != "user" do return ids, "--chain applies only to --to user"
	if len(ids) == 0 do return ids, "--chain requires a task chain id"
	for id in ids do if !strings.has_prefix(id, "chain_") do return ids, "--chain requires a task chain id (chain_...)"
	return ids, ""
}

// ctl_json_object_add_field appends one encoded field to a JSON object text.
ctl_json_object_add_field :: proc(object, field: string) -> string {
	trimmed := strings.trim_space(object)
	if len(trimmed) < 2 || trimmed[len(trimmed)-1] != '}' do return object
	if strings.trim_space(trimmed[1:len(trimmed)-1]) == "" do return strings.concatenate({"{", field, "}"})
	return strings.concatenate({trimmed[:len(trimmed)-1], ",", field, "}"})
}

ctl_agentmode_chat_send_params :: proc(to: string, body: string, args: []string) -> string {
	reply_to, reply_invalid := ctl_chat_send_reply_to(to, args)
	if reply_invalid != "" {
		fmt.println(json_object(json_kv_raw("ok", "false"), json_kv("message", reply_invalid)))
		os.exit(1)
	}
	params := ctl_agentmode_chat_send_params_body(to, body, args)
	if reply_to != "" do params = ctl_json_object_add_field(params, json_kv("reply_to", reply_to))
	chains, chain_invalid := ctl_chat_send_chains(to, args)
	defer delete(chains)
	if chain_invalid != "" {
		fmt.println(json_object(json_kv_raw("ok", "false"), json_kv("message", chain_invalid)))
		os.exit(1)
	}
	if len(chains) > 0 do params = ctl_json_object_add_field(params, json_string_array_field("chain_ids", chains[:]))
	return params
}

// Request no plaintext in the preflight. If we cannot establish a fresh
// destination, save through ordinary chat and let R7 report the web outcome.
ctl_agentmode_channel_reply_params :: proc(endpoint, token, to, body: string, args: []string, require_channel := false) -> string {
	reply_to, invalid := ctl_chat_send_reply_to(to,args)
	questions := has_flag(args,"--questions-file")
	if invalid!="" || to!="user" || (!questions && is_vault_armored(body)) {
		return "" if require_channel else ctl_agentmode_chat_send_params(to,body,args)
	}
	request := json_object(json_kv("reply_to",reply_to))
	raw: string
	reachable: bool
	if require_channel {
		// Probe once before choosing the legacy endpoint. Its regular
		// retry policy still applies to the send itself.
		raw, reachable = ctl_agent_local_send(endpoint,ctl_agent_jsonl_request(token,"agent.chat.prepare_reply",request))
	} else {
		raw, reachable = ctl_agent_local_call(endpoint,token,"agent.chat.prepare_reply",request)
	}
	defer delete(raw)
	scope, prepared := ctl_channel_reply_scope(raw)
	if reachable && prepared {
		kr := ctl_vault_keyring_for_write(args)
		if questions {
			params := ctl_agentmode_chat_send_params(to,body,args)
			proof, ok := ctl_mint_mobile_question_proof(scope,params,kr)
			if !ok do return params
			params=ctl_json_object_add_field(params,json_kv("channel_reply_id",scope.reply_message_id))
			params=ctl_json_object_add_field(params,json_kv("input_message_id",scope.input_message_id))
			return ctl_json_object_add_field(params,json_kv("source_proof",proof))
		}
		sealed, proof, authored := channelvault.seal_authored(scope,body,kr)
		if authored {
			params := ctl_agentmode_chat_send_params(to,sealed,args)
			params=ctl_json_object_add_field(params,json_kv("channel_reply_id",scope.reply_message_id))
			params=ctl_json_object_add_field(params,json_kv("input_message_id",scope.input_message_id))
			return ctl_json_object_add_field(params,json_kv("source_proof",proof))
		}
	}
	return "" if require_channel else ctl_agentmode_chat_send_params(to,body,args)
}

// The JSONL bridge envelope contains the Hub's API envelope as data.
ctl_channel_reply_scope :: proc(raw: string) -> (channelvault.Reply_Scope,bool) {
	reply: struct {
		ok: bool,
		data: struct {data: struct {scope: channelvault.Reply_Scope}},
	}
	if raw=="" || json.unmarshal_string(raw,&reply,allocator=context.temp_allocator)!=nil || !reply.ok do return {},false
	scope := reply.data.data.scope
	return scope,scope.reply_message_id!=""
}

ctl_agentmode_chat_send_params_body :: proc(to: string, body: string, args: []string) -> string {
	if has_flag(args, "--questions-file") {
		file := option_value(args, "--questions-file", "")
		if file == "" || strings.has_prefix(file, "--") {
			fmt.println(`{"ok":false,"message":"--questions-file requires a JSON file path"}`)
			os.exit(1)
		}
		data, err := os.read_entire_file(file, context.temp_allocator)
		if err != nil {
			fmt.println(`{"ok":false,"message":"cannot read --questions-file"}`)
			os.exit(1)
		}
		params, invalid := ctl_multi_question_send_params(to, body, string(data), args)
		if invalid != "" {
			fmt.println(json_object(json_kv_raw("ok", "false"), json_kv("message", invalid)))
			os.exit(1)
		}
		return params
	}
	chat_body := body
	keyring := ctl_vault_keyring_for_write(args)
	if chat_body != "" && !is_vault_armored(chat_body) {
		chat_body = ctl_seal_or_exit(chat_body, keyring)
	}
	opts := collect_option_labels(args)
	defer delete(opts)
	acts := collect_multi_values(args, "--actions", "--action", "--action-id", "--action-ids")
	defer delete(acts)
	// REQ-VOICE-5: attach already-created artifacts (e.g. an audio/ogg voice reply).
	arts := collect_multi_values(args, "--artifacts", "--artifact", "--artifact-id", "--artifact-ids")
	defer delete(arts)

	if len(opts) == 0 && len(acts) == 0 && len(arts) == 0 {
		return json_object(json_kv("to", to), json_kv("body", chat_body))
	}

	fields := make([dynamic]string)
	defer delete(fields)
	append(&fields, json_kv("to", to))
	append(&fields, json_kv("body", chat_body))
	if len(opts) > 0 {
		append(&fields, json_string_array_field("options", opts[:]))
	}
	if len(acts) > 0 {
		append(&fields, json_string_array_field("action_ids", acts[:]))
		append(&fields, json_string_array_field("actions", acts[:]))
	}
	if len(arts) > 0 {
		append(&fields, json_string_array_field("artifact_ids", arts[:]))
	}
	return json_object_from_slice(fields[:])
}

ctl_agentmode_chat_set_title_params :: proc(title: string, args: []string) -> string {
	chat_title := title
	keyring := ctl_vault_keyring_for_write(args)
	if chat_title != "" && !is_vault_armored(chat_title) {
		chat_title = ctl_seal_or_exit(chat_title, keyring)
	}
	return json_object(json_kv("title", chat_title))
}

ctl_agent_call :: proc(endpoint, token, method, params_json: string) {
	out, notice, ok := ctl_agent_call_lines(endpoint, token, method, params_json)
	if !ok { fmt.println(out); os.exit(1) }
	fmt.println(out)
	if notice != "" do fmt.eprintln(notice)
}

// ctl_agent_call_lines is what ctl_agent_call prints: the response (stdout) and the
// pending-start notice (stderr, "" when none). ok=false: the bridge was unreachable.
ctl_agent_call_lines :: proc(endpoint, token, method, params_json: string) -> (out, notice: string, ok: bool) {
	response, reached := ctl_agent_local_call(endpoint, token, method, params_json)
	if !reached do return `{"ok":false,"message":"local Bridge endpoint is not reachable"}`, "", false
	return response, ctl_pending_start_notice(response), true
}

// ctl_pending_start_notice (C4.2a): the Hub answered 202 with pending_start: the
// instance exists and launches once the cloud bridge has started and reported. Not an
// error: the command exits 0 and the response carries the instance id.
ctl_pending_start_notice :: proc(response: string) -> string {
	if !strings.contains(response, `"pending_start":"remote_start"`) do return ""
	return "ham-ctl: starting your cloud bridge; the agent launches when it is ready"
}

// ctl_instance_lifecycle_params builds the start|stop|restart params. For stop,
// --reason and --force (Stop_Instance_Input.force: also stops an instance whose
// reconfiguration is in progress, ending that operation) are forwarded.
ctl_instance_lifecycle_params :: proc(verb, inst: string, args: []string) -> string {
	context.allocator = context.temp_allocator // the result is sent at once
	fields := make([dynamic]string)
	append(&fields, json_kv("instance_id", inst))
	if verb == "stop" {
		if v := option_value(args, "--reason", ""); v != "" do append(&fields, json_kv("reason", v))
		if has_flag(args, "--force") do append(&fields, json_kv_raw("force", "true"))
	}
	return json_object_from_slice(fields[:])
}

// ctl_agent_call_exit is ctl_agent_call that exits 1 when the call failed.
ctl_agent_call_exit :: proc(endpoint, token, method, params_json: string) {
	response, ok := ctl_agent_local_call(endpoint, token, method, params_json)
	if !ok { fmt.println(`{"ok":false,"message":"local Bridge endpoint is not reachable"}`); os.exit(1) }
	fmt.println(response)
	if strings.contains(response, `"ok":false`) do os.exit(1)
}

ctl_agent_call_and_decrypt :: proc(endpoint, token, method, params_json: string, args: []string = nil) {
	ctl_agent_call_task(endpoint, token, method, params_json, args)
}

ctl_agent_call_task :: proc(endpoint, token, method, params_json: string, args: []string = nil) {
	wire := params_json
	switch method {
	case "agent.lease.submit", "agent.lease.handoff", "agent.lease.switch", "agent.lease.block":
		params, parsed := taskseal.object(params_json)
		if !parsed do ctl_print_error_exit("invalid lease arguments")
		if !taskseal.lease(&params, nil) {
			kr := ctl_vault_keyring_for_write(args)
			if !taskseal.lease(&params, kr) do ctl_print_error_exit("cannot seal handoff fields")
			wire = ctl_json_text(params)
		}
	}
	response, ok := ctl_agent_local_call(endpoint, token, method, wire)
	if !ok {
		fmt.println(`{"ok":false,"message":"local Bridge endpoint is not reachable"}`)
		os.exit(1)
	}
	if method == "agent.lease.submit" || method == "agent.lease.handoff" {
		if data, has := jsonx.extract_raw_object(response, "data", true, context.temp_allocator); has {
			if warning := jsonx.extract_string(data, "warning", "", true, context.temp_allocator); warning != "" {
				fmt.eprintfln("ham-ctl: %s", warning)
			}
		}
	}
	keyring, key_ok := ctl_read_vault_keyring(args, context.temp_allocator)
	input := ctl_channel_quote_previews(response, keyring) if method=="agent.chat.read" else response
	decrypted_json := ctl_decrypt_json_string(input, keyring, key_ok)
	defer delete(decrypted_json)
	fmt.println(decrypted_json)
	if strings.contains(response, `"ok":false`) do os.exit(1)
}

// JSONL v1 local endpoint client. Sends one request line, reads one response
// line. Supports unix:<path> (primary, §12.0.2) and tcp:<host>:<port> (fallback).
ctl_agent_local_call :: proc(endpoint, token, method, params_json: string) -> (string, bool) {
	request := ctl_agent_jsonl_request(token, method, params_json)
	// Task System v2 F2: while the bridge has no hub session it answers
	// `hub_unreachable` WITHOUT sending anything, so the call is safe to retry.
	// `retryable_unavailable` (sent, outcome unknown) is never retried.
	started := time.tick_now()
	backoff := CTL_HUB_RETRY_FIRST_BACKOFF
	announced := false
	for {
		response, ok := ctl_agent_local_send(endpoint, request)
		if ok && strings.contains(response, `"retryable_unavailable"`) {
			fmt.eprintln("ham-ctl: the hub relay failed after the request was sent; its outcome is unknown. Check with `ham-ctl lease next` before retrying.")
		}
		if !ok || !strings.contains(response, `"hub_unreachable"`) do return response, ok
		if time.tick_since(started) >= CTL_HUB_RETRY_WINDOW do return response, ok
		if !announced {
			fmt.eprintln("ham-ctl: hub unavailable (request not sent); retrying for up to 90s…")
			announced = true
		}
		delete(response)
		time.sleep(backoff)
		backoff = min(backoff * 2, CTL_HUB_RETRY_MAX_BACKOFF)
	}
}

CTL_HUB_RETRY_WINDOW :: 90 * time.Second
CTL_HUB_RETRY_FIRST_BACKOFF :: 2 * time.Second
CTL_HUB_RETRY_MAX_BACKOFF :: 15 * time.Second

ctl_agent_local_send :: proc(endpoint, request: string) -> (string, bool) {
	if endpoint == CTL_DIRECT_ENDPOINT do return ctl_direct_send(request, os.args)
	if strings.has_prefix(endpoint, "tcp:") do return ctl_agent_send_tcp(endpoint, request)
	if strings.has_prefix(endpoint, "unix:") do return ctl_agent_send_unix(endpoint, request)
	return "", false
}

ctl_agent_jsonl_request :: proc(token, method, params_json: string) -> string {
	b := strings.builder_make()
	strings.write_string(&b, `{"v":1,"id":"ham-ctl-agent","token":"`)
	json_write_string(&b, token)
	strings.write_string(&b, `","method":"`)
	json_write_string(&b, method)
	strings.write_string(&b, `","params":`)
	if strings.trim_space(params_json) == "" {
		strings.write_string(&b, "{}")
	} else {
		// JSONL framing: a raw newline ends the request line. Params may splice
		// pretty-printed JSON (e.g. `lease submit --output-file`); valid JSON
		// never has a raw newline inside a string, so a space is equivalent.
		for i in 0..<len(params_json) {
			ch := params_json[i]
			strings.write_byte(&b, ' ' if ch == '\n' || ch == '\r' else ch)
		}
	}
	strings.write_string(&b, "}\n")
	return strings.to_string(b)
}

ctl_agent_send_tcp :: proc(endpoint, line: string) -> (string, bool) {
	parts := strings.split(endpoint, ":")
	defer delete(parts)
	if len(parts) != 3 do return "", false
	port_i, port_ok := strconv_parse_int_agent(parts[2])
	if !port_ok do return "", false
	address := net.IP4_Loopback
	if parsed, ok := net.parse_ip4_address(parts[1]); ok do address = parsed
	socket, err := net.dial_tcp(address, int(port_i))
	if err != nil do return "", false
	defer net.close(socket)
	_, send_err := net.send_tcp(socket, transmute([]byte)line)
	if send_err != nil do return "", false
	return ctl_agent_recv_tcp(socket)
}

ctl_agent_send_unix :: proc(endpoint, line: string) -> (string, bool) {
	path := strings.trim_prefix(endpoint, "unix:")
	if strings.trim_space(path) == "" || !local_socket.path_fits(path) do return "", false
	sock, ok := local_socket.dial(path)
	if !ok do return "", false
	defer local_socket.close(sock)
	if local_socket.send(sock, transmute([]byte)line) < 0 do return "", false
	return ctl_agent_recv_unix(sock)
}

ctl_agent_recv_tcp :: proc(socket: net.TCP_Socket) -> (string, bool) {
	out := make([dynamic]byte, 0, 8192)
	buf: [8192]byte
	for len(out) < 64 * 1024 * 1024 {
		n, err := net.recv_tcp(socket, buf[:])
		if err != nil || n <= 0 do break
		append(&out, ..buf[:n])
		if byte_slice_contains(out[:], '\n') do return string(out[:]), true
	}
	if len(out) == 0 do return "", false
	return string(out[:]), true
}

ctl_agent_recv_unix :: proc(sock: local_socket.Socket) -> (string, bool) {
	out := make([dynamic]byte, 0, 8192)
	buf: [8192]byte
	for len(out) < 64 * 1024 * 1024 {
		n := local_socket.recv(sock, buf[:])
		if n <= 0 do break
		append(&out, ..buf[:n])
		if byte_slice_contains(out[:], '\n') do return string(out[:]), true
	}
	if len(out) == 0 do return "", false
	return string(out[:]), true
}

byte_slice_contains :: proc(values: []byte, needle: byte) -> bool {
	for v in values { if v == needle do return true }
	return false
}

artifact_download_extension :: proc(meta_response, content_response: string) -> string {
	if ext := normalize_extension(extract_json_string_unescaped(meta_response, "ext", "")); ext != "" do return ext
	if ext := extension_from_name(extract_json_string_unescaped(meta_response, "name", "")); ext != "" do return ext
	mime := extract_json_string_unescaped(content_response, "mime", "")
	if mime == "" do mime = extract_json_string_unescaped(meta_response, "mime", "")
	if mime == "" do mime = extract_json_string_unescaped(content_response, "content_type", "")
	if mime == "" do mime = extract_json_string_unescaped(meta_response, "content_type", "")
	if ext := extension_from_mime(mime); ext != "" do return ext
	if ext := extension_from_kind(extract_json_string_unescaped(meta_response, "kind", "")); ext != "" do return ext
	return "bin"
}

normalize_extension :: proc(value: string) -> string {
	v := strings.to_lower(strings.trim_space(value))
	for strings.has_prefix(v, ".") do v = v[1:]
	if len(v) == 0 || len(v) > 16 do return ""
	for ch in v { if !((ch >= 'a' && ch <= 'z') || (ch >= '0' && ch <= '9')) do return "" }
	return v
}

extension_from_name :: proc(name: string) -> string {
	trimmed := strings.trim_space(name)
	slash := strings.last_index_byte(trimmed, '/')
	backslash := strings.last_index_byte(trimmed, '\\')
	sep := slash
	if backslash > sep do sep = backslash
	dot := strings.last_index_byte(trimmed, '.')
	if dot <= sep || dot < 0 || dot + 1 >= len(trimmed) do return ""
	return normalize_extension(trimmed[dot + 1:])
}

extension_from_mime :: proc(mime: string) -> string {
	m := strings.to_lower(strings.trim_space(mime))
	if semicolon := strings.index_byte(m, ';'); semicolon >= 0 do m = strings.trim_space(m[:semicolon])
	switch m {
	case "text/markdown", "text/x-markdown": return "md"
	case "text/plain": return "txt"
	case "application/json", "text/json": return "json"
	case "text/html": return "html"
	case "text/css": return "css"
	case "application/javascript", "text/javascript": return "js"
	case "image/png": return "png"
	case "image/jpeg", "image/jpg": return "jpg"
	case "image/gif": return "gif"
	case "image/webp": return "webp"
	case "image/svg+xml": return "svg"
	case "video/mp4": return "mp4"
	case "application/pdf": return "pdf"
	case "application/zip": return "zip"
	case "application/gzip": return "gz"
	case "application/octet-stream": return "bin"
	}
	return ""
}

extension_from_kind :: proc(kind: string) -> string {
	switch strings.to_lower(strings.trim_space(kind)) {
	case "markdown", "md": return "md"
	case "text", "txt", "log": return "txt"
	case "json": return "json"
	case "html": return "html"
	case "png": return "png"
	case "jpeg", "jpg": return "jpg"
	case "gif": return "gif"
	case "webp": return "webp"
	case "video", "mp4": return "mp4"
	case "pdf": return "pdf"
	}
	return ""
}

artifact_download_random_filename :: proc(ext: string) -> string {
	suffix, ok := random_hex_agent(8)
	if !ok do suffix = fmt.tprintf("%d", os.get_pid())
	clean_ext := normalize_extension(ext)
	if clean_ext == "" do clean_ext = "bin"
	return fmt.tprintf("artifact_%s.%s", suffix, clean_ext)
}

random_hex_agent :: proc(n: int) -> (string, bool) {
	if n <= 0 do return "", true
	buf := make([]byte, n)
	defer delete(buf)
	if !os_random.fill(buf) do return "", false
	b := strings.builder_make()
	hex := "0123456789abcdef"
	for byte_value in buf {
		strings.write_byte(&b, hex[int(byte_value >> 4)])
		strings.write_byte(&b, hex[int(byte_value & 0x0f)])
	}
	return strings.to_string(b), true
}

path_join_agent :: proc(dir, filename: string) -> string {
	base := strings.trim_right(dir, "/")
	if base == "" do return filename
	return strings.concatenate({base, "/", filename})
}

strconv_parse_int_agent :: proc(value: string) -> (int, bool) {
	result := 0
	if value == "" do return 0, false
	for ch in value {
		if ch < '0' || ch > '9' do return 0, false
		result = result * 10 + int(ch - '0')
	}
	return result, true
}

// print_agent_help renders the two-level skill-style help
// (docs/agent-api-redesign.md §4.5). Level 1 = the overview; Level 2 = a
// detailed reference per group. Deterministic + no network.
print_agent_help :: proc(cmd: []string) {
	resource := ""
	sub := ""
	if len(cmd) > 0 {
		if cmd[0] == "agent" || cmd[0] == "help" {
			if len(cmd) > 1 do resource = cmd[1]
			if len(cmd) > 2 do sub = cmd[2]
		} else {
			resource = cmd[0]
			if len(cmd) > 1 do sub = cmd[1]
		}
	}
	switch resource {
	case "recall": print_recall_help(); return
	case "voice":
		fmt.println("ham-ctl voice transfer <instance-id|name> --summary <text>")
		fmt.println("ham-ctl voice transfer --back --summary <text>")
	case "stream": ctl_stream_usage()
	case "browser": ctl_browser_usage()
	case "secure-form":
		fmt.println("ham-ctl secure-form run --form <form.json> --script <absolute-path> [--timeout 180] [--execution-timeout 60]")
		fmt.println("ham-ctl secure-form retry --request <request-id> --after-attempt <number>")
	case "automations":
  if sub=="webhooks" {
   index:=2
   if pos(cmd,0)=="agent" || pos(cmd,0)=="help" do index=3
   fmt.println(ctl_webhook_help(pos(cmd,index)))
  } else {fmt.println(ctl_automation_help(sub))}
  return
	case "bridge", "bridges": print_help_bridge(); return
	case "agents": print_help_agents(); return
	case "task-chain", "task-chains", "chain", "chains":
		if sub == "fleet" || sub == "fleets" {
			print_help_task_chain_fleet()
			return
		}
		print_help_task_chain()
		return
	case "task", "tasks": print_help_task(); return
	case "lease": print_help_lease(); return
	case "repos", "delivery": print_help_delivery(); return
	case "review": print_help_review(); return
	case "workflow", "workflows": print_help_workflow(); return
	case "events": print_help_events(); return
	case "sleep": print_help_agent_sleep(); return
	case "channel", "channels": print_help_channel(); return
	case "chat", "chats", "conversation", "conversations": print_help_chat(); return
	case "artifact", "artifacts": print_help_artifact(); return
	case "topic": print_help_topic(); return
	case "memory": print_help_memory(); return
	case "skill", "skills": print_help_skill(); return
	case "cards", "card", "action", "actions": print_help_cards(); return
	case "shell":     print_help_shell(); return
	case "extension", "extensions": print_help_extension(); return
	case "issue", "issues": print_issues_help(); return
	case "project", "projects": print_projects_help(); return
	case "app", "apps": print_app_help(sub); return
	case "vault": print_vault_help(); return
	case "context": fmt.println("ham-ctl context\nOne-shot snapshot of this instance: chain, current task, unread counts.\nExample:\n  ham-ctl context"); return
	case "start-success": fmt.println("ham-ctl start-success\nSignal this instance is ready (idempotent).\nExample:\n  ham-ctl start-success"); return
	}
	print_help_overview()
}

print_help_overview :: proc() {
	fmt.println("ham-ctl — Ninjy agent CLI (talks to your local Bridge with your agent token)")
	fmt.println("")
	fmt.println("USAGE")
	fmt.println("  ham-ctl <group> <verb> [<positional>] [--flags]")
	fmt.println("  Everything below is callable by any Bridge-launched agent. IDs are positional;")
	fmt.println("  each concept has exactly one flag. Run `ham-ctl <group> --help` for details.")
	fmt.println("")
	fmt.println("GROUPS")
	fmt.println("  bridge      Discover bridges + their providers (Hub-registered and configured)")
	fmt.println("  agents      Durable identities, templates, and runtime instances")
	fmt.println("  task-chain  Your task chains")
	fmt.println("  task        Tasks within a chain (one command per action)")
	fmt.println("  workflow    Workflow chains: templates, define, run, status, output, retry, cancel")
	fmt.println("  channel     Read and answer Telegram and WhatsApp messages (bot only)")
	fmt.println("  chat        Read your inbox / send to the user or another agent")
	fmt.println("  memory      List, show, read, or propose memories")
	fmt.println("  skill       Browse the skill catalog (list, show); installs are the user's")
	fmt.println("  artifact    Create / read / outline / patch / version artifacts")
	fmt.println("  automations Event/cron prompts: create, list, show, update, delete, runs, trigger-types, filter-test")
	fmt.println("  action      Action cards (create, list, show, accept, discard)")
	fmt.println("  cards       Curator action cards (list, show, create, discard, accept)")
	fmt.println("  shell       Manage PTY/shell sessions on the Bridge host (start/kill/signal/restart/list/log/capture)")
	fmt.println("  issue       Issues, bugs, and blockers (list, show, create, update, comment, vote, unvote)")
	fmt.println("  projects    Manage projects (list, show, create, update)")
	fmt.println("  app         Apps and scripts (list, show, start, stop, restart, run, logs, versions, rollback)")
	fmt.println("  vault       Report the vault key source: env override and bridge status (status)")
	fmt.println("  lease       Durable task claims: <task-id>, next, transfer, submit, withdraw, handoff, block")
	fmt.println("  repos       Repos and a task's repo and destination: list, add, link, assign, machines")
	fmt.println("  delivery    What reached the destination: task, chain, commits, files, diff, refresh, doctor, pr")
	fmt.println("  review      Post a review verdict on the task you were woken to review (post)")
	fmt.println("  context     One-shot snapshot of this instance (chain, task, unread)")
	fmt.println("  events      Durable task-chain inbox (next, ack, watch, unwatch, subscriptions)")
	fmt.println("  extension   Harness extension hooks → Bridge (hook <provider>, event --stdin, status)")
	fmt.println("  voice          Transfer the current live voice call")
	fmt.println("  start-success  Signal this instance is ready")
	fmt.println("")
	fmt.println("EXAMPLES")
	fmt.println("  ham-ctl bridge list")
	fmt.println("  ham-ctl bridge providers --bridge brg_abc")
	fmt.println("  ham-ctl agents new-instance agt_abc --project proj_x --bridge brg_abc --provider claude --model smart")
	fmt.println("  ham-ctl agents start   inst_123")
	fmt.println("  ham-ctl agents stop    inst_123 --reason \"done for now\"")
	fmt.println("  ham-ctl agents restart inst_123")
	fmt.println("  ham-ctl automations --help             Event/cron rules for your owner (actions/cards are action cards)")
	fmt.println("  ham-ctl workflow templates")
	fmt.println("  ham-ctl workflow run fix_flaky_tests --input target=src/auth")
	fmt.println("  ham-ctl lease next")
	fmt.println("  ham-ctl lease submit --summary \"done; odin test src/ctl: 42/42 pass\"")
	fmt.println("  ham-ctl review post --verdict approve")
	fmt.println("  ham-ctl task show inst_task_1")
	fmt.println("  ham-ctl task comment inst_task_1 --body \"pushed fix, tests green\"")
	fmt.println("  ham-ctl chat read")
	fmt.println("  ham-ctl chat send --to user --body \"Done — ready for review.\"")
	fmt.println("  ham-ctl chat send --to inst_reviewer --body \"Can you LGTM inst_task_1?\"")
	fmt.println("")
	fmt.println("  ham-ctl <group> --help    # detailed help for any group")
}

print_help_bridge :: proc() {
	fmt.println("ham-ctl bridge — discover bridges and their providers")
	fmt.println("")
	fmt.println("VERBS")
	fmt.println("  list [--scope hub|configured|all]   List bridges. default all: Hub-registered")
	fmt.println("                                      + locally-configured peers + this host (self).")
	fmt.println("  providers --bridge <id>             Providers (+ models) of one Hub bridge; no --bridge lists bridges only.")
	fmt.println("  provider-status <bridge-id>         Per-provider status of one bridge, incl. providers[].acp_availability")
	fmt.println("                                      (whether ACP can run there and why not).")
	fmt.println("  fleet show|defaults|overrides <bridge-id>   Read the complete revisioned Fleet snapshot.")
	fmt.println("  fleet apply <bridge-id> --draft-file <json> Save snapshot and restart changed running task agents.")
	fmt.println("  fleet embedding <bridge-id>          Read embedding selection, registry and live status.")
	fmt.println("  fleet embedding-set <bridge-id> --tier none|small|medium|large [--model <id>] [--idle-only true|false]")
	fmt.println("  fleet status|retry <bridge-id> <application-id>   Inspect/retry durable restart outcomes.")
	fmt.println("")
	fmt.println("EXAMPLES")
	fmt.println("  ham-ctl bridge list")
	fmt.println("  ham-ctl bridge list --scope configured")
	fmt.println("  ham-ctl bridge providers --bridge brg_abc")
	fmt.println("  ham-ctl bridge provider-status brg_abc")
}

print_help_agents :: proc() {
	fmt.println("ham-ctl agents — durable identities, templates, and runtime instances")
	fmt.println("")
	fmt.println("VERBS")
	fmt.println("  list                                List durable agent identities.")
	fmt.println("  identity show <agent-id>")
	fmt.println("  identity update <agent-id> [--name <name>] [--slug <slug>] [--template <template-id>] [--instructions <text> | --instructions-file <path>] [--permission-mode <yolo|ask>]")
	fmt.println("  identity create --name <n>          Create a durable agent.")
	fmt.println("      [--template <id>] [--provider <p>] [--model <t>] [--slug <s>] [--instructions <t>]")
	fmt.println("  template list                       List agent templates (personas).")
	fmt.println("  template create --name <n>          Create a template.")
	fmt.println("      [--description <d>] [--persona <t>] [--instructions <t>]")
	fmt.println("  instance list [--agent <id>] [--live]   List instances (durable, with token_usage/token_totals when known; or --live).")
	fmt.println("  new-instance <agent-id>             Launch a NEW instance of a durable agent.")
	fmt.println("      [--project <id>] [--bridge <id>] [--provider <p>] [--model <t>] [--chain <id>]")
	fmt.println("      [--provider-group <pg_id> [--strategy round_robin|lru|mru|ordered]]  instead of --provider/--model.")
	fmt.println("  start   <agent-instance-id>          Start a STOPPED instance (409 if already running).")
	fmt.println("  instance reconfigure <agent-instance-id>   Change where/how an instance runs (restarts it with a")
	fmt.println("      fresh session; the conversation stays). Unset flags keep the current value; the project is kept.")
	fmt.println("      [--bridge <id>] [--provider <p>] [--profile <id>] [--model <m>] [--transport pty|acp]")
	fmt.println("      [--provider-group <pg_id> [--strategy <s>]]  Move onto a Provider Group (\"\" moves off it);")
	fmt.println("      a different --provider/--model alone also moves the instance off its group.")
	fmt.println("      [--permission-mode yolo|ask] [--apply now|after_turn] [--expected-revision <n>] [--idempotency-key <k>]")
	fmt.println("      --apply after_turn on a busy instance queues the change (phase waiting_for_idle).")
	fmt.println("      --expected-revision defaults to the instance's current configuration_revision.")
	fmt.println("      --permission-mode is user-only: the hub refuses it from an agent token.")
	fmt.println("  instance reconfigurations <agent-instance-id>        List the instance's reconfiguration operations.")
	fmt.println("  instance cancel-reconfiguration <agent-instance-id>  Cancel the change queued after the current turn.")
	fmt.println("  stop    <agent-instance-id> [--reason <t>] [--force]   Stop a running instance.")
	fmt.println("      --force is the same as force-stop.")
	fmt.println("  restart <agent-instance-id>          Restart (stop-then-start) an instance.")
	fmt.println("  force-stop <agent-instance-id>       Kill the process by instance id and clear its runtime state, even when its")
	fmt.println("      state cannot be confirmed (also ends a reconfiguration in progress). Needs the bridge connected; loses the turn.")
	fmt.println("  force-restart <agent-instance-id>    force-stop, then start a new run. Keeps the task claim.")
	fmt.println("")
	fmt.println("EXAMPLES")
	fmt.println("  ham-ctl agents list")
	fmt.println("  ham-ctl agents instance reconfigure inst_123 --model opus --apply after_turn")
	fmt.println("  ham-ctl agents instance reconfigure inst_123 --transport acp")
	fmt.println("  ham-ctl agents instance reconfigure inst_123 --provider-group pg_123 --strategy ordered")
	fmt.println("  ham-ctl agents instance cancel-reconfiguration inst_123")
	fmt.println("  ham-ctl agents stop inst_123 --force")
	fmt.println("  ham-ctl agents new-instance agt_abc --project proj_x --provider claude --model smart")
	fmt.println("  ham-ctl agents start inst_123")
	fmt.println("  ham-ctl agents template create --name coder --persona 'You write code.'")
}

print_help_task_chain :: proc() {
	fmt.println("ham-ctl task-chain — your task chains")
	fmt.println("")
	fmt.println("Any authenticated agent of the owner may publish/complete chains, edit title/description/summary")
	fmt.println("and directories, and manage graph/scope, workflow runs and fleets without chain membership/coordinator status.")
	fmt.println("Owner/reference and operation guards remain; proposal, claim/transfer and review policies stay separate.")
	fmt.println("")
	fmt.println("VERBS")
	fmt.println("  list [--mine] [--pinned] [--project <id>]   List chains (--mine = ones you coordinate, --pinned = pinned).")
	fmt.println("  show [<chain-id>]                   Show a chain (defaults to your current chain).")
	fmt.println("  create --title <title>              Create a task chain.")
	fmt.println("      [--description <text>] [--kind <kind>] [--coordinator <id>]")
	fmt.println("      [--bridge <id>] [--project <id>] [--provider <p>] [--model <t>]")
	fmt.println("  pin <chain-id>                      Pin a task chain to the top of the sidebar.")
	fmt.println("  unpin <chain-id>                    Unpin a task chain.")
	fmt.println("  set-title <title> [--chain <id>]    Rename a chain of your owner.")
	fmt.println("  set-description <text> [--chain <id>] | --stdin   Set the chain description")
	fmt.println("                                      (any agent of the owner; pass \"\" to clear).")
	fmt.println("  summary get [<chain-id>]            Read-only: the rendered chain summary + line_count, max_lines,")
	fmt.println("                                      overflow_active, version, curated notes (defaults to your chain).")
	fmt.println("  summary set <text> [--chain <id>] | --body <text> | --file <path> | --stdin")
	fmt.println("                                      Replace stored curated notes (<=60 lines, any agent of the")
	fmt.println("                                      owner). The first 20 non-blank lines always render; dead")
	fmt.println("                                      ends come from task history and set cannot remove them.")
	fmt.println("  propose --file <proposal.json> [--auto-approve] [--chain <id>]")
	fmt.println("                                      Propose a ticket or workflow (creates draft tasks in one UoW;")
	fmt.println("                                      --auto-approve publishes immediately when the user said 'go ahead').")
	fmt.println("  decide [<chain-id>] --decision approve|reject [--reason <text>]")
	fmt.println("                                      Approve or reject a pending proposal on the chain.")
	fmt.println("  set-status <active|cancelled|archived> [--chain <id>] Change chain status (any agent of the owner;")
	fmt.println("                                      chain membership is not required).")
	fmt.println("  update [<chain-id>] [--max-parallel <n>] [--review-reserve <n>]")
	fmt.println("                                      Chain cap (coordinator only): at most n non-coordinator")
	fmt.println("                                      instances occupied (n >= 2; 0 removes the cap), review-reserve")
	fmt.println("                                      of them never taken by work (default 1, at most n - 1).")
	fmt.println("  archive [<chain-id>]                Archive a task chain (any agent of the owner).")
	fmt.println("  archive-readiness [<chain-id>] [--after <cursor>]  Check one chain or list the owner hygiene report.")
	fmt.println("  knowledge-check [<chain-id>] [--check <check-id> --outcome acted|discarded [--note <text>]]")
	fmt.println("                                      Show a completed chain's knowledge check (topics and the task")
	fmt.println("                                      ids that matched each), or close it. --check is the check_id")
	fmt.println("                                      shown (<chain-id>:<generation>); the note is sealed.")
	fmt.println("  unarchive [<chain-id>]              Restore an archived task chain to active (any agent of the owner).")
	fmt.println("  publish <chain-id>                  Publish a DRAFT chain of your owner. Validates briefs; cascades")
	fmt.println("                                      published to its tasks — until then nothing in the")
	fmt.println("                                      chain is scheduled. Unpublish is unsupported.")
	fmt.println("  directory <add|update|remove|list>  Manage same-owner chain directories; referenced bridges must share the owner.")
	fmt.println("  fleet <list|set|pause|resume>       Manage same-owner fleet capacities, placement, and dispatch pause.")
	fmt.println("  token-usage [<chain-id>] [--by-task]")
	fmt.println("                                      Per-agent (and per-instance) + chain total token usage, JSON:")
	fmt.println("                                      total_tokens = consumption; consumed{input,cache_read,cache_write,")
	fmt.println("                                      output,reasoning}, cost_usd, cost_source, partial (legacy runs), tool_calls.")
	fmt.println("                                      --by-task adds by_task: tasks[] (work and review apart), their")
	fmt.println("                                      work/review sums, no_task (Chain (no task), derived) and")
	fmt.println("                                      reconciliation only when the rows do not sum to the chain total.")
	fmt.println("")
	fmt.println("MIXED-WORK GRAPH (every chain is mixed_work: tickets and workflow runs share one graph)")
	fmt.println("  Refs are typed: task:<task-id> (an ordinary ticket) or workflow_run:<run-id> (a whole run;")
	fmt.println("  stage tasks are engine-managed and cannot be graph endpoints). [<chain-id>] defaults to")
	fmt.println("  your chain (or --chain <id>). Any authenticated agent of the owner may read/change")
	fmt.println("  the graph without chain membership/coordinator status. Mutations require an active chain.")
	fmt.println("  Endpoints must belong to this same chain; DAG, started-input and consumption guards remain.")
	fmt.println("  graph [<chain-id>]                  Dependencies (with dependency ids), scope decisions,")
	fmt.println("                                      work_revision and completion summary.")
	fmt.println("  depend [<chain-id>] --item <ref> --on <ref>")
	fmt.println("                                      Add a prerequisite edge (idempotent; the dependent must")
	fmt.println("                                      not have started). The dependent becomes eligible only")
	fmt.println("                                      after the prerequisite SUCCEEDS (failed/cancelled never do).")
	fmt.println("  remove-dependency [<chain-id>] --dependency <wdep-id> --reason <text>")
	fmt.println("                                      Remove an edge (kept in history for audit).")
	fmt.println("  scope [<chain-id>] --item <ref> --action include|exclude --reason <text>")
	fmt.println("                                      Record a scope decision (excluded work never satisfies a")
	fmt.println("                                      prerequisite; it must be terminal before completion).")
	fmt.println("  complete <chain-id> --expected-work-revision <N> --summary <text>")
	fmt.println("                                      Complete the chain (explicit id required; N comes from")
	fmt.println("                                      `graph`; a stale N is a work_changed conflict). Every")
	fmt.println("                                      included ticket/run must have succeeded, required merges resolved,")
	fmt.println("                                      and no leases/pending proposal remain; at least one success is required.")
	fmt.println("")
	fmt.println("  Excluded work must be terminal. Finishing a batch never completes the chain.")
	fmt.println("")
	fmt.println("EXAMPLES")
	fmt.println("  ham-ctl task-chain list --mine")
	fmt.println("  ham-ctl task-chain show chain_abc")
	fmt.println("  ham-ctl task-chain create --title 'Build feature' --coordinator agt_coord")
	fmt.println("  ham-ctl task-chain summary get")
	fmt.println("  ham-ctl task-chain summary set '# Chain summary' --chain chain_abc")
	fmt.println("  ham-ctl task-chain propose --file proposal.json --auto-approve")
	fmt.println("  ham-ctl task-chain fleet list chain_abc")
	fmt.println("  ham-ctl task-chain fleet set chain_abc --agent agt_worker --capacity 4 --bridge brg_1 --provider claude --model sonnet")
	fmt.println("  ham-ctl task-chain publish chain_abc")
	fmt.println("  ham-ctl task-chain graph")
	fmt.println("  ham-ctl task-chain depend --item task:task_report --on workflow_run:wrun_research")
	fmt.println("  ham-ctl task-chain complete chain_abc --expected-work-revision 7 --summary 'All work merged; evidence: ...'")
}

print_help_task_chain_fleet :: proc() {
	fmt.println("ham-ctl task-chain fleet — fleet management for task chains")
	fmt.println("")
	fmt.println("Any authenticated agent of the chain owner may manage fleets; membership/coordinator status is not required.")
	fmt.println("Referenced durable agents and bridges must share the owner; capacity and placement checks still apply.")
	fmt.println("Deletion is available via DELETE /api/v1/task-chains/{chain-id}/fleets/{agent-id}; no fleet delete CLI verb.")
	fmt.println("")
	fmt.println("VERBS")
	fmt.println("  list <chain-id>                             List fleet capacities, placement, pause state, and active agent counts.")
	fmt.println("  set <chain-id> --agent <id> --capacity <N>  Set or adjust fleet capacity and placement for an agent.")
	fmt.println("  pause [<chain-id>] --agent <id>             Stop NEW work and review leases to the agent's row; current work continues.")
	fmt.println("  resume [<chain-id>] --agent <id>            Allow new leases again.")
	fmt.println("")
	fmt.println("FLAGS (set)")
	fmt.println("  --agent <agent_id>        Durable agent ID (e.g. agt_worker).")
	fmt.println("  --capacity <N>            Maximum concurrent instances for this agent on the chain (>= 1; use pause to stop dispatch).")
	fmt.println("  --min-warm <N>            Minimum warm idle instances to maintain (optional).")
	fmt.println("  --idle-ttl <seconds>      Idle TTL before scaling down warm instances (default: 600).")
	fmt.println("  Fleet rows have no roles: work goes to a task's --assignee, reviews to its --reviewer agents;")
	fmt.println("  --roles was removed and is refused (fleet_roles_removed).")
	fmt.println("  --bridge <bridge_id>      Pin fleet placement to a specific bridge (pass \"\" to inherit).")
	fmt.println("  --provider <provider>     Provider override for this fleet row (pass \"\" to inherit).")
	fmt.println("  --model <model>           Model override for this fleet row (pass \"\" to inherit).")
	fmt.println("  --bridge-models <json>    Per-bridge provider/model map JSON object.")
	fmt.println("")
	fmt.println("EXAMPLES")
	fmt.println("  ham-ctl task-chain fleet list chain_abc")
	fmt.println("  ham-ctl task-chain fleet set chain_abc --agent agt_worker --capacity 4 --bridge brg_1 --provider claude --model sonnet")
}

print_help_task :: proc() {
	fmt.println("ham-ctl task — tasks within a task chain")
	fmt.println("")
	fmt.println("Exactly one command per action; there is no `done` or `votes`.")
	fmt.println("Task System v2: `status`, `vote`, `nudge`, `set-current`, `subscribe` and `unsubscribe`")
	fmt.println("were removed. Work flows through leases: `ham-ctl lease next|submit|handoff|block`")
	fmt.println("and `ham-ctl review post` (see `ham-ctl lease --help`).")
	fmt.println("Positional <task-id> identifies the task and is enough on its own — task ids are")
	fmt.println("globally unique, so you never need --chain (the Hub derives the chain for you).")
	fmt.println("")
	fmt.println("VERBS")
    fmt.println("  cancel <task-id> [--reason <text>] [--request-id <id>] [--expected-generation <n>]")
    fmt.println("                                          Cancel any task of your owner (chain membership not required).")

	fmt.println("  list                                    List your chain's tasks; each carries a comment_summary")
	fmt.println("                                          (count, last_comment_at, author, preview) — not bodies.")
	fmt.println("  show <task-id>                          Show a task + brief + comment_summary (no bodies).")
	fmt.println("  unblock <task-id> [--note <reason>]     Owner or any of its agents clears a blocker and retries matching.")
	fmt.println("  hold <task-id> --reason <text>          Owner or any of its agents: no new lease until released; a current holder is asked to checkpoint (lease handoff).")
	fmt.println("  release <task-id>                       Owner or any of its agents: clear a hold so the task can dispatch again.")
	fmt.println("                                          Dispatch failures do not spend attempts; fix the cause first.")
	fmt.println("  recheck <task-id>                       Owner or any of its agents: recompute the review gate (current reviewers and")
	fmt.println("                                          user-approval flag), readiness, dispatch and a done task's merge-back.")
	fmt.println("                                          Never approves, never touches a live lease; a repeat is a no-op.")
	fmt.println("                                          Prints {task, changed, actions[], reasons[], message}.")
	fmt.println("  token-usage <task-id>                   Task token usage, JSON: total, work and review (separate objects,")
	fmt.println("                                          zero when empty), reviewers[] (per reviewing agent, rounds) and")
	fmt.println("                                          attempts[] (work holders; review per reviewer). Same read scope as show.")
	fmt.println("  comments <task-id> [--last N]           Fetch comment bodies; --last N = newest N (max 100).")
	fmt.println("  fetch <task-id> <ref>                   Fetch one event (#<event_id>), output (output:<task_id>),")
	fmt.println("                                          facet (facet:<task_id>:<attempt_no>:<kind>), a recall citation id")
	fmt.println("                                          verbatim (task_<id>, task_<id>#<attempt>, cmt_<id>,")
	fmt.println("                                          task_<id>:<attempt>:handoff|decision|dead_end:<part>,")
	fmt.println("                                          task_<id>:event|scope:<n>:<signal>), or file at commit")
	fmt.println("                                          (dir:<dir_id>:<rev>:<path>, <path>@<rev>, or <path>).")
	fmt.println("  create --title <t> --assignee <agent-id> Create a task (draft until published). --assignee is required")
	fmt.println("                                          (or brief.assignee in --brief-file).")
	fmt.println("      [--description <d>] [--priority p0|p1|p2] [--bridge <bridge-id>]")
	fmt.println("      [--reviewer <agent-id|user,...>] [--require-user-approval] [--depends-on <id,id>] [--chain <id>]")
	fmt.println("      BRIEF (what publish validates): --goal <g> --acceptance <a> (repeatable)")
	fmt.println("      [--input <ref>]... [--review-focus <agent-id>=<what to check>]... [--brief-file <path.json>]")
	fmt.println("      --brief-file is a JSON object with any of: goal, acceptance, inputs, assignee, reviewers,")
	fmt.println("      review_focus, budget, output, on_output, requires_user_approval, approver, gate.")
	fmt.println("      --review-role/--review-roles were removed and are refused (review_roles_removed).")
	fmt.println("      Flags override its fields. Other keys are rejected (unknown_brief_fields). --verify,")
	fmt.println("      --auto-submit and --require-independent-verify were removed: ignored with a warning.")
	fmt.println("  update <task-id>                        Edit an existing task (any agent of the owner;")
	fmt.println("                                          including dependency edits; same-chain, DAG and started-input guards apply).")
	fmt.println("      [--title <t>] [--description <d>] [--priority p0|p1|p2] [--assignee <agent-id>]")
	fmt.println("      [--reviewer <agent-id|user,...>] [--require-user-approval | --no-require-user-approval]")
	fmt.println("      [--depends-on <id,id>] [--bridge <bridge-id>] + the same BRIEF flags as create")
	fmt.println("      [--clear-<field>]... [--replace-brief]")
	fmt.println("      Brief fields are a top-level merge into the stored brief: keys you pass replace")
	fmt.println("      the stored value, a JSON null (or --clear-<field>, e.g. --clear-budget) removes the")
	fmt.println("      key, and keys you leave out are kept. --replace-brief replaces the whole brief.")
	fmt.println("      Reviewers are durable agent ids (agt_…) or `user`; an inst_… id or the assignee is refused.")
	fmt.println("      --reviewer/--depends-on REPLACE the whole list (pass \"\" to clear); --bridge \"\" clears")
	fmt.println("      the pin. Live goal/acceptance edits require --expected-requirements-revision <n>")
	fmt.println("      and --reason <text>. Read the revision with task show; conflicts require a fresh read.")
	fmt.println("  publish <task-id> [--chain <id>]        Publish one ordinary draft task of your owner. Its chain must")
	fmt.println("                                          be published; 422 brief_incomplete lists missing brief fields.")
	fmt.println("  comment <task-id> --body <t>            Add a comment (the only way to comment).")
	fmt.println("      [--notify <id,id>]")
	fmt.println("  depend <task-id> --on <prerequisite>    Add one prerequisite to a ticket. <prerequisite> is")
	fmt.println("      [--chain <id>]                      <task-id>, task:<task-id>, or workflow_run:<run-id> (a")
	fmt.println("                                          chain-level graph edge on the whole run; --chain defaults")
	fmt.println("                                          to your chain). Other kinds are rejected; use")
	fmt.println("                                          `task-chain depend` for run-on-ticket or run-on-run edges.")
	fmt.println("                                          `update --depends-on` replaces the ticket-id list and takes")
	fmt.println("                                          ticket ids only.")
	fmt.println("")
	fmt.println("  create --repo <repo-id> [--dest <branch>] attaches the repo as the task is created, before it")
	fmt.println("  can start (otherwise the chain's previous task's repo is inherited). See `ham-ctl help repos`.")
	fmt.println("")
	fmt.println("  --assignee / --reviewer take durable agent ids (agt_...); --reviewer also takes `user` and is")
	fmt.println("  repeatable or comma-separated. Instance pins (inst_...) were removed in Task System v2 and are rejected.")
	fmt.println("")
	fmt.println("EXAMPLES")
	fmt.println("  ham-ctl task show task_1")
	fmt.println("  ham-ctl task create --title 'Add retry' --goal 'Retry transient 5xx in the client' \\")
	fmt.println("      --acceptance 'retries 3x with backoff' --acceptance 'unit test covers 503' \\")
	fmt.println("      --assignee agt_worker --reviewer agt_reviewer --review-focus agt_reviewer='retry bounds and tests'")
	fmt.println("  Leased tasks allow acceptance-only brief patches:")
	fmt.println("  ham-ctl task update task_1 --acceptance 'retries 3x with backoff' --acceptance 'logs each retry'")
	fmt.println("  ham-ctl task update task_1 --assignee agt_worker --reviewer agt_a --reviewer agt_b")
	fmt.println("  ham-ctl task publish task_1")
	fmt.println("  ham-ctl task unblock task_1 [--note <reason>]  (owner or any of its agents; retry a dispatch block after fixing placement)")
	fmt.println("  ham-ctl task fetch task_1 facet:task_1:2:handoff")
	fmt.println("  ham-ctl task fetch task_1 src/main.odin@HEAD")
	fmt.println("  ham-ctl task readiness task_1   (why a task is not ready: each prerequisite's state, merge state and reason)")
	fmt.println("  ham-ctl task comment task_1 --body 'pushed fix' --notify inst_rev")
}

print_help_chat :: proc() {
	fmt.println("ham-ctl chat — read your inbox / send to the user or another agent")
	fmt.println("")
	fmt.println("VERBS")
	fmt.println("  read [--limit N] [--since T] [--include-read] [--transcript]   Read messages.")
	fmt.println("      [--agent-instance-id <inst-id>]   Read another agent's inbox (same owner). Default: your own inbox.")
	fmt.println("  send --to <user|agent-instance-id> --body <t> | --stdin        Send a message.")
	fmt.println("      [--option <label>]... [--options <a,b>] [--expected-answers <...>] [--choices <...>]")
	fmt.println("      [--actions <a,b> | --action <act>]")
	fmt.println("      [--artifact <art-id>]...  Attach existing artifacts (repeatable or comma-separated; e.g. a voice reply).")
	fmt.println("      [--questions-file <path.json>]  Version 1 grouped questions (user only; cannot combine with flat options).")
	fmt.println("      [--reply-to <message-id>]  The user message this reply answers (user only). Default: the messages")
	fmt.println("                                 you consumed since your previous reply.")
	fmt.println("      [--chain <chain-id>]...  The task chains this message is about (user only), named beside it in a")
	fmt.println("                               project chat. Omit for a message about the whole project.")
	fmt.println("      Question text and option labels are vault-encrypted; each question also accepts custom text.")
	fmt.println("      --to is REQUIRED: `user` for the bound user, or an agent-instance-id.")
	fmt.println("  set-title <title>                                              DEPRECATED: conversation titles are unused;")
	fmt.println("                                                                 use `task-chain set-title` for a chain of your owner.")
	fmt.println("")
	fmt.println("EXAMPLES")
	fmt.println("  ham-ctl chat read")
	fmt.println("  ham-ctl chat send --to user --body 'Done — ready for review.'")
	fmt.println("  ham-ctl chat send --to user --body 'Choose the release settings.' --questions-file questions.json")
	fmt.println(`  questions.json: {"version":1,"questions":[{"id":"target","text":"Where?","options":[{"id":"stage","label":"Staging"},{"id":"prod","label":"Production"}]}]}`)
	fmt.println("  selection_mode defaults to single; use multiple to select several options. IDs: 1-64 ASCII letters/digits/_/-. Max 12 questions, 12 options each.")
	fmt.println("  ham-ctl chat send --to inst_reviewer --body 'Can you LGTM inst_task_1?'")
	fmt.println("  ham-ctl chat send --to user --body 'Voice reply attached.' --artifact art_voice123")
	fmt.println("")
	fmt.println("  Received messages list attachments as `artifacts: [{artifact_id, kind, mime}]`;")
	fmt.println("  kind is voice/audio/image/file/... and mime its media type (e.g. audio/ogg).")
}

print_help_artifact :: proc() {
	fmt.println("ham-ctl artifact — create / read / outline / patch / version artifacts")
	fmt.println("")
	fmt.println("VERBS")
	fmt.println("  list [--project <id>] [--agent-instance <id>] [--task <id>] [--chain <id>]")
	fmt.println("       [--kind <kind>] [--since <ts>] [--until <ts>] [--sort <field>]")
	fmt.println("       [--order <asc|desc>] [--limit <n>] [--cursor <c>] [--include-deleted]")
	fmt.println("  create --name <name> [--kind <kind>] [--content <text>|--file <path>|--stdin]")
	fmt.println("       [--content-type <mime>]  Media type, stored as content_type and mime (e.g. audio/ogg).")
	fmt.println("  create --name <name> --kind html-bundle (--directory <dir>|--file <bundle.zip>) [--entry <page.html>]")
	fmt.println("       Static site viewed in the Artifact Viewer: local HTML/CSS/images/fonts only;")
	fmt.println("       no JavaScript, no remote URLs (both are dropped when the page renders).")
	fmt.println("       Give exactly one of --directory or --file (not both; no --content/--stdin).")
	fmt.println("       --directory is packed as a ZIP (relative paths kept, symlinks skipped);")
	fmt.println("       --file must be a prepared ZIP. heimdall-artifact.json {\"format_version\":1,")
	fmt.println("       \"entrypoint\":\"<page>\"} is generated or validated. Entry: the manifest")
	fmt.println("       entrypoint or --entry (they must agree if both are set), else the root")
	fmt.println("       index.html, else the only .html/.htm file; otherwise --entry is required.")
	fmt.println("       Paths are relative to the bundle root and case-sensitive.")
	fmt.println("       Limits: 15 MiB archive, 50 MiB expanded, 1000 files, 15 MiB per file.")
	fmt.println("  show <artifact-id> [--with-content]")
	fmt.println("  content|read <artifact-id> [--version N] [--lines A-B] [--section '<heading>'] [--file <member>]")
	fmt.println("       Print the content, or only the requested slice (decrypted locally).")
	fmt.println("       --section takes 'Title' or '## Title'; --file reads one html-bundle member.")
	fmt.println("  outline <artifact-id> [--version N]  Compact structure, no raw content: Markdown headings")
	fmt.println("       with line ranges, html-bundle files + sizes + #id/[data-*] landmarks, JSON key paths.")
	fmt.println("  download <artifact-id> --dir <dir>   Write to a file (inferred extension).")
	fmt.println("")
	fmt.println("VERSIONS  (every <artifact-id> also accepts artifact://<id> and artifact://<id>@vN)")
	fmt.println("  versions <artifact-id> [--limit N] [--before N]   Version history, newest first.")
	fmt.println("  update <artifact-id> --base-version N --summary '<what changed>'")
	fmt.println("       (--file <path> | --directory <dir> | --content <text> | --stdin) [--content-type <mime>]")
	fmt.println("       Upload a full new version v(N+1); html-bundles take --directory or --file <zip>.")
	fmt.println("  rollback <artifact-id> --to-version N --base-version M --summary '<why>'")
	fmt.println("       Make vN's content the new head v(M+1); history is kept.")
	fmt.println("  patch <artifact-id> --base-version N --summary '<what changed>' [--dry-run]")
	fmt.println("       (--ops-file <ops.json> | --replace '<old>' | --lines A-B | --section '<heading>' [--include-heading]")
	fmt.println("        | --element-id <id>) (--with '<new>' | --with-file <path>) [--file <member>]")
	fmt.println("       Decrypts vN locally, applies the edits atomically and uploads v(N+1). Any failing")
	fmt.println("       edit (a --replace that matches 0 or >1 times, a missing section/id/path) aborts")
	fmt.println("       with nothing uploaded. --file applies the edit to one html-bundle member;")
	fmt.println("       untouched members stay byte-identical. Ops file: {\"ops\":[{\"op\":\"replace_text\",")
	fmt.println("       \"old\",\"new\"} | replace_lines {start,end,text} | replace_section {heading,text}")
	fmt.println("       | replace_id_outer {id,html} | json_patch {patch:[RFC 6902 add/remove/replace/test]}")
	fmt.println("       | patch_file {path,ops} | put_file {path,content|content_base64|from_file}")
	fmt.println("       | delete_file {path} | rename_file {from,to}]}")
	fmt.println("  Content and --summary are sealed with the vault keyring before upload. A stale")
	fmt.println("  --base-version exits 3 with code version_conflict and the current version.")
	fmt.println("")
	fmt.println("COMMENTS  (anchored review threads; bodies and quotes are sealed/opened locally)")
	fmt.println("  comments <artifact-id> [--open-only | --status open|resolved] [--version N]")
	fmt.println("       [--with-context [--context-lines 15]]")
	fmt.println("       Threads with decrypted comments. --with-context decrypts ONE version (--version N,")
	fmt.println("       else the head) once and attaches each thread's excerpt only: +/-N lines around a")
	fmt.println("       text anchor (re-found by its quote), or the outer HTML of an html_node selector.")
	fmt.println("  comment <artifact-id> --body '<text>' | --body-file <path>")
	fmt.println("       [--thread <tid>] [--version N] [--anchor-file <anchor.json>] [--mention <id,...>]")
	fmt.println("       [--resolve | --addressed-in-version N | --reopen]")
	fmt.println("       No --thread: open a thread (general, or anchored by --anchor-file, e.g.")
	fmt.println("       {\"kind\":\"text\",\"text_quote\":\"...\",\"line_start\":12} or")
	fmt.println("       {\"kind\":\"html_node\",\"page_path\":\"index.html\",\"selector\":\"#pricing\"}).")
	fmt.println("       --thread: reply; with --resolve/--addressed-in-version it then resolves")
	fmt.println("       (a status change alone needs no --body). --mention takes inst_..., agt_... or")
	fmt.println("       kind:id (user:<id>); @inst_.../@agt_... in the body are mentions too. Mentioned")
	fmt.println("       agents get one wake notice; the ids travel in plaintext, the prose never does.")
	fmt.println("  mentions [--status open|resolved|any] [--since <ts>] [--limit 50] [--cursor <c>]")
	fmt.println("       [--with-comments]")
	fmt.println("       Threads on ANY artifact that @mention you (this instance, or your agent on")
	fmt.println("       artifacts of your chain/project), newest first; default open only. Use it to")
	fmt.println("       catch up on mentions you may have missed. Each row carries the ready-to-run")
	fmt.println("       resolve/reopen command; --with-comments decrypts the comments too.")
	fmt.println("")
	fmt.println("EXAMPLES")
	fmt.println("  ham-ctl artifact list --limit 10")
	fmt.println("  ham-ctl artifact list --kind markdown --sort created_at --order desc")
	fmt.println("  ham-ctl artifact create --name test-log --kind markdown --file /tmp/test.log")
	fmt.println("  ham-ctl artifact create --name reply.ogg --kind audio --content-type audio/ogg --file reply.ogg")
	fmt.println("  ham-ctl artifact create --name site --kind html-bundle --directory ./site")
	fmt.println("  ham-ctl artifact create --name report --kind html-bundle --directory ./site --entry docs/index.html")
	fmt.println("  (cd site && zip -r ../site.zip .) && ham-ctl artifact create --name site --kind html-bundle --file site.zip")
	fmt.println("  ham-ctl artifact content art_123")
	fmt.println("  ham-ctl artifact outline art_123")
	fmt.println("  ham-ctl artifact read artifact://art_123@v2 --section '## Setup'")
	fmt.println("  ham-ctl artifact patch art_123 --base-version 3 --summary 'fix typo' --replace 'teh' --with 'the'")
	fmt.println("  ham-ctl artifact comments art_123 --open-only --with-context --context-lines 5")
	fmt.println("  ham-ctl artifact comment art_123 --thread ath_9 --body 'Fixed in v4' --addressed-in-version 4")
	fmt.println("  ham-ctl artifact mentions --with-comments")
	fmt.println("  ham-ctl artifact patch art_site --base-version 1 --summary 'new hero' --file index.html --element-id hero --with-file hero.html")
	fmt.println("  ham-ctl artifact update art_123 --base-version 4 --summary 'rewrite' --file report.md")
	fmt.println("  ham-ctl artifact rollback art_123 --to-version 2 --base-version 5 --summary 'restore v2'")
	fmt.println("  ham-ctl artifact download art_123 --dir /tmp")
}

print_help_memory :: proc() {
	fmt.println("ham-ctl memory — list, show, read content, or propose durable memories")
	fmt.println("")
	fmt.println("VERBS")
	fmt.println("  list [--agent-ids <id,...>] [--project-ids <id,...>] [--bridge-ids <id,...>] [--template-ids <id,...>]")
	fmt.println("      [--status <s>] [--type <t>] [--limit <n>]")
	fmt.println("      List memories (metadata only, no bodies). Legacy agent and bridge filters are read-only.")
	fmt.println("  show <memory-id>")
	fmt.println("      Show full memory details including body and evidence.")
	fmt.println("  content <memory-id>")
	fmt.println("      Print the raw memory body to stdout.")
	fmt.println("  propose --type <type> --title <title> --body <text> [--description <text>] [--evidence <text>]")
	fmt.println("      [--supersedes <id>] [--project <id> | --global] [--template <id>] [--agent <agt_id>]")
	fmt.println("  create --type <type> --title <title> --body <text> [--description <text>] [--evidence <text>] [--project <id> | --global] [--template <id>] [--agent <agt_id>]")
	fmt.println("  update <memory-id> [--type <type>] [--title <title>] [--description <text>] [--body <text>] [--evidence <text>] [--project <id> | --global] [--template <id>] [--agent <agt_id>]")
	fmt.println("  archive <memory-id>")
	fmt.println("  propose asks the user to approve; create makes an active memory at once.")
	fmt.println("  Propose and create use your current project by default. Outside a project, choose --project <id> or --global.")
	fmt.println("  --template <id> limits the audience to one role. Without it, the memory applies to any role in the selected scope.")
	fmt.println("  --agent <agt_id> limits the audience to one durable agent identity (all its instances). Without it, any agent qualifies.")
	fmt.println("")
	fmt.println("EXAMPLES")
	fmt.println("  ham-ctl memory list")
	fmt.println("  ham-ctl memory list --type fact --status active")
	fmt.println("  ham-ctl memory show mem_123")
	fmt.println("  ham-ctl memory content mem_123")
	fmt.println("  ham-ctl memory propose --type fact --title 'Test command' --body 'odin check src/hub'")
	fmt.println("  ham-ctl memory propose --type habit --title 'Reviewer checklist' --body '...' --template tmpl_reviewer")
	fmt.println("  ham-ctl memory propose --type habit --title 'Cite file:line in findings' --body '...' --agent agt_123")
}

print_help_cards :: proc() {
	fmt.println("ham-ctl cards — Curator action cards")
	fmt.println("")
	fmt.println("VERBS")
	fmt.println("  list [--status <s>] [--scope <s>] [--provider <p>] [--project <id>] [--limit <n>]")
	fmt.println("                                      List cards matching filters.")
	fmt.println("  show    <card-id> [--json|--raw]    Show card detail (formatted or raw JSON).")
	fmt.println("  create  --title <title>             Create a new action card.")
	fmt.println("      [--rationale <t>] [--scope <project|global>] [--provider <p>]")
	fmt.println("      [--confidence <float>] [--project <id>] [--source-refs <json>]")
	fmt.println("      [--operations <json>] [--guard <json>]")
	fmt.println("  discard <card-id>                   Withdraw an action card you created (no operations run).")
	fmt.println("  accept  <card-id>                   Accept card and atomically execute all operations.")
	fmt.println("")
	fmt.println("  (agent mode has no reject: that is hub/user mode only.)")
	fmt.println("")
	fmt.println("OPERATIONS  (a card's operation types; each carries a human `label` shown in the dashboard)")
	fmt.println("  task.review             Post your review verdict on a task. args: task_id, attempt_no,")
	fmt.println("                          [verdict approve|request_changes (default approve)],")
	fmt.println("                          [summary (required for request_changes)], [findings <json array>].")
	fmt.println("  memory.approve          Approve a pending memory proposal.")
	fmt.println("  memory.reject           Reject a pending memory proposal.")
	fmt.println("  memory.create           Create a new durable memory.")
	fmt.println("  memory.update           Edit an existing memory's fields or project/role scope.")
	fmt.println("  memory.delete           Archive (soft-delete) a memory.  (alias: memory.archive)")
	fmt.println("  project.update          Edit a project's name/description.")
	fmt.println("  project.delete          Archive (soft-delete) a project.")
	fmt.println("  task_chain.set_status   Change a task chain's status.")
	fmt.println("  agent.prompt            Send a prompt/message to an agent instance's conversation.")
	fmt.println("  agent.update            Edit a durable agent's fields (name/provider/model/instructions/...).")
	fmt.println("  agent.delete            Archive (soft-delete) a durable agent.")
	fmt.println("")
	fmt.println("  Operations run ATOMICALLY (all-or-nothing) only when a card is ACCEPTED; a single")
	fmt.println("  card may bundle several, and accepting executes them in order under your authority.")
	fmt.println("")
	fmt.println("EXAMPLES")
	fmt.println("  ham-ctl cards list")
	fmt.println("  ham-ctl cards create --title \"Run tests\" --operations '[{\"op\":\"task.review\",\"label\":\"Approve task\",\"args\":{\"task_id\":\"task_1\"}}]'")
	fmt.println("  ham-ctl cards show crd_123")
	fmt.println("  ham-ctl cards accept crd_123")
	fmt.println("  ham-ctl cards discard crd_123")
}

// ---- lease (Task System v2) ------------------------------------------------
// The lease IS your task: `lease next` returns the lease you hold (with its
// context pack) or claims the next task for you inline; `lease heartbeat`
// records progress without renewing ownership. submit /
// block retain waiting ownership; handoff releases it (taskv2_cmds.odin).
ctl_v2_lease :: proc(endpoint, token: string, tokens, args: []string) {
	action := pos(tokens, 0)
	switch action {
	case "recover":
        ctl_print_error_exit("unknown lease command: recover; use lease transfer <task-id> --instance <id>")
	case "transfer":
        tid := pos(tokens, 1)
        if tid == "" { print_help_lease(); return }
        ctl_agent_call_task(endpoint, token, strings.concatenate({"agent.lease.", action}, context.temp_allocator), ctl_v2_lease_claim_params(tid, args), args)
    case "next":
		ctl_agent_call_task(endpoint, token, "agent.lease.next", ctl_v2_lease_next_params(args, ctl_agent_cwd()), args)
	case "heartbeat":
		ctl_agent_call(endpoint, token, "agent.lease.heartbeat", ctl_v2_heartbeat_params(args))
	case "submit":
		ctl_v2_lease_submit(endpoint, token, args)
	case "withdraw":
		params, valid := ctl_v2_lease_withdraw_params(pos(tokens, 1), args)
		if !valid do ctl_print_error_exit("lease withdraw requires <task-id> --reason <text>")
		ctl_agent_call_task(endpoint, token, "agent.lease.withdraw", params, args)
	case "handoff":
		ctl_v2_lease_handoff(endpoint, token, args)
	case "switch":
		ctl_v2_lease_switch(endpoint, token, args, pos(tokens, 1))
	case "block":
		ctl_v2_lease_block(endpoint, token, args)
	case:
        if action != "" && action != "help" && action != "--help" {
            ctl_agent_call_task(endpoint, token, "agent.lease.claim", ctl_v2_lease_claim_params(action, args), args)
        } else {
            print_help_lease()
        }
	}
}

print_help_lease :: proc() {
	fmt.println("ham-ctl lease — your non-expiring task claim (Task System v2)")
	fmt.println("")
	fmt.println("VERBS")
    fmt.println("  <task-id> [--instance <id>] Claim a specific task; role follows its current state.")
    fmt.println("  transfer <task-id> --instance <id> [--reason <text>] [--request-id <id>] [--expected-generation <n>]")
    fmt.println("                             Coordinator targets must match the durable assignee/reviewer identity.")
	fmt.println("                             Request IDs and audit reasons are generated when omitted; no inspection is needed.")
	fmt.println("  next                       Return the lease you hold (status=current) or claim the next task")
	fmt.println("                             for you (status=granted); status=none when nothing is available.")
	fmt.println("                             status=waiting retains task/role through review or a block; only active permits work.")
	fmt.println("      TASK.md is rewritten only when the pack changed (pack_version); pack=null means")
	fmt.println("      TASK.md is current. --refresh forces a fresh pack and TASK.md.")
	fmt.println("  heartbeat [--note <text>]  Compatibility progress/requirements acknowledgement; no renewal needed.")
	fmt.println("      After reading refreshed TASK.md: --lease <id> --acknowledge-requirements-revision <n>.")
	fmt.println("  submit --summary <s> [handoff flags] [--output-file <json>] [--artifacts-file <json>]")
	fmt.println("                             Finish the attempt: the task goes to review (or done when it has no")
	fmt.println("                             reviewers). Commit first; report the checks you chose, the exact")
	fmt.println("                             commands and their outcomes in the summary. The old --verify,")
	fmt.println("                             --skip-verify, --skip-verify-reason and --auto flags are ignored")
	fmt.println("                             with a warning.")
	fmt.println("                             Changed requirements require --lease <id> --requirements-revision <n>.")
	fmt.println("                             User approval needs --headline and at least one --gist line.")
	fmt.println("                             Keep audit evidence in --summary, separate from the ask.")
	fmt.println("                             Submit-only: --link <label=ref> and --shot <artifact-id> (repeatable),")
	fmt.println("                             --plan-file <md> for the plan on this attempt. Resubmit if it changes.")
	fmt.println("                             The bridge attaches your repo state (head, dirty, files).")
	fmt.println("  withdraw <task-id> --reason <text>")
	fmt.println("                             As the submitting instance, withdraw before any verdict.")
	fmt.println("                             Resume work on the same ticket and resubmit for fresh review.")
	fmt.println("  handoff --summary <s> [handoff flags]")
	fmt.println("                             Stop without finishing; the task returns to ready with your handoff")
	fmt.println("                             (next_steps, …) for whoever picks it up next.")
	fmt.println("  switch <task_id> --summary <s> [handoff flags]")
	fmt.println("                             Hand the current task off (summary kept, attempt not")
	fmt.println("                             counted) and take <task_id> (must be ready) in one step; on 409")
	fmt.println("                             nothing changed and you still hold the current task.")
	fmt.println("  block --waiting-on <kind> --reason <text> [--ref <id>] [--summary <s>] [--source-message-id <id>]")
	fmt.println("                             Park the task (kind: user|coordinator|task|…); ownership waits.")
	fmt.println("                             Workers route decision blocks to coordinator. Only the coordinator")
	fmt.println("                             or work with no coordinator blocks on user.")
	fmt.println("                             User blocks need --headline, --gist and --option unless --free-text.")
	fmt.println("  Ask flags: --headline <text>, --gist <line> (repeat), --option <id=label> (repeat),")
	fmt.println("  --recommended <option-id>. For a hint, give --option a JSON object with id, label and hint.")
	fmt.println("  Do not put Hub IDs or commit hashes in display text.")
	fmt.println("  --body-file <md>: optional short Markdown body (800 characters), plus at most one")
	fmt.println("  mermaid diagram (1000 characters). Use Markdown in the body when it makes the decision")
	fmt.println("  easier: a short list, a small table, or one small Mermaid diagram for a flow or a")
	fmt.println("  before/after. Leave it out when the headline and gist are enough. Never repeat the gist;")
	fmt.println("  long detail goes in the plan or a linked artifact.")
	fmt.println("")
	fmt.println("  Handoff flags: --decision <text> and --dead-end <text> (repeat for each item) and --next-steps <s>,")
	fmt.println("  or --handoff-file <json> instead. Decisions and dead ends reach every task that waits for this one")
	fmt.println("  and the next attempt; record what you chose and what did not work.")
	fmt.println("")
	fmt.println("  heartbeat, submit, handoff, switch and block take [--lease <id>] (defaults to your current lease).")
	fmt.println("  Handoff, output and artifacts files")
	fmt.println("  are JSON objects/arrays: handoff {summary?, decisions?, dead_ends?, next_steps?}; output = the")
	fmt.println("  brief's output contract; artifacts = {items:[{kind:file|url|preview_port, ref, label}]}.")
	fmt.println("  A 409 lease_lost means ownership was revoked or changed: stop and refresh context.")
	fmt.println("")
	fmt.println("EXAMPLES")
	fmt.println("  ham-ctl lease next")
	fmt.println("  ham-ctl lease heartbeat --note \"tests green, writing docs\"")
	fmt.println("  ham-ctl lease submit --summary \"implemented X; odin test src/ctl: 42/42 pass\" --artifacts-file artifacts.json")
	fmt.println("  ham-ctl lease submit --summary \"rotation done\" --decision \"sha256 for token hashes\" --dead-end \"bcrypt: too slow per request\"")
	fmt.println("  ham-ctl lease submit --summary \"Checked rollout constraints\" --plan-file plan.md --headline \"Approve the staged rollout\" --gist \"A small group gets access first.\"")
	fmt.println("  ham-ctl lease block --waiting-on coordinator --reason \"Confirm which datasets may be used\"")
	fmt.println("  ham-ctl lease handoff --summary \"half done\" --next-steps \"wire the CLI flag; add tests\"")
	fmt.println("  ham-ctl lease switch task_123 --summary \"paused after the parser\" --next-steps \"finish the printer\"")
	fmt.println("  ham-ctl lease submit --summary \"Compared both rollouts\" --headline \"Approve the staged rollout\" --gist \"A small group gets access first.\" --body-file rollout.md")
	fmt.println("  ham-ctl lease block --waiting-on user --reason \"need a target\" --headline \"Where should this run?\" --gist \"Choose an environment\" --option stage=Staging --option prod=Production")
}

// Request builders use the command scratch allocator: request body/path storage
// lives through the synchronous transport call and is reclaimed with that arena.
ctl_capability_request :: proc(req: Ctl_Request, args: []string) {
	transport, ok := resolve_ctl_transport(args)
	if !ok do os.exit(1)
	ctl_projects_request_and_decrypt(transport, req, args)
}

// Keep proposal and direct-write encryption identical, including empty values.
ctl_memory_seal_fields :: proc(args: []string, title, description, body, evidence: string) -> (string, string, string, string) {
	context.allocator = context.temp_allocator
	values := [4]string{title, description, body, evidence}
	keyring: ^vault.Vault_Keyring
	for &value in values {
		if value == "" || is_vault_armored(value) do continue
		if keyring == nil do keyring = ctl_vault_keyring_for_write(args)
		value = ctl_seal_or_exit(value, keyring)
	}
	return values[0], values[1], values[2], values[3]
}

ctl_memory_write_request :: proc(verb, id: string, args: []string) -> (Ctl_Request, bool, string) {
	context.allocator = context.temp_allocator
	if verb == "archive" {
		if id == "" do return {}, false, "usage: ham-ctl memory archive <memory-id>"
		return {method = .POST, path = ctl_api("memories", id, "archive"), body = ctl_empty_object_body()}, true, ""
	}
	if verb == "create" {
		for flag in ([]string{"--type", "--title", "--body"}) {
			if option_value(args, flag, "") == "" do return {}, false, "usage: ham-ctl memory create --type <type> --title <title> --body <text> [--description <text>] [--evidence <text>] [--project <id> | --global] [--template <id>] [--agent <agt_id>]"
		}
	} else if id == "" {
		return {}, false, "usage: ham-ctl memory update <memory-id> [fields] [--project <id> | --global] [--template <id>] [--agent <agt_id>]"
	}
	scope, scope_err := ctl_memory_scope_flags(args)
	if scope_err != "" do return {}, false, scope_err
	if verb != "create" && scope.scope == "" && (scope.template_id != "" || scope.agent_id != "") do return {}, false, "Choose --project <id> or --global when changing a memory's role or agent."
	fields := make(json.Object)
	title, desc, body, ev := ctl_memory_seal_fields(args,
		option_value(args, "--title", ""), option_value(args, "--description", ""),
		option_value(args, "--body", ""), option_value(args, "--evidence", ""))
	names := [5]string{"type", "title", "description", "body", "evidence"}
	values := [5]string{option_value(args, "--type", ""), title, desc, body, ev}
	for name, i in names {
		if has_flag(args, strings.concatenate({"--", name})) {
			fields[name] = json.String(values[i])
		}
	}
	if scope.scope != "" do fields["scope"] = json.String(scope.scope)
	if scope.project_id != "" do fields["project_id"] = json.String(scope.project_id)
	if scope.template_id != "" do fields["template_id"] = json.String(scope.template_id)
	if scope.agent_id != "" do fields["agent_id"] = json.String(scope.agent_id)
	if verb == "create" {
		fields["status"] = json.String("active")
		return {method = .POST, path = ctl_api("memories"), body = httpc.json_body(fields)}, true, ""
	}
	return {method = .PATCH, path = ctl_api("memories", id), body = httpc.json_body(fields)}, true, ""
}

ctl_agents_identity_request :: proc(verb, id: string, args: []string) -> (Ctl_Request, bool, string) {
	context.allocator = context.temp_allocator
	usage := "usage: ham-ctl agents identity update <agent-id> [--name <name>] [--slug <slug>] [--template <template-id>] [--instructions <text> | --instructions-file <path>] [--permission-mode <yolo|ask>]"
	if verb == "show" {
		if id == "" do return {}, false, "usage: ham-ctl agents identity show <agent-id>"
		return {method = .GET, path = ctl_api("agents", id)}, true, ""
	}
	if id == "" do return {}, false, usage
	if has_flag(args, "--instructions") && has_flag(args, "--instructions-file") {
		return {}, false, "use --instructions or --instructions-file, not both"
	}
	if has_flag(args, "--permission-mode") {
		mode := option_value(args, "--permission-mode", "")
		if mode != "yolo" && mode != "ask" do return {}, false, "--permission-mode must be yolo or ask"
	}
	fields := make(json.Object)
	flags := [6]string{"--name", "--slug", "--template", "--instructions", "--permission-mode", "--instructions-file"}
	names := [6]string{"name", "slug", "template_id", "instructions", "permission_mode", "instructions"}
	for flag, i in flags {
		if !has_flag(args, flag) do continue
		value := option_value(args, flag, "")
		if flag == "--instructions-file" {
			data, err := os.read_entire_file(value, context.temp_allocator)
			if err != nil || !utf8.valid_string(string(data)) do return {}, false, "could not read --instructions-file"
			value = string(data)
		}
		fields[names[i]] = json.String(value)
	}
	if len(fields) == 0 do return {}, false, usage
	return {method = .PATCH, path = ctl_api("agents", id), body = httpc.json_body(fields)}, true, ""
}

// Params for agent.task_chain.knowledge_check, in the temp allocator; "" on a
// usage error. A plaintext note is sealed here, so the Hub only stores ciphertext.
ctl_knowledge_check_params :: proc(args: []string, chain_arg: string) -> string {
	context.allocator = context.temp_allocator
	fields := make([dynamic]string, context.temp_allocator)
	if cid := option_value(args, "--chain", chain_arg); cid != "" do append(&fields, json_kv("chain_id", cid))
	check := option_value(args, "--check", "")
	outcome := option_value(args, "--outcome", "")
	note := option_value(args, "--note", "")
	if outcome == "" {
		if check != "" || note != "" do return ""
		return json_object_from_slice(fields[:])
	}
	if check == "" || (outcome != "acted" && outcome != "discarded") do return ""
	append(&fields, json_kv("check_id", check), json_kv("outcome", outcome))
	if note != "" {
		if !is_vault_armored(note) do note = ctl_seal_or_exit(note, ctl_vault_keyring_for_write(args))
		append(&fields, json_kv("note", note))
	}
	return json_object_from_slice(fields[:])
}

print_help_delivery :: proc() {
	fmt.println(`ham-ctl repos | ham-ctl delivery
Repo tasks: which repo and destination a task delivers to, and what reached it.
Agents can run every command here; nothing is reserved for the operator.
  ham-ctl repos list [--project-id <id>]
  ham-ctl repos add --url <remote> [--name <n>] [--default-branch <b>] [--project-id <id>]
  ham-ctl repos link --repo-id <id> --project-id <id>   add a repo to a project
  ham-ctl repos assign --task-id <id> (--repo-id <id> [--dest <branch>] | --clear)
  ham-ctl repos machines --repo-id <id>        machines that hold a clone (to choose where to work)
  ham-ctl repos update --repo-id <id> [--name <n>] [--default-branch <b>] [--url <remote>]
  ham-ctl repos unlink --repo-id <id> --project-id <id>
  ham-ctl repos remove --repo-id <id>          only a repo no task uses
  ham-ctl delivery task --task-id <id>         state, counts, worktree, destination
  ham-ctl delivery chain --chain-id <id>
  ham-ctl delivery commits (--task-id <id> | --chain-id <id>)
  ham-ctl delivery files --task-id <id>
  ham-ctl delivery diff --task-id <id> --path <file>
  ham-ctl delivery branches --task-id <id>     destination choices
  ham-ctl delivery refresh --task-id <id>      re-check now (detects work landed outside Heimdall)
  ham-ctl delivery doctor --task-id <id>       what blocks delivery, with the command that fixes it
  ham-ctl delivery pr list --chain-id <id>     the chain's PRs and their tasks
  ham-ctl delivery pr add --chain-id <id> --url <pr link> [--task-ids a,b] [--head <branch>] [--title <t>]
  ham-ctl delivery pr link|unlink --pr-id <id> --task-id <id>
  ham-ctl delivery pr set --pr-id <id> --state open|draft|merged|closed [--merge-sha <sha>]
  ham-ctl delivery pr remove --pr-id <id>
  ham-ctl delivery pr open --task-id <id>      link that starts a PR for the task's branch
  ham-ctl repo link <repo-id> <folder>         use your own clone on this machine
A task in an open PR shows "In PR"; a PR set to merged lands its tasks.
Example:
  ham-ctl delivery doctor --task-id task_123`)
}

// ctl_task_create_repo_fields: a repo (and destination) attached as the task is
// created, before it can start (task create --repo/--dest).
ctl_task_create_repo_fields :: proc(fields: ^[dynamic]string, args: []string) {
	if r := option_value(args, "--repo", ""); r != "" do append(fields, json_kv("repo_id", r))
	if d := option_value(args, "--dest", ""); d != "" do append(fields, json_kv("dest_ref", d))
}
