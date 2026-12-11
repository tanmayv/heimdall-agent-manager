package agent

import "core:encoding/json"
import "core:strings"
import "core:testing"
import domain "odin_test:hub/domain"

@(test)
test_launch_resume_only_for_continuing_starts :: proc(t: ^testing.T) {
	testing.expect_value(t, launch_resume_for(.Context_Rollover, 2, "claude", "opus").reason, Start_Reason.Context_Rollover)
	testing.expect_value(t, launch_resume_for(.Reconfiguration, 1, "claude", "opus").reason, Start_Reason.Reconfiguration)
	testing.expect_value(t, launch_resume_for(.Provider_Failover, 1, "claude", "opus").reason, Start_Reason.Provider_Failover)
	testing.expect_value(t, launch_resume_for(.User_Restart, 1, "claude", "opus").reason, Start_Reason.User_Restart)
	// No earlier run: nothing to resume.
	testing.expect_value(t, launch_resume_for(.User_Restart, 0, "claude", "opus").reason, Start_Reason.Unspecified)
	// Wakes and first starts begin a fresh conversation.
	for reason in ([]Start_Reason{.User_Start, .User_Message, .Lease_Wake, .Bridge_Wake, .Coordinator_Wake, .Event_Wake, .Instance_Create}) {
		testing.expect_value(t, launch_resume_for(reason, 3, "claude", "opus").reason, Start_Reason.Unspecified)
	}
}

@(test)
test_launch_payload_carries_resume_block :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	defer free_all(context.temp_allocator)
	inst := domain.Agent_Instance{agent_instance_id = "inst_1", agent_id = "agent_1", provider = "codex", model = "gpt-5", run_count = 4, launch_epoch = "ep_2"}

	fresh := launch_command_json_full(nil, "cmd_1", inst)
	testing.expect(t, !strings.contains(fresh, `"resume"`), "a fresh launch has no resume block")

	resume := launch_resume_for(.Reconfiguration, 3, "claude", "opus \"4\"")
	launch := launch_command_json_full(nil, "cmd_2", inst, nil, resume)
	value, parse_err := json.parse_string(launch)
	testing.expect_value(t, parse_err, json.Error.None)
	payload := value.(json.Object)["payload"].(json.Object)
	block, has := payload["resume"].(json.Object)
	testing.expect(t, has, "launch payload carries resume")
	testing.expect_value(t, block["reason"].(json.String), "reconfiguration")
	testing.expect_value(t, block["previous_run_count"].(json.Float), 3)
	testing.expect_value(t, block["previous_provider"].(json.String), "claude")
	testing.expect_value(t, block["previous_model"].(json.String), "opus \"4\"")
	// The new run's own fields are unchanged.
	testing.expect_value(t, payload["provider"].(json.String), "codex")
	testing.expect_value(t, payload["run_count"].(json.Float), 4)
}

@(test)
test_start_ticket_resume_survives_clone_and_destroy :: proc(t: ^testing.T) {
	ticket := Start_Ticket{resume = launch_resume_clone(launch_resume_for(.Context_Rollover, 2, "claude", "sonnet")), allocator = context.allocator}
	testing.expect_value(t, ticket.resume.previous_model, "sonnet")
	start_ticket_destroy(&ticket)
	testing.expect_value(t, ticket.resume.reason, Start_Reason.Unspecified)
}
