package http

import "core:fmt"
import "core:net"
import "core:time"
import contracts "odin_test:contracts"
import budgets "odin_test:hub/service/budgets"
import events "odin_test:hub/service/events"
import budget "odin_test:lib/budget"
import ws "odin_test:lib/ws"

// WebSocket admission (design Q0, section 4). Every browser socket handler calls
// ws_admit once, after it has authenticated and written its 101: a browser cannot
// read an HTTP status on a failed upgrade, so the close code is the only signal
// the UI gets. ws_admit charges the owner's ws.connect rate, then takes one unit
// of the socket kind's concurrency resource. The caller holds the returned lease
// until the socket ends (`defer budget.release(&lease)`).
//
// On full:
//   - ws.user evicts the same owner's oldest socket (close 4409) and takes over its
//     lease; another owner's socket is never touched;
//   - every other kind refuses the new socket;
//   - the global table full refuses with 1013, whatever the kind.
// Refusals (section 9): a rate, a global ceiling, or a per-user cap on a Hub without
// plan limits close with 1013 and the reason "budget <limit> retry_ms=<n>"; a per-user
// cap on a Hub with plan limits sends the plan error frame and closes with 4402, as
// pane streams already do.
//
// The catalog comes from the request's budget scope (opened by the dispatch), so a
// handler needs no budget plumbing; with no scope (isolated handler tests) every
// socket is admitted.

WS_CLOSE_TRY_AGAIN_LATER :: 1013

Ws_Kind :: enum u8 {
	User,        // /api/v1/user-ws
	Pane,        // shell and agent terminal streams
	Tool,        // /api/v1/tool-activity/stream
	Lsp,         // /api/v1/lsp/*/stream
	Stream_View, // /api/v1/streams/*/view
	Tunnel,      // WebSockets through tunnel_relay
	Voice,       // /api/v1/voice/sessions/*
}

// Ws_Evictor frees one of the owner's sockets and hands over its lease
// (On_Full = Evict_Oldest). false: nothing of that owner could be evicted.
Ws_Evictor :: struct {
	ctx:   rawptr,
	evict: proc(ctx: rawptr, owner: string) -> (budget.Lease, bool),
}

ws_kind_resource :: proc(c: ^budgets.Catalog, kind: Ws_Kind) -> ^budget.Resource {
	if c == nil do return nil
	switch kind {
	case .User: return c.ws_user
	case .Pane: return c.ws_pane
	case .Tool: return c.ws_tool
	case .Lsp: return c.ws_lsp
	case .Stream_View: return c.ws_stream_view
	case .Tunnel: return c.ws_tunnel
	case .Voice: return c.ws_voice
	}
	return nil
}

// budget_scope_catalog is the catalog of the dispatch that opened this thread's scope.
budget_scope_catalog :: proc() -> ^budgets.Catalog {
	if !budget.scope_active() do return nil
	return (^budgets.Catalog)(budget.scope().ctx)
}

// budget_scope_owner_charged records that this request is paid by owner: ticket-
// authenticated sockets and tunnels never pass the auth helpers, and must neither be
// charged to the client IP nor counted as unmetered when the request ends.
budget_scope_owner_charged :: proc(owner: string, actor: budget.Actor = .User) {
	if !budget.scope_active() || owner == "" do return
	s := budget.scope()
	if s.owner_len == 0 do budget.scope_set_owner(owner, actor)
	s.auth_attempted = true
	s.owner_charged = true
}

