package http

import "base:runtime"
import "core:fmt"
import "core:net"
import "core:strconv"
import "core:strings"
import "core:time"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import apps "odin_test:hub/service/apps"
import auth_service "odin_test:hub/service/auth"

// The app gateway: each app environment on its own host, for its owner (docs/app-gateway.md) and for who
// has a secret link to it (app_gateway_links.odin). server.odin
// sends every request for an app host here before anything else of the Hub sees it.

App_Gateway :: struct {
	apps:    ^apps.Service,
	tunnels: ^Shell_Session_Stream_Handlers, // the relay, sign-in and the UI origin
	hosts:   domain.App_Hosts,
	recheck: time.Duration, // 0 is APP_STREAM_RECHECK
	trusted_cidrs: []string, // proxies whose X-Forwarded-For names the client; none unless the operator named one
	links:   App_Link_Limiter,
}

// How soon a stream ends after its app stopped or its viewer lost access.
APP_STREAM_RECHECK :: 5 * time.Second

// On an app host, and on the UI origin.
APP_AUTH_PATH :: auth_service.APP_RESERVED_PATH + "auth"
APP_BIND_PATH :: auth_service.APP_RESERVED_PATH + "bind"
APP_AUTH_START_PATH :: "/api/v1/app-auth/start"

// app_gateway_handler answers one request for an app host; label is "" when the host is not exactly one.
app_gateway_handler :: proc(g: ^App_Gateway, req: Request, client: net.TCP_Socket, label: string) {
	req := req
	viewer: App_Viewer
	target: apps.Open_Target
	refused: Response
	ok: bool
	if !app_request_clean(&req) {
		write_http_response(client, plain_response(400, "bad request", {"Cache-Control", "no-store"}))
		return
	}
	{
		// The relay may run for hours on the caller's heap; deciding needs only this thread's scratch.
		context.allocator = context.temp_allocator
		viewer, target, refused, ok = app_gateway_decide(g, req, label)
	}
	if !ok {
		write_http_response(client, refused)
		return
	}
	client_addr := _preview_client_addr(req.remote_addr, context.temp_allocator)
	visitor := viewer.link_id != ""
	if visitor {
		if !app_link_stream_begin(&g.links, viewer.link_id, viewer.client_ip) {
			write_http_response(client, app_link_limited())
			return
		}
		app_link_same_origin(g, &req, label)
	}
	defer if visitor do app_link_stream_end(&g.links, viewer.link_id, viewer.client_ip)
	stay := App_Stream{g, req.headers, label, viewer.token, domain.User_ID(viewer.auth.user_id), target}
	tunnel_relay(g.tunnels, req, client, viewer.auth, Tunnel_Target{
		session_id = target.session_id, bridge_id = string(target.bridge_id), server_port = target.port,
		forward = app_gateway_forward_context(header_value(req.headers, "Host"), client_addr, g.tunnels.ui_origin, visitor),
		may_stay = app_stream_may_stay, may_stay_ctx = &stay, recheck = g.recheck if g.recheck > 0 else APP_STREAM_RECHECK,
	})
}

// app_gateway_forward_context: what an app host passes on to the app. An app host is its own
// browser origin, like the dedicated preview origin, so its cookies are the app's and the
// device signature it sends was made with keys of that origin: a Heimdall hub running as
// the app (scripts/local-dev-app.sh) verifies its own UI's signed vault calls with them.
app_gateway_forward_context :: proc(host, client_addr, ui_origin: string, visitor: bool) -> Preview_Forward_Context {
	return Preview_Forward_Context{
		host = host, proto = "https", client_addr = client_addr,
		forward_cookies = true, add_referrer_policy = true, link_visitor = visitor,
		forward_device_signature = true,
		frame_ancestors = strings.concatenate({"'self' ", strings.trim_right(ui_origin, "/")}, context.temp_allocator),
	}
}

