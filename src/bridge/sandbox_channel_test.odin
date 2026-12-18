#+build !windows
package main

import "base:runtime"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"
import local_socket "odin_test:lib/local_socket"
import sandboxchan "odin_test:lib/sandboxchan"

// The allowlist is pinned: changing it is a deliberate, reviewed edit of this
// golden list (and of spec §5.3). Every allowlisted name must be a real route.
SANDBOX_CHANNEL_METHODS_GOLDEN :: []string{
	"agent.start_success", "agent.activity.report", "agent.extension.event", "agent.extension.status",
	"agent.lease.next", "agent.lease.claim", "agent.lease.heartbeat", "agent.lease.submit",
	"agent.lease.handoff", "agent.lease.block", "agent.lease.switch", "agent.lease.withdraw",
	"agent.task.show", "agent.task.fetch", "agent.task.comment", "agent.task.comments", "agent.task.readiness",
	"agent.review.post", "agent.chat.send", "agent.chat.read", "agent.chat.prepare_reply",
	"agent.events.next", "agent.events.ack", "agent.context.get",
	"agent.vault.status", "agent.vault.seal", "agent.vault.open", "agent.vault.call",
	"agent.recall", "agent.search",
}

@(test)
test_sandbox_channel_allowlist_is_pinned_and_real :: proc(t: ^testing.T) {
	allow := SANDBOX_CHANNEL_METHODS
	testing.expect_value(t, len(allow), len(SANDBOX_CHANNEL_METHODS_GOLDEN))
	for m, i in SANDBOX_CHANNEL_METHODS_GOLDEN {
		if i < len(allow) do testing.expectf(t, allow[i] == m, "allowlist entry %d changed: %s", i, allow[i])
		testing.expectf(t, bridge_agent_method_allowed(m) || m == "agent.recall", "%s is a real agent route", m)
	}
	// Everything the bridge routes outside the allowlist is refused, including the
	// stream/browser/secure-form families and the non-agent prefixes.
	sources := []string{#load("agent_api.odin", string), #load("browser_agent.odin", string), #load("secure_form.odin", string), #load("stream.odin", string)}
	refused := 0
	for source in sources {
		rest := source
		for {
			i := strings.index(rest, `"agent.`)
			if i < 0 do break
			rest = rest[i + 1:]
			j := strings.index_byte(rest, '"')
			if j < 0 do break
			method := rest[:j]
			rest = rest[j:]
			if strings.contains(method, " ") || strings.has_suffix(method, ".") || sandbox_channel_method_allowed(method) do continue
			conn := Caller_Conn{transport = .Channel}
			_, r, _ := bridge_sandbox_channel_admit(&conn, method, "{}")
			testing.expectf(t, r, "%s must be refused on a sandbox channel", method)
			refused += 1
		}
	}
	testing.expectf(t, refused > 100, "refused verbs enumerated (%d)", refused)
	for m in ([]string{"supervisor.gate", "desktop.browser", "wrapper.notifications.subscribe", "agent.shell.start"}) {
		conn := Caller_Conn{transport = .Channel}
		_, r, _ := bridge_sandbox_channel_admit(&conn, m, "{}")
		testing.expectf(t, r, "%s refused", m)
	}
}

// A box never chooses where the bridge runs git: host-path params are stripped
// from every lease verb, and the lease VCS enrichment runs no git for a channel
// caller (review finding: box-controlled repo => host code execution).
@(test)
test_sandbox_channel_lease_host_paths_stripped_and_no_host_git :: proc(t: ^testing.T) {
	conn := Caller_Conn{transport = .Channel}
	out, r, _ := bridge_sandbox_channel_admit(&conn, "agent.lease.submit", `{"summary":"s","cwd":"/var/box/clone","workdir":"/out","placement_workdir":"/x","vcs":{"head":"h"},"vcs_base":"b"}`)
	testing.expect(t, !r, "submit itself is allowed")
	for key in ([]string{"cwd", "workdir", "placement_workdir", `"vcs"`, "vcs_base"}) do testing.expectf(t, !strings.contains(out, key), "%s stripped: %s", key, out)
	testing.expect(t, strings.contains(out, `"summary":"s"`), "other params kept")
	rec := Bridge_Local_Agent_Token_Record{agent_instance_id = "inst_no_git"}
	sandbox_channel_test_set_current(true)
	enriched := bridge_taskv2_enrich_lease_params("agent.lease.submit", `{"summary":"s","cwd":"/tmp"}`, rec)
	sandbox_channel_test_set_current(false)
	defer delete(enriched)
	testing.expect_value(t, enriched, `{"summary":"s","cwd":"/tmp"}`)
}

@(test)
test_sandbox_channel_review_on_behalf_of_user_refused :: proc(t: ^testing.T) {
	conn := Caller_Conn{transport = .Channel}
	_, r, _ := bridge_sandbox_channel_admit(&conn, "agent.review.post", `{"task_id":"t","verdict":"approve","on_behalf_of":"user"}`)
	testing.expect(t, r, "on-behalf-of-user refused")
	_, re, _ := bridge_sandbox_channel_admit(&conn, "agent.review.post", `{"task_id":"t","verdict":"approve","on_behalf_\u006ff":"user"}`)
	testing.expect(t, re, "a JSON-escaped on_behalf_of key is refused too")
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

// A late reply for a retired channel is dropped, never written to the fd (which
// the kernel may already have handed to another instance's channel).
@(test)
test_sandbox_channel_retired_channel_drops_late_replies :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex)
	defer sync.mutex_unlock(&bridge_test_config_mutex)
	hash := caller_test_record("inst_sbx_late", "hlat_sbx_late")
	defer caller_test_forget("inst_sbx_late", hash)
	box, ok := bridge_sandbox_channel_open("inst_sbx_late", hash, "c", "p")
	if !testing.expect(t, ok, "open") do return
	old := sandbox_channel_test_lookup("inst_sbx_late")
	sandbox_channel_test_hold(old) // an in-flight request
	box2, ok2 := bridge_sandbox_channel_open("inst_sbx_late", hash, "c", "p")
	testing.expect(t, ok2, "re-open (supersede)")
	testing.expect(t, !bridge_sandbox_channel_reply(old, 7, `{"v":1,"id":"late","ok":true}`), "the late reply is refused")
	ready, _ := local_socket.poll_readable(box2, 50)
	testing.expect(t, !ready, "nothing reaches the new channel")
	sandbox_channel_test_drop(old)
	local_socket.close(box)
	bridge_sandbox_channel_close("inst_sbx_late")
	local_socket.close(box2)
}

