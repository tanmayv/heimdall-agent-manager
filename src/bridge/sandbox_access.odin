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
// The hub's remembered decision for (instance, resource, key); ok=false on failure.
sandbox_access_lookup: proc(instance_id, resource, target_key: string) -> (rec: Sandbox_Access_Remembered, ok: bool) = sandbox_access_lookup_hub
// The grant MAC (vault-keyed); ok=false when the vault is locked.
sandbox_access_minter: proc(project_id, chain_id, resource, target_key, decision, scope: string) -> (mac: string, ok: bool) = sandbox_access_mint_default
// Asks the hub to remember a decision the bridge verified; false on failure.
sandbox_access_rememberer: proc(instance_id, resource, target_key, target_sealed, scope, decision, grant_mac: string) -> bool = sandbox_access_remember_hub

// A remembered decision as the hub returns it. The hub cannot mint an allow:
// grant_mac is keyed from the account vault on the bridge that verified the
// user's sealed decision, and every bridge recomputes it before trusting it.
Sandbox_Access_Remembered :: struct {
	decision, scope, decision_id, chain_id, project_id, grant_mac: string,
}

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

sandbox_access_mint_default :: proc(project_id, chain_id, resource, target_key, decision, scope: string) -> (mac: string, ok: bool) {
	status, kr := bridge_vault_status_and_key()
	defer vault.keyring_wipe(&kr)
	if status != .Unlocked do return "", false
	msg := strings.join({"sandbox-grant/v1", resource, target_key, decision, scope, chain_id}, "\x00", context.temp_allocator)
	digest := hash.hash_string(.SHA256, msg, context.temp_allocator)
	return topicvault.key_tag(string(vault.hex_encode_lower(digest, context.temp_allocator)), project_id, "sandbox-grant", &kr)
}

@(private = "file")
sandbox_access_hub_post :: proc(path: []string, body: []byte) -> (resp: httpc.Response, ok: bool) {
	credential := bridge_credential_snapshot()
	defer delete(credential)
	if strings.trim_space(bridge_config.daemon_url) == "" || strings.trim_space(credential) == "" do return {}, false
	headers := [?]httpc.Header{httpc.bearer(credential)}
	r, err := bridge_http_request_retry(httpc.Request{
		method = .POST, url = bridge_hub_url(), path = path,
		headers = headers[:], body = httpc.raw_body(httpc.CONTENT_TYPE_JSON, body), timeout_ms = 10_000,
	})
	if err != .None || r.status != 200 {
		httpc.response_destroy(&r)
		return {}, false
	}
	return r, true
}

sandbox_access_lookup_hub :: proc(instance_id, resource, target_key: string) -> (rec: Sandbox_Access_Remembered, ok: bool) {
	body, _ := json.marshal(struct{agent_instance_id, resource, target_key: string}{instance_id, resource, target_key}, allocator = context.temp_allocator)
	resp, posted := sandbox_access_hub_post({"api", "v1", "bridge", "sandbox-access", "lookup"}, body)
	if !posted do return {}, false
	defer httpc.response_destroy(&resp)
	Reply :: struct { data: Sandbox_Access_Remembered }
	r: Reply
	if json.unmarshal(resp.body, &r, allocator = context.temp_allocator) != nil do return {}, false
	switch r.data.decision {
	case "allow", "deny", "": return r.data, true
	}
	return {}, false
}

sandbox_access_remember_hub :: proc(instance_id, resource, target_key, target_sealed, scope, decision, grant_mac: string) -> bool {
	body, _ := json.marshal(struct{agent_instance_id, resource, target_key, target_sealed, scope, decision, grant_mac: string}{instance_id, resource, target_key, target_sealed, scope, decision, grant_mac}, allocator = context.temp_allocator)
	resp, posted := sandbox_access_hub_post({"api", "v1", "bridge", "sandbox-access", "remember"}, body)
	if posted do httpc.response_destroy(&resp)
	return posted
}