// app_request_clean refuses what could carry a header past the relay's list of allowed ones: a method that
// is no token, control characters in the target or a header, and a length that others may read differently.
// Bytes after the body (a second request) are dropped. So are those after an upgrade request: a WebSocket
// client waits for the answer, and only the pump passes on what follows a 101.
@(private)
app_request_clean :: proc(req: ^Request) -> bool {
	printable :: proc(text: string) -> bool {
		for c in transmute([]byte)text do if (c < 0x20 && c != '\t') || c == 0x7f do return false
		return true
	}
	if req.method == "" do return false
	for b in transmute([]byte)req.method do if !_preview_response_token_byte(b) do return false
	if !printable(req.raw_target) || !strings.has_prefix(req.path, "/") do return false
	declared, seen := 0, false
	for h in req.headers {
		if !printable(h.name) || !printable(h.value) do return false
		if !ascii_equal_fold(h.name, "Content-Length") do continue
		// 18 digits fit an int.
		if seen || h.value == "" || len(h.value) > 18 do return false
		for c in transmute([]byte)h.value do if c < '0' || c > '9' do return false
		declared, _ = strconv.parse_int(h.value, 10)
		seen = true
	}
	req.body = req.body[:min(len(req.body), declared)]
	return true
}

@(private = "file")
App_Stream :: struct {
	g:       ^App_Gateway,
	headers: []contracts.HTTP_Header,
	label:   string,
	token:   string, // of a secret link; "" for a signed-in viewer
	owner:   domain.User_ID,
	target:  apps.Open_Target,
}

// app_stream_may_stay asks again what let the stream open: the sign-in or link, and the app's stored state.
@(private = "file")
app_stream_may_stay :: proc(ctx: rawptr) -> bool {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	context.allocator = context.temp_allocator
	s := (^App_Stream)(ctx)
	if s.token != "" do return apps.visit_may_stay(s.g.apps, s.label, s.token, s.target) && app_link_owner_active(s.g, s.owner)
	viewer, signed_in, _ := auth_service.resolve_app_auth(s.g.tunnels.auth, s.headers, s.label)
	return signed_in && apps.stream_may_stay(s.g.apps, viewer, s.label, s.target)
}

// App_Viewer is who opens an app: a signed-in principal, or who has a secret link. A visitor has no
// identity: auth then only names the owner whose machine the relay looks after, never who is asking.
App_Viewer :: struct {
	auth:                      contracts.Auth_Context,
	link_id, token, client_ip: string,
}

@(private)
app_gateway_decide :: proc(g: ^App_Gateway, req: Request, label: string) -> (viewer: App_Viewer, target: apps.Open_Target, refused: Response, ok: bool) {
	if label == "" || !apps.host_known(g.apps, label) {
		refused = app_page(404, "Not found", "There is no app at this address.")
		return
	}
	auth := g.tunnels.auth
	if strings.has_prefix(req.path, auth_service.APP_RESERVED_PATH) {
		refused = app_gateway_own(g, req, label)
		return
	}
	if allowed, reason := app_request_allowed(g, req, label); !allowed {
		refused = plain_response(403, reason, {"Cache-Control", "no-store"})
		return
	}
	signed_in: bool
	err: domain.Domain_Error
	viewer.auth, signed_in, err = auth_service.resolve_app_auth(auth, req.headers, label)
	state: apps.Open_State
	open_err: domain.Domain_Error
	if signed_in do state, target, open_err = apps.open_app(g.apps, viewer.auth, label)
	// The owner's own sign-in comes first; a link is for everyone else.
	if !signed_in || open_err.code == .Not_Found {
		if token, has_link := auth_service.cookie_value(req.headers, auth_service.APP_LINK_COOKIE); has_link do return app_link_decide(g, req, label, token)
	}
	if !signed_in {
		if preview_is_navigation(req) {
			refused = app_bounce(g, label, preview_request_target(req), preview_request_hop(req) + 1, req.headers)
			return
		}
		auth_metrics_record_failure(auth, req)
		refused = respond_error(err, req.request_id)
		return
	}
	err = open_err
	if err.code == .Not_Found {
		refused = app_page(404, "Not found", "There is no app at this address.")
		return
	}
	if err.code != .None {
		refused = respond_error(err, req.request_id)
		return
	}
	switch state {
	case .Open:
		return viewer, target, {}, true
	case .Stopped: refused = app_page(503, "Stopped", "This app is not running. Start it in Ninjy.")
	case .Failed: refused = app_page(503, "Failed", "This app failed and is not running. Ninjy shows why.")
	case .Starting: refused = app_page(503, "Starting", "This app is starting. This page reloads by itself.", reload = true)
	case .Degraded: refused = app_page(503, "Not available", "This app does not answer right now. This page reloads by itself.", reload = true)
	case .Not_Exposed: refused = app_page(503, "No page", "This app must expose exactly one process to be opened.")
	}
	return
}

