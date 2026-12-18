#+build !windows
package main

import "base:runtime"
import "core:crypto/hash"
import "core:encoding/json"
import "core:fmt"
import "core:net"
import "core:strings"
import "core:sync"
import "core:time"
import sandboxchan "odin_test:lib/sandboxchan"
import topicvault "odin_test:lib/topicvault"
import vault "odin_test:lib/vault"
import httpc "odin_test:lib/httpc"

// boundary_access approvals (docs/specs/sandboxed-agents.md §5.12; M2.2). A
// refusal a user may lift (an egress host off the allowlist, a declared host
// service, the shared browser) becomes a question instead:
//   1. a remembered decision (hub; chain- then project-scoped) answers at once;
//   2. else a `boundary_access` blocker (permission relay) shows the user a card
//      and the stream waits up to SANDBOX_ACCESS_ASK_TIMEOUT_MS; no answer = deny.
// The hub never sees the target: it gets a keyed tag (target_key) and vault text.
// Every open stream granted this way is registered, so a revocation resets it.

SANDBOX_ACCESS_BLOCKER_KIND :: "boundary_access"
SANDBOX_ACCESS_ASKS_PER_MIN :: 10 // cards per box per minute; more are refused
SANDBOX_ACCESS_ASKS_PENDING_MAX :: 3

sandbox_access_ask_timeout_ms := 120_000

// ---- seams (tests) -------------------------------------------------------------

// The keyed tag and sealed copy of a target; ok=false when the vault is locked.
sandbox_access_tagger: proc(resource, target, project_id: string) -> (key, sealed: string, ok: bool) = sandbox_access_tag_default
// The hub's remembered decision ("allow" | "deny" | ""); ok=false on failure.
sandbox_access_lookup: proc(instance_id, resource, target_key: string) -> (decision: string, ok: bool) = sandbox_access_lookup_hub

sandbox_access_tag_default :: proc(resource, target, project_id: string) -> (key, sealed: string, ok: bool) {
	status, kr := bridge_vault_status_and_key()
	defer vault.keyring_wipe(&kr)
	if status != .Unlocked do return "", "", false
	digest := hash.hash_string(.SHA256, strings.join({"sandbox-access", resource, target}, "\x00", context.temp_allocator), context.temp_allocator)
	key, ok = topicvault.key_tag(string(vault.hex_encode_lower(digest, context.temp_allocator)), project_id, resource, &kr)
	if !ok do return "", "", false
	sealed, ok = bridge_encrypt_vault_text(target, &kr, context.temp_allocator)
	return key, sealed, ok
}

sandbox_access_lookup_hub :: proc(instance_id, resource, target_key: string) -> (decision: string, ok: bool) {
	credential := bridge_credential_snapshot()
	defer delete(credential)
	if strings.trim_space(bridge_config.daemon_url) == "" || strings.trim_space(credential) == "" do return "", false
	body, _ := json.marshal(struct{agent_instance_id, resource, target_key: string}{instance_id, resource, target_key}, allocator = context.temp_allocator)
	headers := [?]httpc.Header{httpc.bearer(credential)}
	resp, err := bridge_http_request_retry(httpc.Request{
		method = .POST, url = bridge_hub_url(), path = {"api", "v1", "bridge", "sandbox-access", "lookup"},
		headers = headers[:], body = httpc.raw_body(httpc.CONTENT_TYPE_JSON, body), timeout_ms = 10_000,
	})
	defer httpc.response_destroy(&resp)
	if err != .None || resp.status != 200 do return "", false
	Reply :: struct { data: struct { decision: string } }
	r: Reply
	if json.unmarshal(resp.body, &r, allocator = context.temp_allocator) != nil do return "", false
	switch r.data.decision {
	case "allow", "deny", "": return r.data.decision, true
	}
	return "", false
}

// ---- the decision -------------------------------------------------------------