// sandbox_access_remembered_valid: a remembered ALLOW is trusted only when it is
// for this channel's project (and chain, for chain scope), browser access is not
// project-wide, and the grant MAC recomputes. Denies need no proof (fail safe).
sandbox_access_remembered_valid :: proc(ch: ^Sandbox_Channel, resource, key: string, rec: Sandbox_Access_Remembered) -> bool {
	if rec.decision != "allow" do return true
	// A revocation this bridge has seen wins over a hub that still serves the row.
	if sandbox_access_key_revoked(resource, key) do return false
	if rec.project_id == "" || rec.project_id != ch.project_id do return false
	switch rec.scope {
	case "chain":   if rec.chain_id == "" || rec.chain_id != ch.chain_id do return false
	case "project": if rec.chain_id != "" || resource == "browser" do return false
	case:           return false
	}
	mac, minted := sandbox_access_minter(rec.project_id, rec.chain_id, resource, key, rec.decision, rec.scope)
	if !minted || len(mac) != len(rec.grant_mac) do return false
	diff: u8 = 0
	for i in 0..<len(mac) do diff |= mac[i] ~ rec.grant_mac[i]
	return diff == 0
}

// ---- the decision -------------------------------------------------------------

// Why a request was not admitted (None = it was). The caller of a request/reply
// verb turns it into the message the box sees; streams are simply reset.
Sandbox_Access_Refusal :: enum u8 {
	None,
	No_Boundary,     // the launch carries no boundary
	Vault_Locked,    // the user cannot be asked
	Remembered_Deny, // a remembered decision of the user
	Too_Many,        // the question limits of this box
	Not_Raised,      // the card could not be raised
	Timeout,         // no answer
	Mismatch,        // an allow that did not name this request
	User_Deny,       // the user's answer
	Cancelled,       // the box stopped before an answer
}

// bridge_sandbox_access_check decides one request. allowed=true admits it; key
// is the target's tag (register the stream under it so a revoke can reset it).
bridge_sandbox_access_check :: proc(ch: ^Sandbox_Channel, resource, target: string) -> (allowed: bool, key: string) {
	allowed, key, _ = bridge_sandbox_access_check_ex(ch, resource, target)
	return
}

// bridge_sandbox_access_check_ex is the same decision with the refusal reason.
bridge_sandbox_access_check_ex :: proc(ch: ^Sandbox_Channel, resource, target: string) -> (allowed: bool, key: string, why: Sandbox_Access_Refusal) {
	if ch.boundary == nil {
		sandbox_access_event(ch, "deny", resource, target, "no sandbox boundary for this channel", gated = true)
		return false, "", .No_Boundary
	}
	key_text, sealed, tagged := sandbox_access_tagger(resource, target, ch.project_id)
	if !tagged {
		sandbox_access_event(ch, "deny", resource, target, "the vault is locked, so the user cannot be asked", gated = true)
		return false, "", .Vault_Locked
	}
	if rec, looked := sandbox_access_lookup(ch.instance_id, resource, key_text); looked && rec.decision != "" {
		if sandbox_access_remembered_valid(ch, resource, key_text, rec) {
			sandbox_access_event(ch, rec.decision, resource, target, fmt.tprintf("remembered decision (%s)", rec.scope), gated = rec.decision != "allow")
			return rec.decision == "allow", strings.clone(key_text, context.temp_allocator), .None if rec.decision == "allow" else .Remembered_Deny
		}
		sandbox_access_event(ch, "asked", resource, target, "a remembered allow failed verification and was ignored", gated = true)
	}
	if !sandbox_access_ask_admit(ch) {
		sandbox_access_event(ch, "deny", resource, target, "too many access requests from this sandbox; not asked", gated = true)
		return false, "", .Too_Many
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
		explicit_decision_only = true, boundary_target = strings.clone(target),
	})
	if !registered {
		sandbox_access_event(ch, "deny", resource, target, "the request could not be raised", gated = true)
		return false, "", .Not_Raised
	}
	sandbox_access_event(ch, "asked", resource, target, "")
	scope := ""
	decision, reason, timed_out := bridge_permission_wait_ex(ch.instance_id, request_id, sandbox_access_ask_timeout_ms, "deny", sandbox_access_channel_gone, scope_out = &scope)
	switch {
	case timed_out:
		sandbox_access_event(ch, "timeout", resource, target, "no answer; refused")
		return false, "", .Timeout
	case decision == "allow":
		sandbox_access_event(ch, "allow", resource, target, fmt.tprintf("user approved (%s)", scope if scope != "" else "once"))
	case decision == "deny" && reason == SANDBOX_SEALED_TARGET_MISMATCH:
		sandbox_access_event(ch, "deny", resource, target, reason)
		return false, "", .Mismatch
	case decision == "deny":
		sandbox_access_event(ch, "deny", resource, target, fmt.tprintf("user refused (%s)", scope if scope != "" else "once"))
	case:
		sandbox_access_event(ch, "deny", resource, target, "cancelled: the sandbox stopped before an answer", gated = true)
		return false, "", .Cancelled
	}
	sandbox_access_remember(ch, resource, target, key_text, sealed, decision, scope)
	return decision == "allow", strings.clone(key_text, context.temp_allocator), .None if decision == "allow" else .User_Deny
}

