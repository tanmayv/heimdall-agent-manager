package http

import "base:runtime"
import "core:crypto/legacy/sha1"
import base64 "core:encoding/base64"
import "core:fmt"
import "core:encoding/json"
import "core:net"
import "core:strings"
import "core:sync"
import "core:time"
import contracts "odin_test:contracts"
import auth_service "odin_test:hub/service/auth"
import device_auth "odin_test:hub/service/device_auth"
import domain "odin_test:hub/domain"
import events "odin_test:hub/service/events"
import eventinbox "odin_test:hub/service/eventinbox"
import budget "odin_test:lib/budget"
import ws "odin_test:lib/ws"
import project_service "odin_test:hub/service/project"
import user_service "odin_test:hub/service/user"

User_WS_Ticket :: struct {
	kind: contracts.Auth_Kind,
	session_id: string, // Session tickets: re-checked by the stream it opens
	auth_expires_ms: i64,
	ticket: string,
	user_id: string,
	name: string,
	display_name: string,
	email: string,
	expires_at: i64,
}

User_WS_Ticket_Store :: struct {
	mutex: sync.Mutex,
	tickets: map[string]User_WS_Ticket,
	// When set, a consumed ticket is re-validated (live_user_authorized) so a ticket
	// minted before logout or expiry cannot open a stream.
	auth: ^auth_service.Auth_Service,
}

User_Handlers :: struct {
	home_layouts: ^user_service.User_Service,
 launch_preferences: ^user_service.User_Service,
	auth: ^auth_service.Auth_Service,
	event_bus: ^events.User_Event_Bus,
	catalog: ^eventinbox.Service,
	ws_tickets: User_WS_Ticket_Store,
	// Reverse-proxy CIDRs whose X-Forwarded-For is trusted for client-IP rate limits.
	forwarded_for_cidrs: []string,
}

// auth_config_handler: users sign in only through the Hub's OIDC browser login.
// Field names the UI already reads (login_url, logout_url) are kept.
// Credential-bearing and auth replies are typed and marshalled (respond_success_typed).
// Field order is the historical wire order.
Auth_Config_Reply :: struct {
	mode:       string,
	login_url:  string,
	logout_url: string,
	logout:     string,
}
User_WS_Ticket_Reply :: struct {
	ticket:     string,
	expires_in: int,
}
Auth_User_Reply :: struct {
	user_id, name, display_name, email: string,
}
Auth_Sessions_Reply :: struct {
	active_user_id: string,
	accounts: []auth_service.Auth_Account_Entry,
}
Auth_Switch_Reply :: struct {
	active_user_id: string,
	user: Auth_User_Reply,
	accounts: []auth_service.Auth_Account_Entry,
}
Auth_Logout_Reply :: struct {
	logout_url, active_user_id: string,
	switched_user: json.Value,
	accounts: []auth_service.Auth_Account_Entry,
}

auth_config_handler :: proc(ctx: rawptr, req: Request) -> Response {
	handlers := (^User_Handlers)(ctx)
	return respond_success_typed(Auth_Config_Reply{
		mode = "oidc",
		login_url = "/api/v1/auth/login",
		logout_url = handlers.auth.web.end_session_url if handlers.auth != nil else "",
		logout = "POST /api/v1/auth/logout",
	}, req.request_id, auth_ctx_server_time(req))
}

me_handler :: proc(ctx: rawptr, req: Request) -> Response {
	handlers := (^User_Handlers)(ctx)
	auth_ctx, ok, auth_resp := require_auth(handlers.auth, req)
	if !ok do return auth_resp
	builder := strings.builder_make()
	strings.write_string(&builder, "{\"user_id\":\"")
	write_handler_json_string(&builder, auth_ctx.user_id)
	strings.write_string(&builder, "\",\"name\":\"")
	write_handler_json_string(&builder, auth_ctx.name)
	strings.write_string(&builder, "\",\"display_name\":\"")
	write_handler_json_string(&builder, auth_ctx.display_name)
	strings.write_string(&builder, "\",\"email\":\"")
	write_handler_json_string(&builder, auth_ctx.email)
	strings.write_string(&builder, "\"}")
	return respond_success(strings.to_string(builder), req.request_id, auth_ctx_server_time(req))
}

