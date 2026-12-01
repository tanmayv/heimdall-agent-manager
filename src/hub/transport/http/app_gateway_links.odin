package http

import "base:runtime"
import "core:crypto/sha2"
import "core:encoding/base64"
import "core:strings"
import "core:sync"
import "core:time"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import apps "odin_test:hub/service/apps"
import auth_service "odin_test:hub/service/auth"
import device_auth "odin_test:hub/service/device_auth"
import user_service "odin_test:hub/service/user"

// Secret links at the gateway (docs/app-links.md). The link is <app host>/__ninjy/link#<token>: a browser
// keeps what follows '#', and the page posts it. Requests then carry it in a host-only cookie, and every
// one of them asks the store again. Nothing here writes a token to a log, an answer or a header.

APP_LINK_PATH :: auth_service.APP_RESERVED_PATH + "link"
APP_LINK_COOKIE_MAX_AGE_S :: 30 * 24 * 3600 // the link decides; after this its holder opens it once more
APP_NOINDEX :: contracts.HTTP_Header{"X-Robots-Tag", "noindex, nofollow"}

// ── Limits ──

App_Link_Limits :: struct {
	per_link, per_ip:             int, // requests a minute
	failed_per_ip:                int, // unknown tokens a minute
	streams_per_link, streams_per_ip: int, // at once
}

APP_LINK_LIMITS :: App_Link_Limits{per_link = 3000, per_ip = 1200, failed_per_ip = 20, streams_per_link = 256, streams_per_ip = 128}
APP_LINK_LIMIT_KEYS_MAX :: 8192

// App_Link_Limiter counts in fixed one-minute windows, as the webhook ingress does. Keys are on the process
// heap. Beyond APP_LINK_LIMIT_KEYS_MAX new keys share one count, so a flood of addresses cannot grow it.
App_Link_Limiter :: struct {
	mutex:             sync.Mutex,
	limits:            App_Link_Limits, // zero is APP_LINK_LIMITS
	window:            i64,
	by_link, by_ip, failed, link_streams, ip_streams: map[string]int,
}

app_link_limiter_destroy :: proc(l: ^App_Link_Limiter) {
	for m in ([]^map[string]int{&l.by_link, &l.by_ip, &l.failed, &l.link_streams, &l.ip_streams}) {
		app_link_clear(m)
		delete(m^)
		m^ = nil
	}
}

@(private = "file")
app_link_clear :: proc(m: ^map[string]int) {
	for key in m^ do delete(key, runtime.heap_allocator())
	clear(m)
}

@(private = "file")
app_link_count :: proc(m: ^map[string]int, key: string) -> ^int {
	key := key if key != "" else "unknown"
	if m^ == nil do m^ = make(map[string]int, runtime.heap_allocator())
	if n, found := &m[key]; found do return n
	if len(m) >= APP_LINK_LIMIT_KEYS_MAX {
		key = "others"
		if n, found := &m[key]; found do return n
	}
	m[strings.clone(key, runtime.heap_allocator())] = 0
	return &m[key]
}

// app_link_lock takes the mutex, opens a new window when the minute changed, and returns the limits.
@(private = "file")
app_link_lock :: proc(l: ^App_Link_Limiter) -> App_Link_Limits {
	sync.mutex_lock(&l.mutex)
	if window := i64(time.tick_since(time.Tick{})) / i64(time.Minute); window != l.window {
		for m in ([]^map[string]int{&l.by_link, &l.by_ip, &l.failed}) do app_link_clear(m)
		l.window = window
	}
	return l.limits if l.limits != {} else APP_LINK_LIMITS
}

// app_link_admit_ip charges one request before its token is looked at.
@(private = "file")
app_link_admit_ip :: proc(l: ^App_Link_Limiter, ip: string) -> bool {
	limits := app_link_lock(l)
	defer sync.mutex_unlock(&l.mutex)
	if app_link_count(&l.failed, ip)^ >= limits.failed_per_ip do return false
	n := app_link_count(&l.by_ip, ip)
	if n^ >= limits.per_ip do return false
	n^ += 1
	return true
}

@(private = "file")
app_link_admit :: proc(l: ^App_Link_Limiter, link_id: string) -> bool {
	limits := app_link_lock(l)
	defer sync.mutex_unlock(&l.mutex)
	n := app_link_count(&l.by_link, link_id)
	if n^ >= limits.per_link do return false
	n^ += 1
	return true
}

@(private = "file")
app_link_failed :: proc(l: ^App_Link_Limiter, ip: string) {
	app_link_lock(l)
	defer sync.mutex_unlock(&l.mutex)
	app_link_count(&l.failed, ip)^ += 1
}