// bridge_sandbox_access_check decides one request. allowed=true admits it; key
// is the target's tag (register the stream under it so a revoke can reset it).
bridge_sandbox_access_check :: proc(ch: ^Sandbox_Channel, resource, target: string) -> (allowed: bool, key: string) {
	key_text, sealed, tagged := sandbox_access_tagger(resource, target, ch.project_id)
	if !tagged {
		sandbox_access_event(ch, "deny", resource, target, "the vault is locked, so the user cannot be asked")
		return false, ""
	}
	if remembered, looked := sandbox_access_lookup(ch.instance_id, resource, key_text); looked && remembered != "" {
		sandbox_access_event(ch, remembered, resource, target, "remembered decision")
		return remembered == "allow", strings.clone(key_text, context.temp_allocator)
	}
	if !sandbox_access_ask_admit(ch) {
		sandbox_access_event(ch, "deny", resource, target, "too many access requests from this sandbox; not asked")
		return false, ""
	}
	defer sandbox_access_ask_done(ch)
	request_id := fmt.tprintf("bxa_%s_%d", ch.instance_id, time.tick_now()._nsec)
	input, _ := json.marshal(struct{resource, target_sealed, target_key, chain_id, project_id: string}{resource, sealed, key_text, ch.chain_id, ch.project_id}, allocator = context.temp_allocator)
	now := bridge_sandbox_now_ms()
	bridge_blockers_mark_lease_free(ch.instance_id) // reaches the user with no viewer
	registered := bridge_permission_register(Bridge_Permission_Pending{
		request_id = strings.clone(request_id), agent_instance_id = strings.clone(ch.instance_id),
		tool = strings.clone(resource), kind = strings.clone(SANDBOX_ACCESS_BLOCKER_KIND),
		summary = strings.clone(sandbox_access_summary(resource)), input = strings.clone(string(input)),
		created_unix_ms = now, deadline_unix_ms = now + i64(sandbox_access_ask_timeout_ms),
		explicit_decision_only = true,
	})
	if !registered {
		sandbox_access_event(ch, "deny", resource, target, "the request could not be raised")
		return false, ""
	}
	sandbox_access_event(ch, "asked", resource, target, "")
	decision, _, timed_out := bridge_permission_wait_ex(ch.instance_id, request_id, sandbox_access_ask_timeout_ms, "deny", sandbox_access_channel_gone)
	switch {
	case timed_out:           sandbox_access_event(ch, "timeout", resource, target, "no answer; refused")
	case decision == "allow": sandbox_access_event(ch, "allow", resource, target, "user approved")
	case:                     sandbox_access_event(ch, "deny", resource, target, "user refused")
	}
	return decision == "allow" && !timed_out, strings.clone(key_text, context.temp_allocator)
}

// The target never appears in the summary (the hub keeps it blind); the card
// shows the decrypted target_sealed.
sandbox_access_summary :: proc(resource: string) -> string {
	switch resource {
	case "host":    return "A sandboxed agent asks to reach a host outside its egress allowlist"
	case "service": return "A sandboxed agent asks to reach a host service you declared"
	case "browser": return "A sandboxed agent asks to use the shared browser"
	}
	return "A sandboxed agent asks for access"
}

// A waiter whose channel died (box stopped) leaves at once.
@(private = "file")
sandbox_access_channel_gone :: proc(instance_id: string) -> bool {
	return !bridge_sandbox_channel_live(instance_id)
}

@(private = "file")
sandbox_access_ask_admit :: proc(ch: ^Sandbox_Channel) -> bool {
	b := ch.boundary
	if b == nil do return true
	now := bridge_sandbox_now_ms()
	sync.mutex_lock(&b.mutex)
	defer sync.mutex_unlock(&b.mutex)
	if now - b.ask_window_start >= 60_000 {
		b.ask_window_start = now
		b.ask_window_count = 0
	}
	if b.ask_window_count >= SANDBOX_ACCESS_ASKS_PER_MIN || b.asks_pending >= SANDBOX_ACCESS_ASKS_PENDING_MAX do return false
	b.ask_window_count += 1
	b.asks_pending += 1
	return true
}

@(private = "file")
sandbox_access_ask_done :: proc(ch: ^Sandbox_Channel) {
	b := ch.boundary
	if b == nil do return
	sync.mutex_lock(&b.mutex)
	defer sync.mutex_unlock(&b.mutex)
	b.asks_pending = max(b.asks_pending - 1, 0)
}

// Every decision is audited; asks are already bounded per box, so these skip the
// refusal rate gate.
sandbox_access_event :: proc(ch: ^Sandbox_Channel, decision, resource, target, note: string) {
	detail, _ := json.marshal(struct{type, resource, target, note: string}{"boundary_access", resource, target, note}, allocator = context.temp_allocator)
	bridge_sandbox_event_emit("boundary_access", ch.instance_id, ch.chain_id, ch.project_id, decision, string(detail))
}

// ---- grants: open streams admitted by an approval ---------------------------------

@(private = "file")
Sandbox_Access_Grant :: struct {
	instance_id, resource, key: string, // heap
	st: ^sandboxchan.Tunnel_Stream,
}

