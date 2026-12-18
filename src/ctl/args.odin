package main

import "core:strings"
import cfg_lib "odin_test:lib/config"

command_tokens :: proc(args: []string) -> [dynamic]string {
	cmd := make([dynamic]string)
	for i := 1; i < len(args); i += 1 {
		arg := args[i]
		if ctl_topic_value_flag(arg) || ctl_artifact_value_flag(arg) || ctl_recall_value_flag(arg) || ctl_user_ask_value_flag(arg) || arg == "--plan-file" || arg == "--env" || arg == "--branch" || arg == "--directory-id" || arg == "--base-sha" || arg == "--tag" || arg == "--commit" || arg == "--manifest" || arg == "--process" || arg == "--value-file" || arg == "--from" || arg == "--from-env" || arg == "--from-name" || arg == "--confirm" || arg == cfg_lib.CONFIG_PATH_FLAG || arg == "--as" || arg == "--daemon-url" || arg == "--hub-url" || arg == "--bridge-endpoint" || arg == "--agent-token" || arg == "--wrapper-bin" || arg == "--agent" || arg == "--agent-id" || arg == "--instance-id" || arg == "--instance" || arg == "--bridge-id" || arg == "--provider" || arg == "--model" || arg == "--conversation-id" || arg == "--chat-id" || arg == "--initial-body" || arg == "--slug" || arg == "--instructions" || arg == "--instructions-file" || arg == "--permission-mode" || arg == "--message" || arg == "--coordinator-agent-id" || arg == "--token" || arg == "--user-token" || arg == "--to" || arg == "--body" || arg == "--text" || arg == "--text-file" || arg == "--wait" || arg == "--limit" || arg == "--task-id" || arg == "--task" || arg == "--chain-id" || arg == "--chain" || arg == "--status" || arg == "--agent-instance-id" || arg == "--role" || arg == "--roles" || arg == "--use" || arg == "--final-summary" || arg == "--summary" || arg == "--user-id" || arg == "--client-instance-id" || arg == "--message-id" || arg == "--source-message-id" || arg == "--result" || arg == "--comment" || arg == "--title" || arg == "--description" || arg == "--goal" || arg == "--priority" || arg == "--assignee-agent-instance-id" || arg == "--assignee" || arg == "--reviewer-agent-instance-id" || arg == "--coordinator-agent-instance-id" || arg == "--coordinator" || arg == "--reviewer" || arg == "--comment-id" || arg == "--depends-on" || arg == "--subject-agent" || arg == "--subject-key" || arg == "--scope" || arg == "--type" || arg == "--memory-id" || arg == "--memory" || arg == "--proposal-id" || arg == "--decision" || arg == "--reason" || arg == "--evidence" || arg == "--source-task-id" || arg == "--source-task" || arg == "--expected-requirements-revision" || arg == "--acknowledge-requirements-revision" || arg == "--requirements-revision" || arg == "--expected-attempt" || arg == "--expected-head" || arg == "--expected-version" || arg == "--project-id" || arg == "--project" || arg == "--repo-url" || arg == "--repo" || arg == "--vcs-kind" || arg == "--default-path" || arg == "--path" || arg == "--content-type" || arg == "--name" || arg == "--anchor-type" || arg == "--anchor-value" || arg == "--anchor-note" || arg == "--cursor" || arg == "--since" || arg == "--target-project-id" || arg == "--target-role" || arg == "--target-team-kind" || arg == "--team" || arg == "--team-id" || arg == "--project-ids" || arg == "--role-key" || arg == "--role-keys" || arg == "--task-chain-type" || arg == "--task-chain-types" || arg == "--template-key" || arg == "--template" || arg == "--file" || arg == "--proposal-file" || arg == "--out" || arg == "--artifact-id" || arg == "--artifact" || arg == "--artifacts-file" || arg == "--artifacts" || arg == "--kind" || arg == "--mime" || arg == "--creator-id" || arg == "--origin-kind" || arg == "--origin-ref" || arg == "--data" || arg == "--version" || arg == "--change-reason" || arg == "--annotation-id" || arg == "--context-type" || arg == "--context-json" || arg == "--notify" || arg == "--persona" || arg == "--on" || arg == "--dir" || arg == "--content" || arg == "--last" || arg == "--agents" || arg == "--agent-ids" || arg == "--projects" || arg == "--bridge" || arg == "--bridges" || arg == "--bridge-ids" || arg == "--bridge-models" || arg == "--bridge-models-file" || arg == "--capacity" || arg == "--min-warm" || arg == "--idle-ttl" || arg == "--idle-ttl-seconds" || arg == "--template-id" || arg == "--templates" || arg == "--template-ids" || arg == "--exclude" || arg == "--task-ids" || arg == "--chain-ids" || arg == "--project-ids" || arg == "--conversation-ids" || arg == "--not-in-task-ids" || arg == "--not-in-chain-ids" || arg == "--not-in-project-ids" || arg == "--not-in-conversation-ids" || arg == "--card-id" || arg == "--card" || arg == "--confidence" || arg == "--source-refs" || arg == "--operations" || arg == "--guard" || arg == "--rationale" || arg == "--alternative" || arg == "--ttl-at" || arg == "--prompt" || arg == "--cron" || arg == "--timezone" || arg == "--delay" || arg == "--aggregate" || arg == "--interval" || arg == "--active-from" || arg == "--active-until" || arg == "--blackout-dates" || arg == "--target-run-at" || arg == "--action-id" || arg == "--actions" || arg == "--action" || arg == "--target-instance-id" || arg == "--target-agent-id" || arg == "--target-bridge-id" || arg == "--instance-strategy" || arg == "--label" || arg == "--port" || arg == "--signal" || arg == "--cmd" || arg == "--cwd" || arg == "--workdir" || arg == "--grep" || arg == "--offset" || arg == "--rows" || arg == "--cols" || arg == "--issue-id" || arg == "--issue" || arg == "--scope-type" || arg == "--target-id" || arg == "--target" || arg == "--bot" || arg == "--query" || arg == "-q" || arg == "--voter-id" || arg == "--voter" || arg == "--voter-name" || arg == "--author-id" || arg == "--author" || arg == "--author-name" || arg == "--created-by" || arg == "--events" || arg == "--event-type" || arg == "--verdict" || arg == "--questions-file" || arg == "--on-behalf-of" || arg == "--findings-file" || arg == "--handoff-file" || arg == "--next-steps" || arg == "--dead-end" || arg == "--output-file" || arg == "--brief-file" || arg == "--waiting-on" || arg == "--ref" || arg == "--lease" || arg == "--note" || arg == "--vcs-base" || arg == "--verify" || arg == "--skip-verify-reason" || arg == "--acceptance" || arg == "--input" || arg == "--inputs" || arg == "--inputs-file" || arg == "--expires-hours" || arg == "--request-id" || arg == "--after" || arg == "--run" || arg == "--execution" || arg == "--expected-revision" || arg == "--expected-work-revision" || arg == "--item" || arg == "--dependency" || arg == "--stage" || arg == "--workflow" || arg == "--on-output-workflow" || arg == "--output-schema" || arg == "--review-role" || arg == "--review-roles" || arg == "--review-focus" || arg == "--max-parallel" || arg == "--review-reserve" || arg == "--profile" || arg == "--provider-profile" || arg == "--provider-group" || arg == "--strategy" || arg == "--entry" || arg == "--entries-file" || arg == "--transport" || arg == "--apply" || arg == "--idempotency-key" || arg == "--check" || arg == "--outcome" {
			i += 1
			continue
		}
		if arg == "--remote" {
			if i + 1 < len(args) && !strings.has_prefix(args[i + 1], "--") do i += 1
			continue
		}
		if strings.has_prefix(arg, "--") do continue
		append(&cmd, arg)
	}
	return cmd
}

