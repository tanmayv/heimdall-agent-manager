package main

import "core:fmt"
import "core:os"
import "core:strings"
import "odin_test:contracts"
import cfg_lib "odin_test:lib/config"
import httpc "odin_test:lib/httpc"

main :: proc() {
	// libcurl's global init must run once before any thread starts.
	if ok, msg := httpc.init(); !ok {
		fmt.eprintln(msg)
		os.exit(1)
	}
	// Zero the resolved vault keyring on every normal return path.
	defer ctl_vault_wipe()
	if len(os.args) == 2 && os.args[1] == "--version" {
		fmt.println("ham-ctl", contracts.APP_VERSION, "protocol", contracts.PROTOCOL_VERSION)
		return
	}

	cmd := command_tokens(os.args)
	defer delete(cmd)
	if len(cmd) == 0 {
		print_usage(cfg_lib.config_path_from_args(os.args), "")
		return
	}

	if flag, code, message, removed := ctl_removed_role_flag(cmd[:], os.args); removed {
		fmt.println(ctl_removed_role_flag_json(flag, code, message))
		os.exit(1)
	}

	if cmd[0] == "health" {
		url := hub_user_mode_url(os.args)
		if url == "" do url = "http://127.0.0.1:49328"
		tok := hub_user_mode_token(os.args)
		ctl_hub_request(ctl_hub_make(strings.trim_right(url, "/"), tok), {method = .GET, path = ctl_api("health")})
		return
	}

	if cmd[0] == "help" {
		ctl_help(cmd[:])
		return
	}

	// An agent with no Bridge joins its seat (direct_mode.odin).
	if cmd[0] == "join" && !has_flag(os.args, "--help") && !has_flag(os.args, "-h") {
		ctl_join_command(os.args)
		return
	}

	// Harness extension hooks run inside the provider's hook processes: dispatch
	// them before any mode logic so a missing agent context is a silent no-op.
	if cmd[0] == "extension" || cmd[0] == "extensions" {
		ctl_extension_command(cmd[:], os.args)
		return
	}

	// REQ-CLI-3: `search --help` must reach SEARCH help in BOTH modes. This check
	// used to live inside the user-mode-only block below, so in an agent context it
	// was unreachable: search fell through to the agent_ctx switch and ctl_agent_mode
	// answered --help with the ROOT overview, leaving the agent-mode flag surface
	// (--cursor, the typed id filters, the negations, --exclude) undocumented. It is
	// hoisted above the mode split and told which mode to render, because the two
	// modes genuinely accept different flags.
	// The positional `search help` is honoured in AGENT MODE ONLY, and that is a
	// deliberate asymmetry rather than an oversight. In agent mode it already
	// resolved to help (ctl_agent_mode treats a "help" action that way) and merely
	// printed the WRONG page, so only which page prints changes. In USER mode it
	// resolved to a genuine search for the word "help" — verified against a binary
	// built from HEAD — so treating it as help there would silently change search
	// behavior, which this task explicitly must not do.
	search_agent_ctx := ctl_in_agent_context(os.args)
	search_help_asked := has_flag(os.args, "--help") || has_flag(os.args, "-h") ||
		(search_agent_ctx && len(cmd) >= 2 && cmd[1] == "help")
	if cmd[0] == "search" && search_help_asked {
		print_search_help(search_agent_ctx)
		return
	}

	// User-mode search hits GET /api/v1/search with a user token. In an agent
	// context (bridge endpoint + agent token present) search instead routes
	// through agent mode (agent.search RPC) via the agent_ctx switch below, so
	// this early user-mode return is skipped when running as an agent.
	if cmd[0] == "search" && !(ctl_in_agent_context(os.args)) {
		ctl_search_command(cmd[:], os.args)
		return
	}

	if cmd[0] == "recall" {
		ctl_agent_mode(cmd[:], os.args)
		return
	}

	if cmd[0] == "vault" {
		ctl_vault_command(cmd[:], os.args)
		return
	}

	// Inside a sandbox box: the channel forwarder (docs/specs/sandboxed-agents.md §5.3).
	if cmd[0] == "sandbox" {
		ctl_sandbox_command(cmd[:], os.args)
		return
	}

	if cmd[0] == "setup" || cmd[0] == "doctor" {
		ctl_setup_command(os.args)
		return
	}

	if cmd[0] == "hub" || has_flag(os.args, "--hub") {
		ctl_hub_user_mode(cmd[:], os.args)
		return
	}

	if cmd[0] == "agent" || cmd[0] == "secure-form" || cmd[0] == "stream" || cmd[0] == "browser" || has_flag(os.args, "--agent-mode") {
		ctl_agent_mode(cmd[:], os.args)
		return
	}

	// Local machine: link your own clone of a repo for repo tasks.
	if cmd[0] == "repo" && len(cmd) > 1 && cmd[1] == "link" {
		ctl_repo_link_local(cmd[2:])
		return
	}

	// Provider Groups (REQ-PG-6): one REST contract for user and agent tokens.
	if cmd[0] == "provider-group" || cmd[0] == "provider-groups" {
		ctl_provider_group_command(cmd[1:], os.args)
		return
	}

	// Agent API v2: when running inside a Bridge-launched agent (local endpoint +
	// token exported by the managed run-dir bin/ham-ctl shim), the agent-facing
	// groups dispatch through agent mode WITHOUT the `agent` prefix. This takes
	// priority over the legacy user-mode task/task-chain commands.
	agent_ctx := ctl_in_agent_context(os.args)
	if agent_ctx {
		switch cmd[0] {
		case "bridge", "bridges", "agents", "task-chain", "task-chains",
		     "task", "tasks", "events", "channel", "channels", "chat", "chats", "artifact", "artifacts",
		     "automations", "memory", "skill", "skills", "topic", "cards", "card", "action", "actions", "context", "search", "shell",
		     "issue", "issues", "project", "projects", "lease", "review", "verify",
		     "workflow", "workflows", "app", "apps", "voice", "repos", "delivery":
			ctl_agent_mode(cmd[:], os.args)
			return
		}
	}

	// Agent-facing groups always render v2 help on --help even without an agent
	// context (so `ham-ctl task --help` documents the agent surface).
	if has_flag(os.args, "--help") || has_flag(os.args, "-h") {
		switch cmd[0] {
		case "bridge", "bridges", "agents", "task-chain", "task-chains", "task", "tasks", "events", "channel", "channels", "chat", "chats", "artifact", "artifacts", "automations", "memory", "topic", "cards", "card", "action", "actions", "shell", "issue", "issues", "project", "projects", "lease", "review", "verify", "workflow", "workflows", "app", "apps", "voice", "repos", "delivery":
			print_agent_help(cmd[:]); return
		}
	}

	if cmd[0]=="topic" {
		ctl_hub_topic(cmd[1:],os.args)
		return
	}

	// Skill catalog, user mode (owner REST; skill.odin). Agents were routed above.
	if cmd[0] == "skill" || cmd[0] == "skills" {
		ctl_skill_user_mode(cmd[:], os.args)
		return
	}

	if cmd[0] == "app" || cmd[0] == "apps" {
		ctl_app_command(cmd[:], os.args)
		return
	}

	if cmd[0] == "workflow" || cmd[0] == "workflows" {
		ctl_workflow_user_mode(cmd[:], os.args)
		return
	}

	// User-mode (no agent context): legacy hub-scoped task/chain commands.
	if cmd[0] == "task-chains" || cmd[0] == "task-chain" || cmd[0] == "chains" || cmd[0] == "chain" {
		ctl_task_chains_command(cmd[:], os.args)
		return
	}

	if cmd[0] == "tasks" || cmd[0] == "task" {
		ctl_tasks_command(cmd[:], os.args)
		return
	}

 if cmd[0] == "automations" {
  ctl_agent_mode(cmd[:],os.args)
  return
 }

	if cmd[0] == "issue" || cmd[0] == "issues" {
		ctl_issues_command(cmd[:], os.args)
		return
	}

	if cmd[0] == "projects" || cmd[0] == "project" {
		ctl_projects_command(cmd[:], os.args)
		return
	}

	if cmd[0] == "start-success" {
		if ctl_in_agent_context(os.args) {
			agent_cmd := [?]string{"agent", "start-success"}
			ctl_agent_mode(agent_cmd[:], os.args)
			return
		}
		fmt.println(`{"ok":false,"message":"start-success is only available as 'ham-ctl agent start-success' inside a Bridge-launched agent"}`)
		os.exit(1)
	}

	print_usage(cfg_lib.config_path_from_args(os.args), "")
}