issue_user_ws_ticket_handler :: proc(ctx: rawptr, req: Request) -> Response {
	handlers := (^User_Handlers)(ctx)
	auth_ctx, ok, auth_resp := require_auth(handlers.auth, req)
	if !ok do return auth_resp
	if auth_ctx.kind == .OIDC do return respond_error(domain.domain_error(.Forbidden, "OIDC WebSockets require a bearer and v2 device proof"), req.request_id)
	// Only a browser session gets a user WebSocket ticket.
	if auth_ctx.kind != .Session do return respond_error(domain.domain_error(.Forbidden, "user authentication is required"), req.request_id)
	raw_ticket, ticket_ok := device_auth.generate_device_code()
	if !ticket_ok do return respond_error(domain.domain_error(.Internal_Error, "failed to generate websocket ticket"), req.request_id)
	defer delete(raw_ticket)
	ticket := strings.concatenate({"uwst_", raw_ticket})
	defer delete(ticket)
	expires_in := 30
	user_ws_ticket_store_put(&handlers.ws_tickets, ticket, auth_ctx, i64(expires_in))
	return respond_success_typed(User_WS_Ticket_Reply{ticket = ticket, expires_in = expires_in}, req.request_id, auth_ctx_server_time(req))
}

// user_ws_authenticate_with is the one authentication step of every user-facing
// WebSocket upgrade (user-ws, voice, browser/stream views, lsp, shell, agent and
// tool-activity streams). Browsers send the session cookie: server.odin's
// csrf_decide has already required Origin == ui_origin for a cookie-bearing
// upgrade, and ?expected_user= runs the REQ-SWFIX-STALE-1 gate (an upgrade cannot
// carry the header). ?ticket= stays for callers without the cookie (CLI, e2e).
// Route-specific authorization (principal kind, experiments, ownership) stays in
// each handler, after this.
user_ws_authenticate_with :: proc(tickets: ^User_WS_Ticket_Store, auth: ^auth_service.Auth_Service, req: Request) -> (contracts.Auth_Context, bool, Response) {
	ticket := query_value(req.query, "ticket")
	if ticket != "" {
		// A ticket is a credential: an invalid or expired one is a failed sign-in
		// (charged to the IP), not an unmetered request.
		budget_auth_attempted()
		principal, ok := user_ws_ticket_store_consume(tickets, ticket) // nil store: never ok
		if !ok do return {}, false, respond_error(domain.domain_error(.Unauthenticated, "websocket ticket is invalid or expired"), req.request_id)
		return principal, true, {}
	}
	if auth == nil {
		budget_auth_attempted()
		return {}, false, respond_error(domain.domain_error(.Unauthenticated, "authentication required for this websocket"), req.request_id)
	}
	principal, ok, resp := require_auth(auth, req)
	if !ok do return principal, false, resp
	// Browsers cannot set headers on a WebSocket upgrade: REQ-SWFIX-STALE-1 allows the query.
	if gate_ok, gate_resp := expected_user_gate(principal, query_value(req.query, "expected_user"), req.request_id); !gate_ok {
		return {}, false, gate_resp
	}
	return principal, true, {}
}

user_ws_authenticate :: proc(handlers: ^User_Handlers, req: Request) -> (contracts.Auth_Context, bool, Response) {
	return user_ws_authenticate_with(&handlers.ws_tickets, handlers.auth, req)
}