// Review round 2: keys the hub reads with a nested lookup are caught at any depth.
@(test)
test_sandbox_channel_nested_keys_refused_or_stripped :: proc(t: ^testing.T) {
	conn := Caller_Conn{transport = .Channel}
	for p in ([]string{
		`{"task_id":"t","verdict":"approve","x":{"on_behalf_of":"user"}}`,
		`{"task_id":"t","data":{"on_behalf_of":"user"}}`,
		`{"task_id":"t","params":{"deep":{"on_behalf_of":"user"}}}`,
		`{"task_id":"t","payload":[{"on_behalf_of":"user"}]}`,
	}) {
		_, r, _ := bridge_sandbox_channel_admit(&conn, "agent.review.post", p)
		testing.expectf(t, r, "nested on_behalf_of refused: %s", p)
	}
	out, r2, _ := bridge_sandbox_channel_admit(&conn, "agent.lease.submit", `{"summary":"s","x":{"vcs_base":"abc","vcs":{"head":"h"},"keep":1},"list":[{"cwd":"/x"}]}`)
	testing.expect(t, !r2, "submit allowed")
	for key in ([]string{"vcs_base", `"vcs"`, "cwd"}) do testing.expectf(t, !strings.contains(out, key), "nested %s stripped: %s", key, out)
	testing.expect(t, strings.contains(out, `"keep":1`) && strings.contains(out, `"summary":"s"`), "other nested params kept")
}

