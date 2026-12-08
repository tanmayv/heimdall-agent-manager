package main

import "core:fmt"
import "core:strings"
import "core:sync"
import "core:testing"
import httpc "odin_test:lib/httpc"

@(private="file", thread_local)
task_prose_relay_capture: string

@(private="file")
task_prose_capture_fetch :: proc(req: httpc.Request) -> (httpc.Response, httpc.Error) {
	#partial switch body in req.body {
	case httpc.Json_Body: task_prose_relay_capture = strings.clone(string(body.encoded), context.temp_allocator)
	case httpc.Raw_Body: task_prose_relay_capture = strings.clone(string(body.bytes), context.temp_allocator)
	}
	return {status=200, body=transmute([]byte)strings.clone(`{}`)}, .None
}

@(test)
test_bridge_local_rpc_rejects_plain_task_prose_before_transport :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex)
	defer sync.mutex_unlock(&bridge_test_config_mutex)
	old := sync.atomic_load(&bridge_hub_runtime_up)
	sync.atomic_store(&bridge_hub_runtime_up, true)
	defer sync.atomic_store(&bridge_hub_runtime_up, old)
	rec := Bridge_Local_Agent_Token_Record{agent_instance_id="inst_prose_fixture", instance_token="synthetic"}
	for c in ([]struct {method, params: string}{
		{"agent.lease.submit", `{"summary":"private decision"}`},
		{"agent.lease.handoff", `{"summary":"private decision"}`},
		{"agent.work.complete", `{"chain_id":"chain_a","expected_work_revision":4,"summary":"private outcome"}`},
		{"agent.rest.request", `{"http_method":"POST","path":"/api/v1/task-chains/chain_a/work/complete","body":{"summary":"private outcome"}}`},
		{"agent.lease.switch", `{"task_id":"task_other","summary":"private decision"}`},
		{"agent.lease.block", `{"summary":"private decision"}`},
		{"agent.task.create", `{"title":"title","brief":{"goal":"private goal"}}`},
		{"agent.task.update", `{"brief":{"acceptance":["private acceptance"]}}`},
		{"agent.task_chain.propose", `{"tasks":[{"title":"private implicit","goal":null}]}`},
		{"agent.task.update", `{"description":"private description"}`},
		{"agent.rest.request", `{"http_method":"PATCH","path":"/api/v1/task-chains/chain_a/tasks/task_a","body":{"brief":{"goal":"private goal"}}}`},
		{"agent.rest.request", `{"http_method":"POST","path":"/api/v1/agent-actions/lease/submit","body":{"params":{"summary":"private summary"}}}`},
	}) {
		task_prose_relay_capture = ""
		response := bridge_local_handle_agent_method("rq_test", c.method, c.params, rec, task_prose_capture_fetch)
		defer delete(response)
		testing.expectf(t, task_prose_relay_capture == "" && strings.contains(response,"task_prose_unsealed"), "%s did not stop before transport: %s", c.method, response)
	}
	token := test_vault_seal("private summary", TEST_VAULT_KEY_HEX, allocator=context.temp_allocator)
	response := bridge_local_handle_agent_method("rq_test", "agent.lease.handoff",
		fmt.tprintf(`{{"summary":"%s"}}`,token), rec, task_prose_capture_fetch)
	defer delete(response)
	testing.expect(t, strings.contains(response,`"ok":true`) && strings.contains(task_prose_relay_capture,token) &&
		!strings.contains(task_prose_relay_capture,"private summary"))
}