user_ws_upgrade_handler :: proc(ctx: rawptr, req: Request, client: net.TCP_Socket) {
	handlers := (^User_Handlers)(ctx)
	auth_ctx, auth_ok, auth_resp := user_ws_authenticate(handlers, req)
	if !auth_ok { project_service.ws_track_rejected(project_service.WS_KIND_USER, "auth_failed"); write_http_response(client, auth_resp); return }
	catalog_cursor := query_value(req.query, "catalog_cursor")
	if catalog_cursor != "" {
		if _, valid := eventinbox.catalog_cursor_parse(catalog_cursor); !valid {write_http_response(client, respond_error(domain.domain_error(.Validation_Failed, "invalid catalog cursor"), req.request_id)); return}
	}
	key := header_value(req.headers, "Sec-WebSocket-Key")
	if key == "" { project_service.ws_track_rejected(project_service.WS_KIND_USER, "bad_request"); write_http_response(client, respond_error(domain.domain_error(.Validation_Failed, "missing websocket key"), req.request_id)); return }
	if !write_user_ws_upgrade_response(client, user_ws_accept_key(key)) { project_service.ws_track_rejected(project_service.WS_KIND_USER, "other"); return }
	// Telemetry (plan 3.4). Event fan-out bytes (tx) are counted by the event bus;
	// rx bytes and the close reason here. The user WS carries no bridge_id.
	ws_opened := project_service.ws_track_open(project_service.WS_KIND_USER)
	ws_close_reason := "error"
	defer project_service.ws_track_close(project_service.WS_KIND_USER, ws_opened, ws_close_reason)
	ws_rx := ws_bytes_series(project_service.WS_KIND_USER, "rx", "")
	// Budget admission (Q0 4): ws.connect, then ws.user. Over the owner's cap the owner's
	// oldest socket is closed with 4409 and its lease moves to this one; a full table or a
	// rate refusal closes this socket with 1013.
	lease, admitted := ws_admit(.User, auth_ctx.user_id, client, user_ws_evictor(handlers.event_bus))
	if !admitted {
		project_service.ws_track_rejected(project_service.WS_KIND_USER, "limit")
		ws_close_reason = "budget"
		return
	}
	// Until attach takes it, the lease is ours; release is a no-op once it has moved.
	defer budget.release(&lease)
	// Attach registers the socket and writes user_ws_ready (stream_epoch + watermark) in
	// one step, so no event can be published between them. A full table is refused with
	// close 1013 instead of a ready that would never be followed by an event (REQ-3).
	// The fd stays ours: detach first (it waits out any in-flight fan-out write), and the
	// server closes the socket after this handler returns. The bus holds the lease from
	// here and releases it with the slot.
	handle, attach := events.user_ws_attach(handlers.event_bus, auth_ctx.user_id, client, &lease)
	switch attach {
	case .Attached:
	case .Slots_Full:
		// Counted as a "limit" rejection (heimdall_ws_connections_total); the close reason
		// has no slot-specific label and maps to "other".
		project_service.ws_track_rejected(project_service.WS_KIND_USER, "limit")
		ws_close_reason = "slots_full"
		_ = events.user_ws_refuse_full(client)
		return
	case .Ready_Failed:
		ws_close_reason = "write_failed"
		return
	}
	defer events.user_ws_detach(handlers.event_bus, handle)
	guard := stream_auth_guard_make(handlers.auth, auth_ctx)
	catalog_state:=User_Catalog_State{cursor=strings.clone(catalog_cursor),available=true}
	defer user_catalog_destroy(&catalog_state)
	if !user_ws_catalog_step(handlers,handle,auth_ctx.user_id,&catalog_state,.Attach) do return
	reader:=ws.reader_make(client,max_buffer_bytes=4096,max_continuation_bytes=1024)
	defer ws.reader_destroy(&reader)
	for {
		opcode,frame,frame_ok:=ws.read_frame(client,&reader,120*time.Second)
		if !frame_ok {
			switch reader.disconnect_reason {
			case .Read_Deadline:ws_close_reason="read_deadline"
			case .Recv_Error:ws_close_reason="recv_error"
			case .Fatal_Frame:ws_close_reason="fatal_frame"
			case .None,.Clean_Close:ws_close_reason="clean_close"
			}
			return
		}
		defer delete(frame)
		ws_note_rx(ws_rx,len(frame))
		if opcode==0x8 {ws_close_reason="clean_close";return}
		if !stream_auth_still_valid(&guard) {ws_close_reason="auth_revoked";return}
		if opcode!=0x1 do continue
		if !user_ws_catalog_receive(handlers,handle,auth_ctx.user_id,&catalog_state,frame) do return
	}
}