// ws_admit admits one browser socket of kind for owner. false: the socket was refused
// and its close frame written; the handler returns (the server closes the fd).
ws_admit :: proc(kind: Ws_Kind, owner: string, client: net.TCP_Socket, evictor: Ws_Evictor = {}) -> (lease: budget.Lease, ok: bool) {
	c := budget_scope_catalog()
	if c == nil do return {}, true
	budget_scope_owner_charged(owner)
	p := budget.owner(owner)
	if d := budget.take(c.ws_connect, p); !d.ok {
		ws_write_refusal(client, d)
		return {}, false
	}
	r := ws_kind_resource(c, kind)
	evictable := r != nil && r.on_full == .Evict_Oldest && evictor.evict != nil
	d: budget.Decision
	lease, d = budget.acquire_principal(r, p, evict_on_full = evictable)
	if d.ok do return lease, true
	if evictable && !d.global {
		// Over the owner's own cap: replace the owner's oldest socket (counted as an
		// eviction, not a refusal), or refuse when there is none to replace.
		if moved, evicted := evictor.evict(evictor.ctx, owner); evicted {
			budget.note_evicted(r, d.plan_label)
			return moved, true
		}
		budget.note_refused(d)
	}
	ws_write_refusal(client, d)
	return {}, false
}

// ws_refusal_reason is the close reason of a 1013 refusal (at most 123 bytes):
// "budget ws.tool retry_ms=1000", or "budget ws.user global retry_ms=1000".
ws_refusal_reason :: proc(buf: []byte, d: budget.Decision) -> string {
	name := budget.limit_name(d)
	if len(name) > 64 do name = name[:64]
	retry := max(d.retry_after_ms, 1)
	if d.global do return fmt.bprintf(buf, "budget %s global retry_ms=%d", name, retry)
	return fmt.bprintf(buf, "budget %s retry_ms=%d", name, retry)
}

// ws_write_refusal writes the refusal for a socket that already has its 101.
ws_write_refusal :: proc(client: net.TCP_Socket, d: budget.Decision) {
	_ = net.set_option(client, .Send_Timeout, 5 * time.Second)
	if d.resource != nil && d.resource.kind != .Rate && d.plan_label != "" && !d.global && d.resource.refusal == .Default {
		// The plan shape: error frame, then close 4402 (write_pty_attach_error).
		write_pty_attach_error(client, budgets.refusal_error(d))
		return
	}
	reason_buf: [96]byte
	reason := ws_refusal_reason(reason_buf[:], d)
	payload_buf: [128]byte
	payload := events.user_ws_close_frame_payload(payload_buf[:], WS_CLOSE_TRY_AGAIN_LATER, reason)
	_ = ws.write_server_opcode(client, 0x8, payload, true)
}

// user_ws_evictor evicts the owner's oldest user event socket (budgets Q0 4.3).
user_ws_evictor :: proc(bus: ^events.User_Event_Bus) -> Ws_Evictor {
	return Ws_Evictor{ctx = bus, evict = proc(ctx: rawptr, owner: string) -> (budget.Lease, bool) {
		return events.user_ws_evict_oldest((^events.User_Event_Bus)(ctx), owner)
	}}
}

// budget_tunnel_admit meters one request relayed by tunnel_relay (Q0 3.4): every
// request takes http.tunnel from the app or session owner (auth_ctx.user_id; for a
// secret-link visitor the Hub builds the viewer as the owner, so visitors are charged
// to the owner as well); a WebSocket also takes ws.connect and one ws.tunnel unit,
// held until the stream ends. Nothing has been written to the client yet, so a
// refusal is an HTTP response (the app's own 101 has not been relayed).
budget_tunnel_admit :: proc(auth_ctx: contracts.Auth_Context, is_ws_upgrade: bool, request_id: string) -> (lease: budget.Lease, ok: bool, refusal: Response) {
	c := budget_scope_catalog()
	if c == nil || auth_ctx.user_id == "" do return {}, true, {}
	budget_scope_owner_charged(auth_ctx.user_id)
	p := budget.owner(auth_ctx.user_id)
	if d := budget.take(c.http_tunnel, p); !d.ok do return {}, false, respond_error(budgets.refusal_error(d), request_id)
	if !is_ws_upgrade do return {}, true, {}
	if d := budget.take(c.ws_connect, p); !d.ok do return {}, false, respond_error(budgets.refusal_error(d), request_id)
	d: budget.Decision
	lease, d = budget.acquire(c.ws_tunnel, p)
	if !d.ok do return {}, false, respond_error(budgets.refusal_error(d), request_id)
	return lease, true, {}
}
