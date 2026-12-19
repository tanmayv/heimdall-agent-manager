package main

import "core:encoding/hex"
import "core:encoding/json"
import "core:strings"
import "core:sync"
import "core:time"
import contracts "odin_test:contracts"
import os_random "odin_test:lib/os_random"

// `ham-ctl stream share|list|stop`: an agent shares one of its own tabs in the
// shared browser. The share adopts the tab as a browser session
// (browser_share_open in browser_session.odin), so people watch and use it in
// the Browser tab of the Heimdall UI, under the same shared control as any
// other session. The printed link, <ui>/#/streams/<session_id>, opens that tab.
// Stopping the share, or the sharing agent instance ending, ends the session;
// the agent's tab stays open.

STREAM_SHARE_OPEN_TIMEOUT :: 10 * time.Second

stream_local_method :: proc(method: string) -> bool {
	return method == "agent.stream.list" || method == "agent.stream.share" || method == "agent.stream.stop"
}

stream_instance_live :: proc(instance: string, run_count: int) -> bool {
	launch, active := bridge_runtime_instance_snapshot(instance)
	return active && launch.start_success_seen && launch.pty_process_alive && launch.stopped_intent_unix_ms == 0 &&
		bridge_agent_instance_run_count(instance) == run_count
}

stream_local_call :: proc(id, method, raw: string, rec: Bridge_Local_Agent_Token_Record) -> string {
	params: map[string]string
	if json.unmarshal_string(raw, &params, allocator = context.temp_allocator) != nil || len(params) != 1 {
		return bridge_local_response_error(id, "bad_request", "invalid stream request")
	}
	if !stream_instance_live(rec.agent_instance_id, rec.run_count) {
		return bridge_local_response_error(id, "forbidden", "agent instance is not running")
	}
	if method == "agent.stream.stop" {
		if !stream_share_stop(params["stream_id"], rec.agent_instance_id, rec.run_count) {
			return bridge_local_response_error(id, "not_found", "unknown stream")
		}
		return bridge_local_response_data(id, `{"stopped":true}`)
	}
	if method == "agent.stream.list" && params["sources"] != "tabs" ||
	   method == "agent.stream.share" && !stream_cdp_target_valid(params["tab"]) {
		return bridge_local_response_error(id, "bad_request", "invalid source")
	}
	profile := bridge_browser_profile_dir(bridge_config.data_dir, bridge_config.daemon_id)
	defer delete(profile)
	tabs, _, occupied, discovered := stream_cdp_list(profile)
	if occupied {
		return bridge_local_response_error(id, "source_unavailable", "port owned by another browser profile (or profile identity unavailable); check browser_cdp_port")
	}
	if !discovered do return bridge_local_response_error(id, "source_error", "local Chromium endpoint did not respond")
	if method == "agent.stream.list" {
		encoded, err := json.marshal(struct { tabs: []Stream_Tab }{tabs}, allocator = context.temp_allocator)
		if err != nil do return bridge_local_response_error(id, "internal", "could not encode sources")
		return bridge_local_response_data(id, string(encoded))
	}
	found := false
	for candidate in tabs {
		if candidate.id == params["tab"] { found = true; break }
	}
	if !found do return bridge_local_response_error(id, "not_found", "unknown tab")
	owner := bridge_enrolled_owner_user_id(bridge_config.daemon_id)
	if owner == "" do return bridge_local_response_error(id, "unavailable", "Bridge is not enrolled")
	origin, origin_code, origin_message := stream_ui_origin(rec)
	if origin_code != "" do return bridge_local_response_error(id, origin_code, origin_message)

	session_id, code := stream_share_session(owner, rec.agent_instance_id, rec.run_count, params["tab"])
	if code != "" {
		message := "the shared browser could not attach to the tab"
		if code == "unavailable" do message = "Bridge is disconnected from the Hub or every browser session slot is in use"
		return bridge_local_response_error(id, code, message)
	}
	encoded, _ := json.marshal(struct {link: string}{stream_share_link(origin, session_id)}, allocator = context.temp_allocator)
	return bridge_local_response_data(id, string(encoded))
}

// The Heimdall UI origin that shared-tab links start with, from the agent
// context; older Hubs omit ui_origin, so the enrolled Hub base is the fallback.
stream_ui_origin :: proc(rec: Bridge_Local_Agent_Token_Record) -> (origin, code, message: string) {
	base, base_ok := bridge_hub_canonical_base(bridge_config.daemon_url, context.temp_allocator)
	if !base_ok do return "", "unavailable", "Bridge is not enrolled"
	path := [?]string{"api", "v1", "agent-actions", "context"}
	relay := bridge_local_relay_agent_envelope(path[:], "agent.context.get", "{}", rec, 5000)
	defer delete(relay.body)
	if !relay.ok || relay.status != 200 do return "", "unavailable", "agent context is unavailable"
	ctx := bridge_local_extract_json_object(relay.body, "data", context.temp_allocator)
	if ui_origin := bridge_local_extract_json_string(ctx, "ui_origin", "", context.temp_allocator); ui_origin != "" {
		return ui_origin, "", ""
	}
	return base, "", ""
}