logout_url_handler :: proc(ctx: rawptr, req: Request) -> Response {
	handlers := (^User_Handlers)(ctx)
	_, ok, auth_resp := require_auth(handlers.auth, req)
	if !ok do return auth_resp
	builder := strings.builder_make()
	strings.write_string(&builder, "{\"logout_url\":\"")
	// The provider end-session URL (no session is ended here: POST
	// /api/v1/auth/logout does that and adds the id_token_hint).
	write_handler_json_string(&builder, handlers.auth.web.end_session_url)
	strings.write_string(&builder, "\"}")
	return respond_success(strings.to_string(builder), req.request_id, auth_ctx_server_time(req))
}

new_user_ws_ticket_store :: proc() -> User_WS_Ticket_Store {
	return User_WS_Ticket_Store{tickets = make(map[string]User_WS_Ticket)}
}

user_ws_ticket_store_free :: proc(store: ^User_WS_Ticket_Store) {
	if store == nil || store.tickets == nil do return
	sync.mutex_lock(&store.mutex)
	defer sync.mutex_unlock(&store.mutex)
	for ticket, _ in store.tickets do delete_key(&store.tickets, ticket)
	delete(store.tickets)
}

user_ws_ticket_store_put :: proc(store: ^User_WS_Ticket_Store, ticket: string, auth_ctx: contracts.Auth_Context, ttl_seconds: i64) {
	if store == nil do return
	now := time.to_unix_seconds(time.now())
	ttl := ttl_seconds
	if ttl <= 0 do ttl = 30
	// The ticket store outlives the issuing request, so every string it retains must
	// live on the persistent heap — the caller's `ticket`/`auth_ctx` fields are on
	// the per-request arena and vanish when the request returns. Previously only
	// `ticket` was cloned (and on the ambient allocator), so the arena fix would
	// leave the user fields (and the arena-cloned key) dangling.
	heap := runtime.heap_allocator()
	sync.mutex_lock(&store.mutex)
	defer sync.mutex_unlock(&store.mutex)
	if store.tickets == nil do store.tickets = make(map[string]User_WS_Ticket, heap)
	// Evict expired tickets. Capture keys first, then mutate — deleting during a
	// map range is unsafe — and free each expired entry's owned strings.
	expired: [dynamic]string
	expired.allocator = context.temp_allocator
	for existing, item in store.tickets {
		if item.expires_at <= now do append(&expired, existing)
	}
	for key in expired {
		if item, ok := store.tickets[key]; ok {
			delete_key(&store.tickets, key)
			free_user_ws_ticket(item, heap)
		}
	}
	key := strings.clone(ticket, heap)
	store.tickets[key] = User_WS_Ticket{
		kind = auth_ctx.kind,
		session_id = strings.clone(auth_ctx.session_id, heap),
		auth_expires_ms = auth_ctx.expires_ms,
		ticket = key,
		user_id = strings.clone(auth_ctx.user_id, heap),
		name = strings.clone(auth_ctx.name, heap),
		display_name = strings.clone(auth_ctx.display_name, heap),
		email = strings.clone(auth_ctx.email, heap),
		expires_at = now + ttl,
	}
}

