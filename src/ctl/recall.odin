package main

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import contracts "odin_test:contracts"

ctl_recall_value_flag :: proc(flag: string) -> bool {
	switch flag {
	case "--scope", "--project-ids", "--chain-ids", "--task-ids", "--near-project-id",
	     "--near-chain-id", "--near-task-id", "--token-budget", "--limit": return true
	}
	return false
}

ctl_recall_request :: proc(tokens, args: []string) -> (contracts.Agent_Recall_Request, string) {
	if len(tokens) != 1 || strings.trim_space(tokens[0]) == "" do return {}, "recall requires exactly one query"
	out := contracts.Agent_Recall_Request{query = tokens[0], token_budget = contracts.AGENT_RECALL_DEFAULT_BUDGET, limit = 20}
	for i := 1; i < len(args); i += 1 {
		flag := args[i]
		if !strings.has_prefix(flag, "--") do continue
		switch flag {
		case "--agent-mode": continue
		case "--include-archived": out.include_archived = true; continue
		case "--agent-token", "--bridge-endpoint":
			i += 1
			continue
		}
		if !ctl_recall_value_flag(flag) do return {}, "unknown recall option"
		if i+1 >= len(args) || strings.has_prefix(args[i+1], "--") do return {}, "missing recall option value"
		i += 1
		value := args[i]
		switch flag {
		case "--scope": out.scopes = value
		case "--task-ids": out.task_ids = value
		case "--chain-ids": out.chain_ids = value
		case "--project-ids": out.project_ids = value
		case "--near-task-id": out.near_task_id = value
		case "--near-chain-id": out.near_chain_id = value
		case "--near-project-id": out.near_project_id = value
		case "--token-budget", "--limit":
			n, ok := strconv.parse_int(value)
			max := contracts.AGENT_RECALL_MAX_BUDGET if flag == "--token-budget" else contracts.AGENT_RECALL_MAX_LIMIT
			if !ok || n < 1 || n > max do return {}, "recall budget or limit is out of range"
			if flag == "--token-budget" do out.token_budget = n
			else do out.limit = n
		}
	}
	return out, ""
}

ctl_agentmode_recall :: proc(endpoint, token: string, tokens, args: []string) {
	request, err := ctl_recall_request(tokens, args)
	if err != "" {
		fmt.println(json_object(json_kv_raw("ok", "false"), json_kv("code", "validation_failed"), json_kv("message", err)))
		os.exit(1)
	}
	wire, encode_err := json.marshal(request, allocator = context.temp_allocator)
	if encode_err != nil do os.exit(1)
	ctl_agent_call(endpoint, token, contracts.AGENT_RECALL_METHOD, string(wire))
}

print_recall_help :: proc() {
	fmt.println("ham-ctl recall <query> [--token-budget N] [--limit N] [--scope csv] [--include-archived]")
	fmt.println("  Search this Bridge's unlocked index and return a ranked JSON bundle with citations and warnings.")
	fmt.println("  Filter with --project-ids, --chain-ids or --task-ids (CSV).")
	fmt.println("  Boost nearby hits with --near-project-id, --near-chain-id or --near-task-id.")
}
