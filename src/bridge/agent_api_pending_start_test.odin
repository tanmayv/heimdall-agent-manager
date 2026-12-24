package main

// C4.2a: the hub answers 202 with pending_start when an instance's launch waits for the
// owner's cloud bridge. Through the bridge agent API's raw relay (agent.agents.new_instance
// and agent.agents.instance_start, as ham-ctl sends them), that answer comes back to the
// caller as data, with pending_start intact. A loopback HTTP server stands in for the hub.

import "base:runtime"
import "core:fmt"
import "core:net"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"

@(private = "file")
Pending_Hub :: struct {
	listener: net.TCP_Socket,
	requests: [2]string,
	served:   int,
}

PENDING_HUB_BODY :: `{"data":{"agent_instance_id":"inst_pending","bridge_id":"brg_cloud","runtime_status":"stopped","pending_start":"remote_start"}}`

@(private = "file")
pending_hub_serve :: proc(data: rawptr) {
	h := (^Pending_Hub)(data)
	context.allocator = runtime.heap_allocator()
	for h.served < len(h.requests) {
		client, _, err := net.accept_tcp(h.listener)
		if err != nil do return
		_ = net.set_option(client, .Receive_Timeout, 3 * time.Second)
		got := make([dynamic]byte)
		buf: [4096]byte
		for {
			n, rerr := net.recv_tcp(client, buf[:])
			if n <= 0 || rerr != nil do break
			append(&got, ..buf[:n])
			text := string(got[:])
			head_end := strings.index(text, "\r\n\r\n")
			if head_end < 0 do continue
			length := 0
			lower := strings.to_lower(text[:head_end], context.temp_allocator)
			if at := strings.index(lower, "content-length:"); at >= 0 {
				rest := strings.trim_left_space(lower[at + len("content-length:"):])
				for c in rest {if c < '0' || c > '9' do break; length = length * 10 + int(c - '0')}
			}
			if len(got) >= head_end + 4 + length do break
		}
		h.requests[h.served] = string(got[:])
		response := fmt.tprintf("HTTP/1.1 202 Accepted\r\nContent-Type: application/json\r\nContent-Length: %d\r\nConnection: close\r\n\r\n%s", len(PENDING_HUB_BODY), PENDING_HUB_BODY)
		_, _ = net.send_tcp(client, transmute([]byte)response)
		net.close(client)
		h.served += 1
	}
}

@(test)
test_agent_api_relays_a_202_pending_start_for_new_instance_and_start :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex); defer sync.mutex_unlock(&bridge_test_config_mutex)
	context.allocator = runtime.heap_allocator()
	old_url, old_token := bridge_config.daemon_url, bridge_config.bridge_token
	old_up := sync.atomic_load(&bridge_hub_runtime_up)
	defer {
		bridge_config.daemon_url, bridge_config.bridge_token = old_url, old_token
		sync.atomic_store(&bridge_hub_runtime_up, old_up)
	}
	listener, lerr := net.listen_tcp(net.Endpoint{address = net.IP4_Loopback, port = 0})
	if !testing.expect(t, lerr == nil) do return
	defer net.close(listener)
	_ = net.set_option(listener, .Receive_Timeout, 3 * time.Second)
	bound, _ := net.bound_endpoint(listener)
	url := fmt.aprintf("http://127.0.0.1:%d", bound.port)
	defer delete(url)
	bridge_config.daemon_url = url
	bridge_config.bridge_token = "test-only"
	sync.atomic_store(&bridge_hub_runtime_up, true)
	hub := Pending_Hub{listener = listener}
	worker := thread.create_and_start_with_data(&hub, pending_hub_serve)
	rec := Bridge_Local_Agent_Token_Record{agent_instance_id = "inst_caller", token_hash = "h", instance_token = "itok_pending", role = .Agent, run_count = 1}
	created := bridge_local_handle_agent_method("req_new", "agent.agents.new_instance", `{"agent_id":"agt_1","bridge_id":"brg_cloud"}`, rec)
	started := bridge_local_handle_agent_method("req_start", "agent.agents.instance_start", `{"instance_id":"inst_pending"}`, rec)
	thread.join(worker); thread.destroy(worker)
	defer {for r in hub.requests do delete(r); delete(created); delete(started)}
	testing.expect(t, strings.has_prefix(hub.requests[0], "POST /api/v1/agent-instances "), hub.requests[0])
	testing.expect(t, strings.has_prefix(hub.requests[1], "POST /api/v1/agent-instances/inst_pending/start "), hub.requests[1])
	for resp in ([]string{created, started}) {
		testing.expectf(t, strings.contains(resp, `"ok":true`) && strings.contains(resp, `"pending_start":"remote_start"`) && strings.contains(resp, `"agent_instance_id":"inst_pending"`), "relayed as data: %s", resp)
	}
}