// An allowlisted verb is served as the channel's instance whatever token the
// request carries; a rotated launch key gets nothing.
@(test)
test_sandbox_channel_allowed_verb_served_as_channel_instance :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex)
	defer sync.mutex_unlock(&bridge_test_config_mutex)
	hash := caller_test_record("inst_sbx_served", "hlat_sbx_served")
	other := caller_test_record("inst_sbx_foreign", "hlat_sbx_foreign")
	defer caller_test_forget("inst_sbx_served", hash)
	defer caller_test_forget("inst_sbx_foreign", other)
	box, ok := bridge_sandbox_channel_open("inst_sbx_served", hash, "c", "p")
	if !testing.expect(t, ok, "open") do return
	defer { bridge_sandbox_channel_close("inst_sbx_served"); local_socket.close(box) }
	w := sandboxchan.Writer{sock = box}
	testing.expect(t, sandboxchan.write_frame(&w, 1, `{"v":1,"id":"s","token":"hlat_sbx_foreign","method":"agent.vault.status","params":{}}`), "send")
	_, reply, rok := sandboxchan.read_frame(box, context.temp_allocator)
	testing.expect(t, rok && !strings.contains(reply, "unauthenticated") && !strings.contains(reply, "capability_refused"), "served as the channel instance")
	caller_test_invalidate(hash)
	testing.expect(t, sandboxchan.write_frame(&w, 2, `{"v":1,"id":"s2","method":"agent.vault.status","params":{}}`), "send 2")
	_, reply2, _ := sandboxchan.read_frame(box, context.temp_allocator)
	testing.expectf(t, strings.contains(reply2, "unauthenticated"), "rotated launch key resolves nothing: %s", reply2)
}

@(private = "file")
slow_serve_hook :: proc() { time.sleep(300 * time.Millisecond) }

// More than SANDBOX_CHANNEL_MAX_IN_FLIGHT concurrent requests: the excess is
// answered busy at once; an oversized request frame closes the channel.
@(test)
test_sandbox_channel_in_flight_cap_and_oversized_frame :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex)
	defer sync.mutex_unlock(&bridge_test_config_mutex)
	hash := caller_test_record("inst_sbx_cap", "hlat_sbx_cap")
	defer caller_test_forget("inst_sbx_cap", hash)
	box, ok := bridge_sandbox_channel_open("inst_sbx_cap", hash, "c", "p")
	if !testing.expect(t, ok, "open") do return
	sandbox_channel_serve_hook = slow_serve_hook
	defer sandbox_channel_serve_hook = nil
	w := sandboxchan.Writer{sock = box}
	n := SANDBOX_CHANNEL_MAX_IN_FLIGHT + 4
	for i in 0 ..< n do sandboxchan.write_frame(&w, u32(i + 1), `{"v":1,"id":"c","method":"agent.vault.status","params":{}}`)
	busy := 0
	for _ in 0 ..< n {
		_, reply, rok := sandboxchan.read_frame(box, context.temp_allocator)
		if !rok do break
		if strings.contains(reply, `"busy"`) do busy += 1
	}
	testing.expectf(t, busy >= 4, "excess requests answered busy (%d)", busy)
	// A frame over the request cap ends the channel (EOF on the box end).
	header: [8]byte
	sandboxchan.put_u32(header[0:4], 2 * 1024 * 1024)
	sandboxchan.put_u32(header[4:8], 99)
	testing.expect(t, sandboxchan.send_all(box, header[:]), "send oversized header")
	_, _, alive := sandboxchan.read_frame(box, context.temp_allocator)
	testing.expect(t, !alive, "oversized frame closes the channel")
	local_socket.close(box)
	bridge_sandbox_channel_close("inst_sbx_cap")
}

@(private = "file")
Blocked_Writer :: struct { ch: ^Sandbox_Channel, done: sync.Sema }

@(private = "file")
blocked_writer_proc :: proc(b: ^Blocked_Writer) {
	big := strings.repeat("x", 8 * 1024 * 1024, runtime.heap_allocator())
	_ = bridge_sandbox_channel_reply(b.ch, 5, big)
	delete(big, runtime.heap_allocator())
	sync.sema_post(&b.done)
}

@(private = "file")
Open_Job :: struct { hash: string, box: local_socket.Socket, done: sync.Sema }

@(private = "file")
open_job_proc :: proc(j: ^Open_Job) {
	j.box, _ = bridge_sandbox_channel_open("inst_sbx_wedge", j.hash, "c", "p")
	sync.sema_post(&j.done)
}

