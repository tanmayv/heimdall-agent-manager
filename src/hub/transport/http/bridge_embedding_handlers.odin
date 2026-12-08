package http

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:time"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import bridge_service "odin_test:hub/service/bridge"
import bridge_runtime "odin_test:hub/service/bridge_runtime"
import project_service "odin_test:hub/service/project"

// GET reads, PUT writes the selection, POST (…/fleet/embedding/build) asks the
// bridge to build pending vectors now, even while agents run (Build now).
bridge_embedding_command_for :: proc(method, body: string) -> (cmd: contracts.Bridge_Embedding_Command, valid: bool) {
	cmd = {
		type = contracts.BRIDGE_EMBEDDING_CONFIG_COMMAND,
		command_id = fmt.tprintf("embedding_config_%d", time.to_unix_nanoseconds(time.now())),
		write = method == "PUT",
		build_now = method == "POST",
	}
	if cmd.write {
		cmd.config = contracts.bridge_embedding_parse(body) or_return
	}
	return cmd, true
}

// Owner-checked Fleet read/write. The Bridge owns the setting and reports its
// live state. Only model metadata passes through the Hub.
bridge_embedding_config_handler :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Bridge_Handlers)(ctx)
	auth, authenticated, refusal := require_auth_any(h.auth, req)
	if !authenticated do return refusal
	id := path_part(req.path, 4)
	bridge, found, err := bridge_service.get_bridge(h.bridges, auth, id)
	if !found do return respond_error(err, req.request_id)
	defer domain.bridge_destroy(&bridge)

	cmd, valid := bridge_embedding_command_for(req.method, req.body)
	if !valid do return respond_error(domain.domain_error(.Validation_Failed, "invalid embedding tier, model or idle_only"), req.request_id)
	command, jerr := json.marshal(cmd, allocator = context.temp_allocator)
	if jerr != nil do return respond_error(domain.domain_error(.Internal_Error, "cannot encode embedding settings"), req.request_id)
	reply, received, relay_err := bridge_runtime.send_runtime_command_wait(h.bridge_runtime_registry, project_service.Runtime_Command{
		bridge_id = id, command_id = cmd.command_id, body_json = string(command),
	}, 10000)
	if !received do return respond_error(relay_err, req.request_id)
	defer delete(reply, runtime.default_allocator())
	result: contracts.Bridge_Embedding_Result
	if json.unmarshal_string(reply, &result, allocator = context.temp_allocator) != nil ||
	   result.command_id != cmd.command_id || result.type != contracts.BRIDGE_EMBEDDING_CONFIG_RESULT || !result.ok {
		return respond_error(domain.domain_error(.Internal_Error, "bridge could not read or save embedding settings"), req.request_id)
	}
	data, encode_err := json.marshal(result, allocator = context.temp_allocator)
	if encode_err != nil do return respond_error(domain.domain_error(.Internal_Error, "cannot encode embedding status"), req.request_id)
	return respond_success(string(data), req.request_id, auth_ctx_server_time(req))
}