option_value :: proc(args: []string, name, fallback: string) -> string {
	for i := 0; i + 1 < len(args); i += 1 {
		if args[i] == name do return args[i + 1]
	}
	return fallback
}

has_flag :: proc(args: []string, name: string) -> bool {
	for arg in args {
		if arg == name do return true
	}
	return false
}

// ctl_removed_role_flag (REQ-SCHED-8): fleet roles, review roles and the unused
// role-targeting flags were removed. A caller that still passes one gets an
// error naming the replacement instead of the flag being silently ignored.
// `--role` stays valid for chain membership (`task-chain members add --role`).
// The flags stay in command_tokens' value list so their value never becomes a
// positional. Pure.
ctl_removed_role_flag :: proc(cmd: []string, args: []string) -> (flag: string, code: string, message: string, found: bool) {
	review_msg :: "review roles were removed: name each reviewer with --reviewer <agt_…|user> and what it should check with --review-focus <agt_…>=<text>"
	fleet_msg :: "fleet roles were removed: work goes to the task's --assignee and reviews to its --reviewer agents; `task-chain fleet pause|resume --agent <agt_…>` pauses the whole row"
	for f in ([?]string{"--review-role", "--review-roles", "--clear-review-roles"}) {
		if has_flag(args, f) do return f, "review_roles_removed", review_msg, true
	}
	if has_flag(args, "--roles") do return "--roles", "fleet_roles_removed", fleet_msg, true
	if has_flag(args, "--role") {
		membership := false
		for c in cmd do if c == "members" { membership = true; break }
		if len(cmd) > 0 && (cmd[0] == "topic" || (len(cmd)>1 && (cmd[0]=="hub" || cmd[0]=="agent") && cmd[1]=="topic")) do membership = true
		if !membership do return "--role", "fleet_roles_removed", fleet_msg, true
	}
	for f in ([?]string{"--target-role", "--role-key", "--role-keys"}) {
		if has_flag(args, f) do return f, "role_flag_removed", "role targeting was removed: target agents by id (agt_…)", true
	}
	return "", "", "", false
}

// ctl_removed_role_flag_json is the stdout error for a removed role flag. Pure.
ctl_removed_role_flag_json :: proc(flag, code, message: string) -> string {
	return json_object(json_kv_raw("ok", "false"), json_kv("code", code), json_kv("flag", flag), json_kv("message", strings.concatenate({flag, ": ", message}, context.temp_allocator)))
}
