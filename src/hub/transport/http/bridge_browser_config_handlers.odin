package http

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:time"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import bridge_service "odin_test:hub/service/bridge"
import bridge_runtime_service "odin_test:hub/service/bridge_runtime"
import project_service "odin_test:hub/service/project"

// REQ-BRW-CFG-2: GET/PUT /api/v1/bridges/{id}/browser relays `browser_config`
// to the live owner-checked bridge, which owns validation and config.toml
// (src/bridge/browser_config.odin). The reply is the bridge's
// browser_config_result as-is; a path the bridge refuses is a 400.
bridge_browser_config_handler :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Bridge_Handlers)(ctx)
	auth, authenticated, auth_response := require_auth(h.auth, req)
	if !authenticated do return auth_response
	id := strings.trim_suffix(suffix_after(req.path, "/api/v1/bridges/"), "/browser")
	bridge, found, err := bridge_service.get_bridge(h.bridges, auth, id)
	if !found do return respond_error(err, req.request_id)
	defer domain.bridge_destroy(&bridge)
	write := req.method == "PUT"
	browser_binary, sealed_op := "", ""
	if write {
		value, sealed, valid := bridge_browser_config_body(req.body)
		if !valid do return respond_error(domain.domain_error(.Validation_Failed, "browser_binary must be a JSON string"), req.request_id)
		if !contracts.sealed_op_relayable(sealed) do return respond_error(domain.domain_error(.Validation_Failed, "sealed_op is not a sealed token"), req.request_id)
		browser_binary, sealed_op = value, sealed
	}
	command_id := fmt.tprintf("browser_config_%d", time.to_unix_nanoseconds(time.now()))
	// A save carries the user's seal; the bridge reads the path from it.
	command, _ := json.marshal(struct {type, command_id: string, write: bool, browser_binary, sealed_op: string}{"browser_config", command_id, write, browser_binary, sealed_op}, allocator = context.temp_allocator)
	reply, received, relay_err := bridge_runtime_service.send_runtime_command_wait(h.bridge_runtime_registry, project_service.Runtime_Command{bridge_id = id, command_id = command_id, body_json = string(command)}, 10000)
	if !received do return respond_error(relay_err, req.request_id)
	defer delete(reply, runtime.default_allocator()) // the runtime registry allocates command results there
	result: struct {type, command_id: string, ok: bool, error: string}
	if json.unmarshal_string(reply, &result, allocator = context.temp_allocator) != nil || result.command_id != command_id || result.type != "browser_config_result" {
		return respond_error(domain.domain_error(.Internal_Error, "bridge could not read or save the shared browser path"), req.request_id)
	}
	if result.ok do return respond_success(reply, req.request_id, auth_ctx_server_time(req))
	if result.error != "" do return respond_error(domain.domain_error(.Validation_Failed, result.error), req.request_id)
	return respond_error(domain.domain_error(.Internal_Error, "bridge could not read or save the shared browser path"), req.request_id)
}

// The PUT body must be a JSON object whose browser_binary is a string ("" clears it);
// sealed_op, when present, is a string too.
bridge_browser_config_body :: proc(body: string) -> (browser_binary, sealed_op: string, ok: bool) {
	parsed, parse_err := json.parse_string(body, allocator = context.temp_allocator)
	if parse_err != .None do return "", "", false
	object, is_object := parsed.(json.Object)
	if !is_object do return "", "", false
	value, is_string := object["browser_binary"].(json.String)
	if !is_string do return "", "", false
	sealed: json.String
	if raw, present := object["sealed_op"]; present {
		sealed, is_string = raw.(json.String)
		if !is_string do return "", "", false
	}
	return string(value), string(sealed), true
}