// app_request_allowed keeps other sites, other apps and previews (all same-site) from using the viewer's
// cookie here: they may link to an app, and nothing else.
@(private = "file")
app_request_allowed :: proc(g: ^App_Gateway, req: Request, label: string) -> (bool, string) {
	upgrade := ascii_equal_fold(header_value(req.headers, "Upgrade"), "websocket")
	if allowed, _ := csrf_decide(req.method, req.headers, domain.app_origin(g.hosts, label), upgrade); !allowed do return false, "requests from another site are not accepted"
	site := header_value(req.headers, "Sec-Fetch-Site")
	if (ascii_equal_fold(site, "same-site") || ascii_equal_fold(site, "cross-site")) && !ascii_equal_fold(header_value(req.headers, "Sec-Fetch-Mode"), "navigate") {
		return false, "requests from another site are not accepted"
	}
	return true, ""
}

// app_page is what the gateway itself shows. It carries nothing about the app, and starts nothing.
@(private)
app_page :: proc(status: int, title, text: string, reload := false) -> Response {
	body := strings.concatenate({
		"<!doctype html><html lang=\"en\"><head><meta charset=\"utf-8\"><meta name=\"viewport\" content=\"width=device-width,initial-scale=1\">",
		"<meta name=\"robots\" content=\"noindex\">", "<meta http-equiv=\"refresh\" content=\"5\">" if reload else "",
		"<title>", title, "</title><style>:root{color-scheme:light dark}body{font:16px system-ui,sans-serif;margin:20vh auto;max-width:28rem;padding:0 16px}</style></head>",
		"<body><h1>", title, "</h1><p>", text, "</p></body></html>",
	}, context.temp_allocator)
	headers := make([dynamic]contracts.HTTP_Header, context.temp_allocator)
	append(&headers, contracts.HTTP_Header{"Cache-Control", "no-store"}, contracts.HTTP_Header{"Referrer-Policy", "no-referrer"}, APP_NOINDEX)
	append(&headers, contracts.HTTP_Header{"Content-Security-Policy", "default-src 'none'; style-src 'unsafe-inline'"})
	if reload do append(&headers, contracts.HTTP_Header{"Retry-After", "5"})
	return Response{status = status, content_type = "text/html; charset=utf-8", body = body, headers = headers[:]}
}

// ── Sign-in: the preview ticket flow (preview_auth.odin) with an audience per app host ──

@(private = "file")
app_bounce :: proc(g: ^App_Gateway, label, return_to: string, hop: int, headers: []contracts.HTTP_Header) -> Response {
	target := return_to if auth_service.app_return_to_ok(return_to) else "/"
	return handoff_bounce(g.tunnels.auth, g.tunnels.ui_origin, APP_AUTH_START_PATH, "app", label, target, hop, headers)
}

@(private = "file")
app_gateway_own :: proc(g: ^App_Gateway, req: Request, label: string) -> Response {
	if req.path == APP_LINK_PATH && ascii_equal_fold(req.method, "POST") do return app_link_enter(g, req, label)
	if !ascii_equal_fold(req.method, "GET") do return plain_response(404, "not found")
	switch req.path {
	case APP_LINK_PATH:
		return app_link_page()
	case APP_AUTH_PATH:
		return app_auth_redeem(g, req, label)
	case APP_BIND_PATH:
		hop, _ := strconv.parse_int(query_value(req.query, "hop"))
		return app_bounce(g, label, query_value(req.query, "return_to"), max(hop, 0) + 1, req.headers)
	}
	return plain_response(404, "not found")
}