// A box that stops reading must not wedge the registry: superseding a channel
// whose writer is blocked in send returns promptly.
@(test)
test_sandbox_channel_blocked_writer_does_not_wedge_registry :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex)
	defer sync.mutex_unlock(&bridge_test_config_mutex)
	hash := caller_test_record("inst_sbx_wedge", "hlat_sbx_wedge")
	defer caller_test_forget("inst_sbx_wedge", hash)
	box, ok := bridge_sandbox_channel_open("inst_sbx_wedge", hash, "c", "p")
	if !testing.expect(t, ok, "open") do return
	old := sandbox_channel_test_lookup("inst_sbx_wedge")
	sandbox_channel_test_hold(old)
	b := new(Blocked_Writer, runtime.heap_allocator())
	b.ch = old
	thread.run_with_poly_data(b, blocked_writer_proc) // never read by the box: blocks in send
	time.sleep(200 * time.Millisecond)
	j := new(Open_Job, runtime.heap_allocator())
	j.hash = hash
	thread.run_with_poly_data(j, open_job_proc)
	testing.expect(t, sync.sema_wait_with_timeout(&j.done, 3 * time.Second), "supersede returns while a writer is blocked")
	testing.expect(t, sync.sema_wait_with_timeout(&b.done, 3 * time.Second), "the blocked send fails after shutdown")
	sandbox_channel_test_drop(old)
	local_socket.close(box)
	bridge_sandbox_channel_close("inst_sbx_wedge")
	local_socket.close(j.box)
}

// M1.9 own-chain confinement, bridge side: on the task/lease/chat verbs a param
// (at any depth) naming another chain or instance, or any bridge, is refused
// before routing; the own chain and instance pass. The hub checks the task and
// chat targets themselves (its own launch-mode record), tested hub-side.
@(test)
test_sandbox_channel_refuses_foreign_chain_instance_bridge :: proc(t: ^testing.T) {
	sync.mutex_lock(&bridge_test_config_mutex)
	defer sync.mutex_unlock(&bridge_test_config_mutex)
	hash := caller_test_record("inst_sbx_conf", "hlat_sbx_conf")
	defer caller_test_forget("inst_sbx_conf", hash)
	box, ok := bridge_sandbox_channel_open("inst_sbx_conf", hash, "chain_own", "proj_own")
	if !testing.expect(t, ok, "open channel") do return
	defer { bridge_sandbox_channel_close("inst_sbx_conf"); local_socket.close(box) }
	conn := Caller_Conn{transport = .Channel, channel_instance = "inst_sbx_conf", channel_token_hash = hash}
	refused := []struct{ method, params: string }{
		{"agent.task.show", `{"task_id":"t","chain_id":"chain_other"}`},
		{"agent.task.comments", `{"task_id":"t","filter":{"chain_ids":"chain_own,chain_other"}}`},
		{"agent.lease.claim", `{"task_id":"t","instance_id":"inst_someone_else"}`},
		{"agent.lease.switch", `{"task_id":"t","x":[{"holder_instance_id":"inst_x"}]}`},
		{"agent.chat.send", `{"to":"user","body":"b","bridge_id":"brg_other"}`},
		{"agent.task.fetch", `{"task_id":"t","ref":"#1","chain_id":7}`},
	}
	for c in refused {
		_, r, why := bridge_sandbox_channel_admit(&conn, c.method, c.params)
		testing.expectf(t, r && why != "", "%s %s refused (%s)", c.method, c.params, why)
	}
	allowed := []struct{ method, params: string }{
		{"agent.task.show", `{"task_id":"t","chain_id":"chain_own"}`},
		{"agent.lease.claim", `{"task_id":"t","instance_id":"inst_sbx_conf"}`},
		{"agent.chat.send", `{"to":"user","body":"b"}`},
		{"agent.task.comment", `{"task_id":"t","body":"b"}`},
	}
	for c in allowed {
		_, r, why := bridge_sandbox_channel_admit(&conn, c.method, c.params)
		testing.expectf(t, !r, "%s %s allowed (%s)", c.method, c.params, why)
	}
	// Verbs outside the confined set are not judged on these keys here.
	_, r_other, _ := bridge_sandbox_channel_admit(&conn, "agent.events.next", `{"chain_id":"chain_other"}`)
	testing.expect(t, !r_other, "events.next is not a confined verb")
}