// sandbox_access_remember asks the hub to keep a chain/project decision the
// bridge just verified (the allow arrived device-sealed, with its sealed scope).
// Browser access is never remembered project-wide.
@(private = "file")
sandbox_access_remember :: proc(ch: ^Sandbox_Channel, resource, target, key, sealed, decision, scope: string) {
	scope := scope
	if scope != "chain" && scope != "project" do return // once: nothing to keep
	if resource == "browser" do scope = "chain" // full browser control: never project-wide
	if ch.project_id == "" || (scope == "chain" && ch.chain_id == "") do return
	chain_id := ch.chain_id if scope == "chain" else ""
	mac, minted := sandbox_access_minter(ch.project_id, chain_id, resource, key, decision, scope)
	if !minted {
		sandbox_access_event(ch, decision, resource, target, "not remembered: the vault is locked")
		return
	}
	sandbox_access_key_unrevoke(resource, key) // the user decided again
	if !sandbox_access_rememberer(ch.instance_id, resource, key, sealed, scope, decision, mac) {
		sandbox_access_event(ch, decision, resource, target, "not remembered: the hub did not store it")
	}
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
	if b == nil do return false // fail closed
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

// Every decision is audited. The user's own answers (allow, asked, timeout, a
// user deny, revoked) are bounded by the ask limits and always recorded; every
// other refusal (gated) goes through the per-box refusal gate (60/min + one
// summary), so a box looping on a refused path cannot flood the audit.
sandbox_access_event :: proc(ch: ^Sandbox_Channel, decision, resource, target, note: string, gated := false) {
	detail, _ := json.marshal(struct{type, resource, target, note: string}{"boundary_access", resource, target, note}, allocator = context.temp_allocator)
	if gated {
		bridge_sandbox_channel_event(ch, "boundary_access", decision, string(detail))
		return
	}
	bridge_sandbox_event_emit("boundary_access", ch.instance_id, ch.chain_id, ch.project_id, decision, string(detail))
}

// ---- grants: open streams admitted by an approval ---------------------------------

@(private = "file")
Sandbox_Access_Grant :: struct {
	instance_id, resource, key, target: string, // heap
	st:      ^sandboxchan.Tunnel_Stream,
	revoked: bool,
}

@(private = "file")
sandbox_grants_mutex: sync.Mutex
@(private = "file")
sandbox_grants: [dynamic]Sandbox_Access_Grant

// bridge_sandbox_access_grant_open registers an approved stream. Call it right
// after the approval and BEFORE any resolve/dial, so a revocation that arrives
// while the connection is still being set up finds (and aborts) it.
bridge_sandbox_access_grant_open :: proc(instance_id, resource, key, target: string, st: ^sandboxchan.Tunnel_Stream) {
	if key == "" do return
	heap := runtime.heap_allocator()
	sync.mutex_lock(&sandbox_grants_mutex)
	defer sync.mutex_unlock(&sandbox_grants_mutex)
	if sandbox_grants == nil do sandbox_grants = make([dynamic]Sandbox_Access_Grant, heap)
	append(&sandbox_grants, Sandbox_Access_Grant{strings.clone(instance_id, heap), strings.clone(resource, heap), strings.clone(key, heap), strings.clone(target, heap), st, false})
}

// bridge_sandbox_access_grant_close drops the stream's grant. revoked=true: a
// revocation aborted it; the caller (the stream's own thread) tells the box.
bridge_sandbox_access_grant_close :: proc(st: ^sandboxchan.Tunnel_Stream) -> (revoked: bool) {
	heap := runtime.heap_allocator()
	sync.mutex_lock(&sandbox_grants_mutex)
	for i := len(sandbox_grants) - 1; i >= 0; i -= 1 {
		g := sandbox_grants[i]
		if g.st != st do continue
		revoked ||= g.revoked
		delete(g.instance_id, heap); delete(g.resource, heap); delete(g.key, heap); delete(g.target, heap)
		unordered_remove(&sandbox_grants, i)
	}
	sync.mutex_unlock(&sandbox_grants_mutex)
	if revoked do sandboxchan.stream_send_reset(st)
	return
}

// bridge_sandbox_access_grant_revoked: a revocation aborted this stream's grant
// (checked after a slow setup step, before splicing).
bridge_sandbox_access_grant_revoked :: proc(st: ^sandboxchan.Tunnel_Stream) -> bool {
	sync.mutex_lock(&sandbox_grants_mutex)
	defer sync.mutex_unlock(&sandbox_grants_mutex)
	for g in sandbox_grants do if g.st == st do return g.revoked
	return false
}

// bridge_sandbox_access_revoke aborts every open stream granted for (resource,
// key): the user revoked the decision. It never writes to a channel (a box that
// stopped reading cannot stall it): streams are only marked under the mutex;
// each stream's own thread sends the RESET (grant_close). One event per stream.
bridge_sandbox_access_revoke :: proc(resource, key: string) -> int {
	if key == "" do return 0
	Hit :: struct { instance_id, resource, target: string }
	hits := make([dynamic]Hit, context.temp_allocator)
	sync.mutex_lock(&sandbox_grants_mutex)
	for &g in sandbox_grants {
		if g.key != key || g.revoked || (resource != "" && g.resource != resource) do continue
		g.revoked = true
		sandboxchan.stream_abort(g.st)
		append(&hits, Hit{strings.clone(g.instance_id, context.temp_allocator), strings.clone(g.resource, context.temp_allocator), strings.clone(g.target, context.temp_allocator)})
	}
	sync.mutex_unlock(&sandbox_grants_mutex)
	for h in hits {
		chain, project := bridge_sandbox_launch_scope(h.instance_id)
		detail, _ := json.marshal(struct{type, resource, target, note: string}{"boundary_access", h.resource, h.target, "decision revoked; open stream reset"}, allocator = context.temp_allocator)
		bridge_sandbox_event_emit("boundary_access", h.instance_id, chain, project, "revoked", string(detail))
	}
	return len(hits)
}

// bridge_sandbox_access_handle_revoked applies the hub's sandbox_access_revoked
// frame: {decision_id, resource, target_key, chain_id, project_id}. Non-blocking
// (inline on the hub reader). The hub records the revocation itself; streams
// reset here add one event each.
bridge_sandbox_access_handle_revoked :: proc(text: string) -> bool {
	key := bridge_local_extract_json_string(text, "target_key", "", context.temp_allocator)
	resource := bridge_local_extract_json_string(text, "resource", "", context.temp_allocator)
	if len(key) != 64 || !vault.is_lower_hex(key) do return false
	sandbox_access_key_mark_revoked(resource, key)
	_ = bridge_sandbox_access_revoke(resource, key)
	// `ham-ctl browser` holds no stream: drop the launch grants made under this key.
	if resource == SANDBOX_BROWSER_RESOURCE || resource == "" do bridge_sandbox_browser_grants_revoke(key)
	return true
}

// Revoked keys this bridge has seen (sandbox_access_revoked frames): a remembered
// allow for one is not trusted even if a hub keeps serving the row, until the
// user decides that target again here. Bridge memory only; bounded.
@(private = "file")
sandbox_revoked_mutex: sync.Mutex
@(private = "file")
sandbox_revoked_keys: map[string]bool
SANDBOX_REVOKED_KEYS_MAX :: 4096

@(private = "file")
sandbox_revoked_id :: proc(resource, key: string) -> string {
	return strings.concatenate({resource, ":", key}, context.temp_allocator)
}

sandbox_access_key_mark_revoked :: proc(resource, key: string) {
	heap := runtime.heap_allocator()
	sync.mutex_lock(&sandbox_revoked_mutex)
	defer sync.mutex_unlock(&sandbox_revoked_mutex)
	if sandbox_revoked_keys == nil do sandbox_revoked_keys = make(map[string]bool, heap)
	id := sandbox_revoked_id(resource, key)
	if id in sandbox_revoked_keys || len(sandbox_revoked_keys) >= SANDBOX_REVOKED_KEYS_MAX do return
	sandbox_revoked_keys[strings.clone(id, heap)] = true
}

sandbox_access_key_revoked :: proc(resource, key: string) -> bool {
	sync.mutex_lock(&sandbox_revoked_mutex)
	defer sync.mutex_unlock(&sandbox_revoked_mutex)
	return sandbox_revoked_id(resource, key) in sandbox_revoked_keys || sandbox_revoked_id("", key) in sandbox_revoked_keys
}

sandbox_access_key_unrevoke :: proc(resource, key: string) {
	sync.mutex_lock(&sandbox_revoked_mutex)
	defer sync.mutex_unlock(&sandbox_revoked_mutex)
	for id in ([]string{sandbox_revoked_id(resource, key), sandbox_revoked_id("", key)}) {
		if id not_in sandbox_revoked_keys do continue
		k, _ := delete_key(&sandbox_revoked_keys, id)
		delete(k, runtime.heap_allocator())
	}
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
// address. Nothing is dialled before approval; the grant is registered before
// the dial, so a revocation at any point resets it.
bridge_sandbox_local_serve :: proc(ch: ^Sandbox_Channel, st: ^sandboxchan.Tunnel_Stream, resource, target, host: string, port: int) {
	// Opens are bounded per box like CONNECTs, before any vault or hub work.
	if ch.boundary == nil || !bridge_sandbox_egress_admit(ch.boundary, bridge_sandbox_now_ms()) {
		sandboxchan.stream_reset(st)
		sandbox_access_event(ch, "deny", resource, target, "stream open rate limit for this sandbox reached", gated = true)
		return
	}
	if port <= 0 {
		sandboxchan.stream_reset(st)
		sandbox_access_event(ch, "deny", resource, target, "not available on this bridge", gated = true)
		return
	}
	approved, key := bridge_sandbox_access_check(ch, resource, target)
	if !approved {
		sandboxchan.stream_reset(st)
		return
	}
	bridge_sandbox_access_grant_open(ch.instance_id, resource, key, target, st)
	defer bridge_sandbox_access_grant_close(st)
	upstream, dialled := sandbox_access_local_dialer(host, port)
	if !dialled {
		sandboxchan.stream_reset(st)
		sandbox_access_event(ch, "deny", resource, target, "approved, but the local address did not answer", gated = true)
		return
	}
	if bridge_sandbox_access_grant_revoked(st) {
		net.close(upstream)
		return
	}
	_ = sandbox_splice(st, upstream)
}