// free_user_ws_ticket releases the heap strings a stored ticket owns. The map key
// aliases `ticket`, so it is freed exactly once here (callers delete_key first).
free_user_ws_ticket :: proc(item: User_WS_Ticket, heap: runtime.Allocator) {
	delete(item.ticket, heap)
	delete(item.user_id, heap)
	delete(item.name, heap)
	delete(item.display_name, heap)
	delete(item.email, heap)
	delete(item.session_id, heap)
}

user_ws_ticket_store_consume_raw :: proc(store: ^User_WS_Ticket_Store, ticket: string) -> (contracts.Auth_Context, bool) {
	if store == nil || store.tickets == nil || ticket == "" do return contracts.Auth_Context{}, false
	now := time.to_unix_seconds(time.now())
	sync.mutex_lock(&store.mutex)
	defer sync.mutex_unlock(&store.mutex)
	item, ok := store.tickets[ticket]
	if !ok do return contracts.Auth_Context{}, false
	delete_key(&store.tickets, ticket)
	if item.expires_at <= now do return contracts.Auth_Context{}, false
	// Tickets are only ever issued to Session
	// principals (never OIDC: that needs a per-request device proof).
	if item.kind != .Session do return contracts.Auth_Context{}, false
	return contracts.Auth_Context{kind = .Session, user_id = item.user_id, name = item.name, display_name = item.display_name, email = item.email, session_id = item.session_id, expires_ms = item.auth_expires_ms}, true
}

user_ws_ticket_store_consume :: proc(store: ^User_WS_Ticket_Store, ticket: string) -> (contracts.Auth_Context, bool) {
	principal, ok := user_ws_ticket_store_consume_raw(store, ticket)
	if !ok do return {}, false
	if store.auth != nil && !auth_service.live_user_authorized(store.auth, principal) do return {}, false
	return principal, true
}


write_user_ws_upgrade_response :: proc(client: net.TCP_Socket, accept_key: string) -> bool {
	response := fmt.tprintf("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: %s\r\n\r\n", accept_key)
	_, err := net.send_tcp(client, transmute([]byte)response)
	return err == nil
}

user_ws_accept_key :: proc(key: string) -> string {
	GUID :: "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
	combined := fmt.tprintf("%s%s", key, GUID)
	ctx: sha1.Context
	sha1.init(&ctx)
	sha1.update(&ctx, transmute([]byte)combined)
	digest: [sha1.DIGEST_SIZE]byte
	sha1.final(&ctx, digest[:])
	return base64.encode(digest[:])
}

// read_user_ws_text_blocking_reason is read_user_ws_text_blocking plus WHY the read
// ended, in heimdall_ws_disconnects_total vocabulary. The returned string aliases a
// stack buffer and is only valid until the next call (as before).
read_user_ws_text_blocking_reason :: proc(client: net.TCP_Socket, timeout: time.Duration) -> (string, bool, string) {
	_ = net.set_option(client, .Receive_Timeout, timeout)
	buf: [1024]byte
	n, err := net.recv_tcp(client, buf[:])
	if err != nil {
		if err == net.TCP_Recv_Error.Would_Block || err == net.TCP_Recv_Error.Timeout do return "", false, "read_deadline"
		return "", false, "recv_error"
	}
	if n <= 0 do return "", false, "clean_close"
	if n < 2 do return "", false, "fatal_frame"
	if (buf[0] & 0x0f) == 0x8 do return "", false, "clean_close"
	return string(buf[:n]), true, ""
}

write_handler_json_string :: proc(builder: ^strings.Builder, value: string) {
	contracts.write_json_string(builder, value)
}

auth_ctx_server_time :: proc(req: Request) -> string {
	_ = req
	// The app composition root injects a real clock for service logic; this helper
	// keeps transport handlers deterministic until the HTTP server adapter passes
	// per-request server_time through Request in a later phase.
	return "2026-07-22T10:00:00Z"
}