// GET <ui_origin>/api/v1/app-auth/start?app=<label>&return_to=/...&bind=<sha256>&bind_id=<id>&hop=<n>
// As preview_auth_start_handler: needs the Hub's browser session and an app the user may open, and only
// the browser that started on the app host can redeem the ticket.
app_auth_start_handler :: proc(ctx: rawptr, req: Request) -> Response {
	g := (^App_Gateway)(ctx)
	label := query_value(req.query, "app")
	origin := domain.app_origin(g.hosts, label)
	if origin == "" || !domain.app_url_label_valid(label) do return respond_error(domain.domain_error(.Not_Found, domain.APP_NOT_FOUND_MESSAGE), req.request_id)
	return_to := query_value(req.query, "return_to")
	if !auth_service.app_return_to_ok(return_to) do return_to = "/"
	bind, bind_id := query_value(req.query, "bind"), query_value(req.query, "bind_id")
	hop, _ := strconv.parse_int(query_value(req.query, "hop"))
	if !auth_service.preview_bind_hash_ok(bind) || !auth_service.preview_bind_id_ok(bind_id) {
		location := strings.concatenate({origin, APP_BIND_PATH, "?return_to=", auth_service.form_encode(return_to), "&hop=", fmt.tprintf("%d", max(hop, 0))}, context.temp_allocator)
		return plain_response(302, "", {"Location", location}, {"Cache-Control", "no-store"})
	}
	principal, ok, _ := require_auth(g.tunnels.auth, req)
	if !ok || principal.kind != .Session {
		here := strings.concatenate({APP_AUTH_START_PATH, "?", req.query}, context.temp_allocator)
		return plain_response(302, "", {"Location", strings.concatenate({"/api/v1/auth/login?return_to=", auth_service.form_encode(here)}, context.temp_allocator)}, {"Cache-Control", "no-store"})
	}
	// Missing and foreign apps answer the same.
	if _, _, err := apps.open_app(g.apps, principal, label); err.code != .None do return respond_error(err, req.request_id)
	ticket, err := auth_service.app_ticket_mint(g.tunnels.auth, principal, label, return_to, bind, bind_id, max(hop, 1))
	if err.code != .None do return respond_error(err, req.request_id)
	location := strings.concatenate({origin, APP_AUTH_PATH, "?ticket=", ticket}, context.temp_allocator)
	return plain_response(302, "", {"Location", location}, {"Cache-Control", "no-store"}, {"Referrer-Policy", "no-referrer"})
}

// GET <app host>/__ninjy/auth?ticket=... (as preview_auth_redeem)
@(private = "file")
app_auth_redeem :: proc(g: ^App_Gateway, req: Request, label: string) -> Response {
	raw, max_age, return_to, bind_cookie, hop, stage, ok := auth_service.preview_ticket_redeem(g.tunnels.auth, query_value(req.query, "ticket"), req.headers, label)
	if !ok {
		fmt.printfln("ham-hub app_auth_rejected stage=%s", stage)
		resp := plain_response(403, "sign-in failed; open the app again from Ninjy", {"Cache-Control", "no-store"})
		// A lost bind cookie or an expired ticket starts a fresh flow, within the hop limit.
		if (stage == "bind_mismatch" || stage == "ticket_expired") && return_to != "" do resp = app_bounce(g, label, return_to, hop + 1, req.headers)
		if bind_cookie == "" do return resp
		headers := make([dynamic]contracts.HTTP_Header, context.temp_allocator)
		append(&headers, ..resp.headers)
		append(&headers, contracts.HTTP_Header{"Set-Cookie", auth_service.expired_cookie_header(bind_cookie)})
		resp.headers = headers[:]
		return resp
	}
	location := return_to
	if hop > 1 do location = strings.concatenate({return_to, "&" if strings.contains(return_to, "?") else "?", PREVIEW_HOP_PARAM, "=", fmt.tprintf("%d", hop)}, context.temp_allocator)
	return plain_response(302, "", {"Location", location}, {"Set-Cookie", auth_service.app_cookie_header(raw, max_age)}, {"Set-Cookie", auth_service.expired_cookie_header(bind_cookie)}, {"Set-Cookie", auth_service.preview_hop_cookie_header(hop)}, {"Cache-Control", "no-store"}, {"Referrer-Policy", "no-referrer"})
}
