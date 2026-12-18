#+build !windows
package main

import "core:strings"
import "core:sync"
import "core:testing"
import local_socket "odin_test:lib/local_socket"
import sandboxchan "odin_test:lib/sandboxchan"

// Every agent.* verb the bridge routes is refused on a sandbox channel unless it
// is in SANDBOX_CHANNEL_METHODS: enumerating the route table's source means a verb
// added later is refused until someone deliberately allows it.
@(test)
test_sandbox_channel_refuses_every_unlisted_route :: proc(t: ^testing.T) {
	source := #load("agent_api.odin", string)
	seen := 0
	refused := 0
	rest := source
	for {
		i := strings.index(rest, `"agent.`)
		if i < 0 do break
		rest = rest[i + 1:]
		j := strings.index_byte(rest, '"')
		if j < 0 do break
		method := rest[:j]
		rest = rest[j:]
		if strings.contains(method, " ") || strings.has_suffix(method, ".") do continue
		seen += 1
		conn := Caller_Conn{transport = .Channel, channel_instance = "inst_x", channel_token_hash = "h"}
		_, was_refused, _ := bridge_sandbox_channel_admit(&conn, method, "{}")
		if !sandbox_channel_method_allowed(method) {
			testing.expectf(t, was_refused, "%s must be refused on a sandbox channel", method)
			refused += 1
		}
	}
	testing.expectf(t, seen > 100, "enumerated the route table (%d verbs)", seen)
	testing.expectf(t, refused > 80, "most verbs are refused (%d)", refused)
	for m in ([]string{"agent.shell.start", "agent.browser.open", "agent.secure_form.run", "agent.agents.create", "agent.task_chain.create", "agent.artifact.create", "agent.memory.show", "agent.lease.transfer", "supervisor.gate", "desktop.browser", "wrapper.notifications.subscribe"}) {
		conn := Caller_Conn{transport = .Channel}
		_, r, _ := bridge_sandbox_channel_admit(&conn, m, "{}")
		testing.expectf(t, r, "%s refused", m)
	}
}

@(test)
test_sandbox_channel_review_on_behalf_of_user_refused :: proc(t: ^testing.T) {
	conn := Caller_Conn{transport = .Channel}
	_, r, _ := bridge_sandbox_channel_admit(&conn, "agent.review.post", `{"task_id":"t","verdict":"approve","on_behalf_of":"user"}`)
	testing.expect(t, r, "on-behalf-of-user refused")
	_, ok_r, _ := bridge_sandbox_channel_admit(&conn, "agent.review.post", `{"task_id":"t","verdict":"approve"}`)
	testing.expect(t, !ok_r, "an own review is allowed")
}

// The channel is the identity: the record is the one current for the launch the
// channel was opened for, whatever token the request carries; a rotated (superseded)
// launch no longer resolves.
@(test)
test_sandbox_channel_identity_is_the_channel :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex)
	defer sync.mutex_unlock(&bridge_test_config_mutex)
	hash := caller_test_record("inst_sbx_chan", "hlat_sbx_chan")
	other := caller_test_record("inst_sbx_other", "hlat_sbx_other")
	defer caller_test_forget("inst_sbx_chan", hash)
	defer caller_test_forget("inst_sbx_other", other)
	conn := Caller_Conn{transport = .Channel, channel_instance = "inst_sbx_chan", channel_token_hash = hash}
	rec, method, ok := caller_identity_authenticate(&conn, "hlat_sbx_other")
	testing.expect(t, ok && method == .Channel && rec.agent_instance_id == "inst_sbx_chan", "identity comes from the channel, not the request token")
	caller_test_invalidate(hash)
	_, _, still := caller_identity_authenticate(&conn, "")
	testing.expect(t, !still, "a superseded launch's channel no longer resolves")
}

// Recall/search are confined to the channel's own project (or chain): a caller
// cannot pick another scope, and memories/topics are refused.
@(test)
test_sandbox_channel_recall_is_scoped :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex)
	defer sync.mutex_unlock(&bridge_test_config_mutex)
	hash := caller_test_record("inst_sbx_scope", "hlat_sbx_scope")
	defer caller_test_forget("inst_sbx_scope", hash)
	box, ok := bridge_sandbox_channel_open("inst_sbx_scope", hash, "chain_s", "proj_s")
	if !testing.expect(t, ok, "open channel") do return
	defer { bridge_sandbox_channel_close("inst_sbx_scope"); local_socket.close(box) }
	conn := Caller_Conn{transport = .Channel, channel_instance = "inst_sbx_scope", channel_token_hash = hash}
	out, r, _ := bridge_sandbox_channel_admit(&conn, "agent.recall", `{"query":"how do we build"}`)
	testing.expectf(t, !r && strings.contains(out, `"project_ids":"proj_s"`) && strings.contains(out, `"scopes":"task-chain,task,comment,message"`), "scoped to own project: %s", out)
	_, r2, _ := bridge_sandbox_channel_admit(&conn, "agent.search", `{"query":"x","chain_ids":"chain_other"}`)
	testing.expect(t, r2, "choosing another chain is refused")
	_, r3, _ := bridge_sandbox_channel_admit(&conn, "agent.recall", `{"query":"x","scopes":"memory"}`)
	testing.expect(t, r3, "memories are refused")
	_, r4, _ := bridge_sandbox_channel_admit(&conn, "agent.search", `{"query":"x","scopes":"task,comment"}`)
	testing.expect(t, !r4, "allowed scopes pass")
}

// End to end over a real socketpair: frames from the box side are answered on
// their own stream ids; a refused verb gets capability_refused; re-opening the
// channel for a new launch closes the old box end.
@(test)
test_sandbox_channel_end_to_end_and_supersede :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex)
	defer sync.mutex_unlock(&bridge_test_config_mutex)
	hash := caller_test_record("inst_sbx_e2e", "hlat_sbx_e2e")
	defer caller_test_forget("inst_sbx_e2e", hash)
	box, ok := bridge_sandbox_channel_open("inst_sbx_e2e", hash, "chain_e", "proj_e")
	if !testing.expect(t, ok, "open channel") do return
	w := sandboxchan.Writer{sock = box}
	testing.expect(t, sandboxchan.write_frame(&w, 41, `{"v":1,"id":"a","method":"agent.shell.start","params":{"cmd":"id"}}`), "send a")
	testing.expect(t, sandboxchan.write_frame(&w, 42, `{"v":1,"id":"b","method":"agent.browser.open","params":{}}`), "send b")
	got := map[u32]string{}
	defer delete(got)
	for _ in 0 ..< 2 {
		id, payload, rok := sandboxchan.read_frame(box, context.temp_allocator)
		if !testing.expect(t, rok, "reply frame") do return
		got[id] = payload
	}
	testing.expect(t, strings.contains(got[41], `"id":"a"`) && strings.contains(got[41], "capability_refused"), "stream 41 answered with its own refusal")
	testing.expect(t, strings.contains(got[42], `"id":"b"`) && strings.contains(got[42], "capability_refused"), "stream 42 answered with its own refusal")
	// A new launch's channel supersedes the old one: the old box end sees EOF.
	box2, ok2 := bridge_sandbox_channel_open("inst_sbx_e2e", hash, "chain_e", "proj_e")
	testing.expect(t, ok2, "re-open")
	_, _, alive := sandboxchan.read_frame(box, context.temp_allocator)
	testing.expect(t, !alive, "the superseded channel is closed")
	local_socket.close(box)
	bridge_sandbox_channel_close("inst_sbx_e2e")
	local_socket.close(box2)
}