@(private)
app_link_stream_begin :: proc(l: ^App_Link_Limiter, link_id, ip: string) -> bool {
	limits := app_link_lock(l)
	defer sync.mutex_unlock(&l.mutex)
	if l.link_streams[link_id] >= limits.streams_per_link || l.ip_streams[ip] >= limits.streams_per_ip do return false
	app_link_stream_add(&l.link_streams, link_id, 1)
	app_link_stream_add(&l.ip_streams, ip, 1)
	return true
}

@(private)
app_link_stream_end :: proc(l: ^App_Link_Limiter, link_id, ip: string) {
	sync.mutex_lock(&l.mutex)
	defer sync.mutex_unlock(&l.mutex)
	app_link_stream_add(&l.link_streams, link_id, -1)
	app_link_stream_add(&l.ip_streams, ip, -1)
}

// A key goes with its last stream, so these maps are as large as the streams that are open.
@(private = "file")
app_link_stream_add :: proc(m: ^map[string]int, key: string, by: int) {
	if m^ == nil do m^ = make(map[string]int, runtime.heap_allocator())
	n, found := m[key]
	if !found {
		m[strings.clone(key, runtime.heap_allocator())] = by
		return
	}
	m[key] = n + by
	if n + by <= 0 {
		old, _ := delete_key(m, key)
		delete(old, runtime.heap_allocator())
	}
}

@(private)
app_link_limited :: proc() -> Response {
	return plain_response(429, "too many requests; try again in a minute", {"Cache-Control", "no-store"}, {"Retry-After", "60"}, {"Referrer-Policy", "no-referrer"}, APP_NOINDEX)
}

@(private = "file")
app_link_client :: proc(g: ^App_Gateway, req: Request) -> string {
	return device_auth.resolve_client_ip(req.remote_addr, header_value(req.headers, "X-Forwarded-For"), g.trusted_cidrs)
}

// ── Requests ──

@(private)
app_link_owner_active :: proc(g: ^App_Gateway, owner: domain.User_ID) -> bool {
	user, found, err := user_service.get_user(g.tunnels.auth.users, owner)
	return found && err.code == .None && user.status == .Active
}

// app_link_visit looks a token up within the limits. ok is false with the refusal for every other case;
// what is wrong with a token is never said.
@(private = "file")
app_link_visit :: proc(g: ^App_Gateway, req: Request, label, token, ip: string, enter: bool) -> (v: apps.Link_Visit, refused: Response, ok: bool) {
	if !app_link_admit_ip(&g.links, ip) do return {}, app_link_limited(), false
	err: domain.Domain_Error
	v, err = apps.visit(g.apps, label, token, enter, ip)
	if err.code != .None && err.code != .Forbidden do return v, respond_error(err, req.request_id), false
	// A token that once worked is no guess.
	if v.link_id == "" do app_link_failed(&g.links, ip)
	else if !app_link_admit(&g.links, string(v.link_id)) do return v, app_link_limited(), false
	if err.code != .None || !app_link_owner_active(g, v.owner) do return v, app_link_ended(req), false
	return v, {}, true
}

// app_link_ended is the one answer for a token that does not work. It ends the cookie, so the owner can
// sign in with the next request.
@(private = "file")
app_link_ended :: proc(req: Request) -> Response {
	resp := app_page(403, "Link ended", "This link no longer works. Ask who sent it for a new one.") if preview_is_navigation(req) else plain_response(403, apps.LINK_ENDED_MESSAGE, {"Cache-Control", "no-store"}, {"Referrer-Policy", "no-referrer"}, APP_NOINDEX)
	headers := make([dynamic]contracts.HTTP_Header, context.temp_allocator)
	append(&headers, ..resp.headers)
	append(&headers, contracts.HTTP_Header{"Set-Cookie", auth_service.expired_cookie_header(auth_service.APP_LINK_COOKIE)})
	resp.headers = headers[:]
	return resp
}

// app_link_decide is app_gateway_decide for a request with a link's cookie.
@(private)
app_link_decide :: proc(g: ^App_Gateway, req: Request, label, token: string) -> (viewer: App_Viewer, target: apps.Open_Target, refused: Response, ok: bool) {
	ip := app_link_client(g, req)
	v: apps.Link_Visit
	if v, refused, ok = app_link_visit(g, req, label, token, ip, false); !ok do return
	switch v.state {
	case .Open:
		// The relay reads the owner's bridge as the Hub itself.
		return {{kind = .Internal_User, user_id = string(v.owner)}, string(v.link_id), token, ip}, v.target, {}, true
	case .Starting, .Degraded: refused = app_page(503, "Not available", "This app does not answer right now. This page reloads by itself.", reload = true)
	case .Stopped, .Failed, .Not_Exposed: refused = app_page(503, "Not available", "This app is not running.")
	}
	return {}, {}, refused, false
}