@(private = "file")
sandbox_grants_mutex: sync.Mutex
@(private = "file")
sandbox_grants: [dynamic]Sandbox_Access_Grant

// bridge_sandbox_access_grant_open registers an approved, open stream; call
// _close when the splice ends.
bridge_sandbox_access_grant_open :: proc(instance_id, resource, key: string, st: ^sandboxchan.Tunnel_Stream) {
	if key == "" do return
	heap := runtime.heap_allocator()
	sync.mutex_lock(&sandbox_grants_mutex)
	defer sync.mutex_unlock(&sandbox_grants_mutex)
	if sandbox_grants == nil do sandbox_grants = make([dynamic]Sandbox_Access_Grant, heap)
	append(&sandbox_grants, Sandbox_Access_Grant{strings.clone(instance_id, heap), strings.clone(resource, heap), strings.clone(key, heap), st})
}

bridge_sandbox_access_grant_close :: proc(st: ^sandboxchan.Tunnel_Stream) {
	heap := runtime.heap_allocator()
	sync.mutex_lock(&sandbox_grants_mutex)
	defer sync.mutex_unlock(&sandbox_grants_mutex)
	for i := len(sandbox_grants) - 1; i >= 0; i -= 1 {
		g := sandbox_grants[i]
		if g.st != st do continue
		delete(g.instance_id, heap); delete(g.resource, heap); delete(g.key, heap)
		unordered_remove(&sandbox_grants, i)
	}
}

// bridge_sandbox_access_revoke resets every open stream granted for (resource,
// key): the user revoked the decision. Returns how many were reset.
bridge_sandbox_access_revoke :: proc(resource, key: string) -> int {
	if key == "" do return 0
	n := 0
	sync.mutex_lock(&sandbox_grants_mutex)
	defer sync.mutex_unlock(&sandbox_grants_mutex)
	for g in sandbox_grants {
		if g.key != key || (resource != "" && g.resource != resource) do continue
		sandboxchan.stream_reset(g.st)
		chain, project := bridge_sandbox_launch_scope(g.instance_id)
		detail, _ := json.marshal(struct{type, resource, note: string}{"boundary_access", g.resource, "decision revoked; open stream reset"}, allocator = context.temp_allocator)
		bridge_sandbox_event_emit("boundary_access", g.instance_id, chain, project, "revoked", string(detail))
		n += 1
	}
	return n
}

// bridge_sandbox_access_handle_revoked applies the hub's sandbox_access_revoked
// frame: {decision_id, resource, target_key, chain_id, project_id}.
bridge_sandbox_access_handle_revoked :: proc(text: string) -> bool {
	key := bridge_local_extract_json_string(text, "target_key", "", context.temp_allocator)
	resource := bridge_local_extract_json_string(text, "resource", "", context.temp_allocator)
	if len(key) != 64 || !vault.is_lower_hex(key) do return false
	_ = bridge_sandbox_access_revoke(resource, key)
	return true
}

// ---- browser and host services --------------------------------------------------

// Tests only: replaces the dial of a local service/browser address.
sandbox_access_local_dialer: proc(host: string, port: int) -> (net.TCP_Socket, bool) = sandbox_access_dial_default

sandbox_access_dial_default :: proc(host: string, port: int) -> (net.TCP_Socket, bool) {
	addr := net.parse_address(host)
	if addr == nil do return {}, false
	return sandbox_dial_timeout(addr, port, 10 * time.Second)
}

// bridge_sandbox_local_serve handles a browser or service stream: ask (or
// recall) the user's decision for this target, then splice to the host-local
// address. Nothing is dialled before approval; the stream is registered so a
// revocation resets it.
bridge_sandbox_local_serve :: proc(ch: ^Sandbox_Channel, st: ^sandboxchan.Tunnel_Stream, resource, target, host: string, port: int) {
	if port <= 0 {
		sandboxchan.stream_reset(st)
		sandbox_access_event(ch, "deny", resource, target, "not available on this bridge")
		return
	}
	approved, key := bridge_sandbox_access_check(ch, resource, target)
	if !approved {
		sandboxchan.stream_reset(st)
		return
	}
	upstream, dialled := sandbox_access_local_dialer(host, port)
	if !dialled {
		sandboxchan.stream_reset(st)
		sandbox_access_event(ch, "deny", resource, target, "approved, but the local address did not answer")
		return
	}
	bridge_sandbox_access_grant_open(ch.instance_id, resource, key, st)
	defer bridge_sandbox_access_grant_close(st)
	_ = sandbox_splice(st, upstream)
}