stream_share_link :: proc(origin, session_id: string, allocator := context.temp_allocator) -> string {
	return strings.concatenate({strings.trim_right(origin, "/"), "/#/streams/", session_id}, allocator)
}

// The browser session sharing target for owner: an existing live share of the
// same tab (whichever agent started it), or a new adopted session once it is
// attached. code is "unavailable" (Hub disconnected, no free slot) or
// "source_error" (the tab could not be attached) on failure.
stream_share_session :: proc(owner, instance: string, run_count: int, target: string,
	start: Browser_Session_Start = browser_session_start_worker, timeout := STREAM_SHARE_OPEN_TIMEOUT) -> (session_id, code: string) {
	sync.mutex_lock(&browser_mu)
	existing := browser_share_find_locked(owner, target)
	opened := existing != nil && existing.opened
	if existing != nil do session_id = strings.clone(existing.id, context.temp_allocator)
	sync.mutex_unlock(&browser_mu)
	if existing == nil {
		random: [16]byte
		if !os_random.fill(random[:]) do return "", "unavailable"
		session_id = string(hex.encode(random[:], context.temp_allocator))
		if browser_share_open(session_id, owner, instance, run_count, target, start) == nil do return "", "unavailable"
	}
	if opened do return session_id, ""
	// Sessions are only freed by the hub loop, after their end is sent, so
	// look the session up by ID on every check rather than holding a pointer.
	started := time.tick_now()
	for time.tick_since(started) < timeout {
		sync.mutex_lock(&browser_mu)
		s := browser_find_locked(session_id)
		gone, opened_now := s == nil || s.ended, s != nil && s.opened
		sync.mutex_unlock(&browser_mu)
		if gone do return "", "source_error"
		if opened_now do return session_id, ""
		time.sleep(10 * time.Millisecond)
	}
	// Still attaching: give up on it so it cannot appear without a link.
	sync.mutex_lock(&browser_mu)
	if s := browser_find_locked(session_id); s != nil && s.adopted && !s.opened do browser_share_end_locked(s, "source_error")
	sync.mutex_unlock(&browser_mu)
	return "", "source_error"
}

// Ends the share session_id if instance (in its sharing run) started it.
stream_share_stop :: proc(session_id, instance: string, run_count: int) -> bool {
	sync.mutex_lock(&browser_mu)
	defer sync.mutex_unlock(&browser_mu)
	s := browser_find_locked(session_id)
	if s == nil || !s.adopted || s.ended || s.end_reason != "" || s.instance != instance || s.run_count != run_count do return false
	browser_share_end_locked(s, "closed")
	return true
}

// Called from the hub loop: ends shares and agent-opened sessions
// (`ham-ctl browser open`) whose agent instance stopped. The
// liveness check runs outside browser_mu, which instance lookups must not nest.
//
// REQ-HP-9: nothing is judged before the first hosted pass completed (gate_open, hosted_process.odin).
// Until then a surviving agent is not live here yet: only the hosted agent pass gives an adopted child
// its runtime state back (agent_hosted_restore), while the ledger take-back (browser_session_ledger.odin)
// can restore that agent's session first. Ending it then would close a tab whose agent survived. No new
// session can need the sweep while the gate is closed: agent starts are held and a share or open needs a
// live instance. Restored sessions of agents that did not survive end on the first turn after the pass.
stream_share_sweep :: proc(instance_live := stream_instance_live, gate_open := hosted_gate_open) {
	if !gate_open() do return
	Candidate :: struct {id, instance: string, run_count: int}
	candidates: [contracts.BROWSER_MAX_SESSIONS_PER_BRIDGE]Candidate
	count := 0
	sync.mutex_lock(&browser_mu)
	for s in browser_sessions {
		if s == nil || !s.adopted && !s.agent_opened || s.ended || s.end_reason != "" do continue
		candidates[count] = {strings.clone(s.id, context.temp_allocator), strings.clone(s.instance, context.temp_allocator), s.run_count}
		count += 1
	}
	sync.mutex_unlock(&browser_mu)
	for c in candidates[:count] {
		if instance_live(c.instance, c.run_count) do continue
		sync.mutex_lock(&browser_mu)
		if s := browser_find_locked(c.id); s != nil && (s.adopted || s.agent_opened) do browser_share_end_locked(s, "instance_ended")
		sync.mutex_unlock(&browser_mu)
	}
}