// app_link_same_origin gives the app back the Origin of its own page's requests. They come with
// "Origin: null", because the gateway tells the browser to send no referrer; that the page is the app's
// own is in Sec-Fetch-Site, which no page can set.
@(private)
app_link_same_origin :: proc(g: ^App_Gateway, req: ^Request, label: string) {
	if !ascii_equal_fold(header_value(req.headers, "Sec-Fetch-Site"), "same-origin") do return
	for &h in req.headers {
		if !ascii_equal_fold(h.name, "Origin") || h.value != "null" do continue
		headers := make([]contracts.HTTP_Header, len(req.headers), context.temp_allocator)
		copy(headers, req.headers)
		for &own in headers do if ascii_equal_fold(own.name, "Origin") do own.value = domain.app_origin(g.hosts, label)
		req.headers = headers
		return
	}
}

// POST <app host>/__ninjy/link, the token as the whole body. From the page below only.
@(private)
app_link_enter :: proc(g: ^App_Gateway, req: Request, label: string) -> Response {
	if allowed, _ := csrf_decide(req.method, req.headers, domain.app_origin(g.hosts, label), false); !allowed {
		return plain_response(403, "requests from another site are not accepted", {"Cache-Control", "no-store"})
	}
	token := strings.trim_space(req.body)
	_, refused, ok := app_link_visit(g, req, label, token, app_link_client(g, req), true)
	if !ok do return refused
	return plain_response(204, "", {"Set-Cookie", auth_service.app_link_cookie_header(token, APP_LINK_COOKIE_MAX_AGE_S)}, {"Cache-Control", "no-store"}, {"Referrer-Policy", "no-referrer"}, APP_NOINDEX)
}

// The token leaves the address bar and the history before anything is sent. fetch, not a form: with
// no-referrer a browser sends a form's Origin as null, and the gateway wants the real one.
@(private = "file")
APP_LINK_SCRIPT :: `(function(){var m=document.getElementById("m"),t=location.hash.slice(1);history.replaceState(null,"",location.pathname);function end(s){m.textContent=s}if(!t){end("This link is not complete.");return}fetch("/__ninjy/link",{method:"POST",body:t,headers:{"Content-Type":"text/plain"},credentials:"same-origin",cache:"no-store",redirect:"error"}).then(function(r){if(r.status===204)location.replace("/");else if(r.status===429)end("Too many requests. Try again in a minute.");else end("This link no longer works. Ask who sent it for a new one.")},function(){end("The app could not be reached. Try again.")})})()`

// GET <app host>/__ninjy/link. The same for every app and token; opening it uses nothing up.
@(private)
app_link_page :: proc() -> Response {
	h: sha2.Context_256
	digest: [32]byte
	sha2.init_256(&h)
	sha2.update(&h, transmute([]byte)string(APP_LINK_SCRIPT))
	sha2.final(&h, digest[:])
	hash, _ := base64.encode(digest[:], allocator = context.temp_allocator)
	policy := strings.concatenate({"default-src 'none'; style-src 'unsafe-inline'; connect-src 'self'; script-src 'sha256-", hash, "'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'"}, context.temp_allocator)
	body := strings.concatenate({
		"<!doctype html><html lang=\"en\"><head><meta charset=\"utf-8\"><meta name=\"viewport\" content=\"width=device-width,initial-scale=1\"><meta name=\"robots\" content=\"noindex\"><title>Opening</title>",
		"<style>:root{color-scheme:light dark}body{font:16px system-ui,sans-serif;margin:20vh auto;max-width:28rem;padding:0 16px}</style></head>",
		"<body><p id=\"m\" role=\"status\">Opening the app.</p><noscript><p>This link needs JavaScript.</p></noscript><script>", APP_LINK_SCRIPT, "</script></body></html>",
	}, context.temp_allocator)
	headers := make([]contracts.HTTP_Header, 4, context.temp_allocator)
	headers[0], headers[1], headers[2], headers[3] = {"Cache-Control", "no-store"}, {"Referrer-Policy", "no-referrer"}, APP_NOINDEX, {"Content-Security-Policy", policy}
	return {status = 200, content_type = "text/html; charset=utf-8", body = body, headers = headers}
}
