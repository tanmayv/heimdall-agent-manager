#+private file
package http

import "base:runtime"
import base64 "core:encoding/base64"
import "core:encoding/json"
import "core:fmt"
import "core:net"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import sqlite "odin_test:hub/repository/sqlite"
import apps "odin_test:hub/service/apps"
import bridge_runtime "odin_test:hub/service/bridge_runtime"
import auth_service "odin_test:hub/service/auth"
import project_service "odin_test:hub/service/project"
import shells "odin_test:hub/service/shell_session"

// The app gateway through handle_client, with real sign-in and stored apps and a simulated bridge.

SHA :: "0123456789abcdef0123456789abcdef01234567"
HUB :: "https://hub.example.com"

Gate :: struct {
	wire:         ^wire_fixture,
	impl:         sqlite.App_Repo_SQLite,
	repos:        iface.Repositories,
	factory_impl: sqlite.SQLite_Unit_Of_Work_Factory,
	factory:      iface.Unit_Of_Work_Factory,
	svc:          apps.Service,
	tunnel_svc:   shells.Shell_Session_Service,
	tunnels:      Shell_Session_Stream_Handlers,
	gateway:      App_Gateway,
	router:       Router,
	config:       Server_Config,
	owner:        domain.User_ID,
	label, other: string, // the prod hosts of two apps
	host:         string,
	origin:       string,
	run:          domain.App_Run,
	process:      domain.App_Process,
	hub_calls:    int,
	apps_off:     bool,

	mu:           sync.Mutex,
	commands:     [dynamic]string, // process heap
}

clean :: proc(t: ^testing.T, err: domain.Domain_Error, loc := #caller_location) {
	testing.expectf(t, err.code == .None, "%v %s", err.code, err.message, loc = loc)
}

open_gate :: proc(t: ^testing.T, g: ^Gate) {
	g.wire = wire_setup(t, "gateway")
	g.owner = g.wire.owner
	g.repos.apps = sqlite.new_app_repository(&g.impl, &g.wire.conn)
	g.factory = sqlite.new_unit_of_work_factory(&g.factory_impl, &g.wire.conn, &g.repos)
	g.svc = {factory = &g.factory, clock = &g.wire.clock, ids = &g.wire.ids, enabled_ctx = g, enabled = proc(ctx: rawptr, owner: domain.User_ID) -> bool {return !(^Gate)(ctx).apps_off}}
	sink := project_service.Bridge_Command_Sink{ctx = g, send_runtime_command = proc(ctx: rawptr, command: project_service.Runtime_Command) -> (bool, domain.Domain_Error) {
		g := (^Gate)(ctx)
		sync.mutex_guard(&g.mu)
		append(&g.commands, strings.clone(command.body_json, runtime.heap_allocator()))
		return true, {}
	}}
	g.commands = make([dynamic]string, runtime.heap_allocator())
	{
		context.allocator = runtime.heap_allocator()
		g.tunnel_svc = shells.new_shell_session_service(repo = nil, bridge_command_sink = sink)
	}
	g.tunnels = {auth = &g.wire.auth_svc, shell_sessions = &g.tunnel_svc, bridge_command_sink = sink, bridges = &g.wire.br_svc, ui_origin = HUB}
	hosts := domain.App_Hosts{suffix = "-app.example.com"}
	g.gateway = {apps = &g.svc, tunnels = &g.tunnels, hosts = hosts, recheck = 50 * time.Millisecond}
	g.router = new_router()
	hub_route :: proc(ctx: rawptr, req: Request) -> Response {
		(^int)(ctx)^ += 1
		return Response{status = 200, content_type = "text/plain", body = "hub-secret"}
	}
	router_add(&g.router, "GET", "/api/v1/me", &g.hub_calls, hub_route)
	router_add(&g.router, "POST", "/api/v1/me", &g.hub_calls, hub_route)
	router_add(&g.router, "GET", APP_AUTH_START_PATH, rawptr(&g.gateway), app_auth_start_handler)
	g.config = {ui_origin = HUB, preview_origin = "https://preview.example.com", preview_ctx = &g.hub_calls, preview_handler = proc(ctx: rawptr, req: Request, client: net.TCP_Socket) {
		(^int)(ctx)^ += 1
		write_http_response(client, Response{status = 200, body = "preview"})
	}, app_hosts = hosts, app_gateway = &g.gateway}

	testing.expect(t, sqlite.exec(&g.wire.conn, strings.concatenate({"INSERT INTO projects(project_id,owner_user_id,name,slug,default_path,created_at,updated_at) VALUES ('prj','", string(g.owner), "','A','a','/a','t','t');"})))
	auth := contracts.Auth_Context{kind = .Session, user_id = string(g.owner)}
	labels: [2]string
	for slug, i in ([]string{"photos", "notes"}) {
		app, err := apps.create_app(&g.svc, auth, {"prj", slug, "", strings.concatenate({".ninjy/apps/", slug, ".json"}), "branch", "main"})
		clean(t, err)
		_, env, env_err := apps.find_env(&g.svc, auth, slug, "prod")
		clean(t, env_err)
		labels[i] = env.url_label
		if i == 0 do seed_run(t, g, app, env)
	}
	g.label, g.other = labels[0], labels[1]
	g.host = strings.concatenate({g.label, "-app.example.com"})
	g.origin = strings.concatenate({"https://", g.host})
}

// seed_run stores a healthy run, as the reconciler would.
seed_run :: proc(t: ^testing.T, g: ^Gate, app: domain.App, env: domain.App_Env) {
	uow, began, _ := iface.unit_of_work_begin(&g.factory)
	testing.expect(t, began)
	r := &uow.repos.apps
	_, version_err := r.version_create(r.ctx, {version_id = "v1", app_id = app.app_id, owner_user_id = g.owner, source_ref = "main", commit_sha = SHA, manifest_hash = "h", created_at = "2026-12-01T10:00:00Z"})
	clean(t, version_err)
	clean(t, r.package_put(r.ctx, {app.app_id, g.owner, SHA, "h", `{"processes":[{"name":"web","role":"web","port":"http","expose":true}],"scripts":[]}`, "2026-12-01T10:00:00Z"}))
	g.run = {
		run_id = "run1", app_id = app.app_id, env_id = env.env_id, owner_user_id = g.owner, version_id = "v1", source = .Published, commit_sha = SHA,
		status = .Preparing, inputs_json = "{}", desired = .Running, bridge_id = domain.Bridge_ID(g.wire.bridge_pin), started_by = {.User, string(g.owner)}, created_at = "2026-12-01T10:00:00Z",
	}
	clean(t, r.run_create(r.ctx, g.run))
	g.run.status, g.run.started_at = .Running, "2026-12-01T10:00:00Z"
	clean(t, r.run_update(r.ctx, g.run))
	g.process = {process_id = "p1", run_id = "run1", owner_user_id = g.owner, name = "web", role = "web", bridge_id = g.run.bridge_id, session_id = "sh_app", status = .Pending}
	clean(t, r.process_create(r.ctx, g.process))
	g.process.status, g.process.generation, g.process.started_at = .Running, 1, "2026-12-01T10:00:00Z"
	clean(t, r.process_update(r.ctx, g.process))
	clean(t, r.endpoint_put(r.ctx, {"p1", "run1", g.owner, "web", g.run.bridge_id, .HTTP, 4001, 1, "2026-12-01T10:00:00Z", .Ready}))
	committed, _ := iface.unit_of_work_commit(&uow)
	testing.expect(t, committed)
}

// change stores the run and the process as the test left them.
change :: proc(t: ^testing.T, g: ^Gate) {
	uow, _, _ := iface.unit_of_work_begin(&g.factory)
	r := &uow.repos.apps
	clean(t, r.run_update(r.ctx, g.run))
	clean(t, r.process_update(r.ctx, g.process))
	committed, _ := iface.unit_of_work_commit(&uow)
	testing.expect(t, committed)
}

close_gate :: proc(g: ^Gate) {
	{
		context.allocator = runtime.heap_allocator()
		shells.shell_session_service_free(&g.tunnel_svc)
	}
	for c in g.commands do delete(c, runtime.heap_allocator())
	delete(g.commands)
	apps.service_destroy(&g.svc)
	app_link_limiter_destroy(&g.gateway.links)
	router_free(&g.router)
	wire_teardown(g.wire)
}

sent :: proc(g: ^Gate, kind: string) -> (n: int, last: string) {
	sync.mutex_guard(&g.mu)
	needle := fmt.tprintf("\"type\":\"%s\"", kind)
	for c in g.commands do if strings.contains(c, needle) do n, last = n + 1, strings.clone(c, context.temp_allocator)
	return
}

// Call is one request on its own connection.
Call :: struct {
	g:        ^Gate,
	client:   net.TCP_Socket,
	server:   net.TCP_Socket,
	source:   net.Endpoint,
	worker:   ^thread.Thread,
	opened:   int, // tunnels before it
	finished: bool,
}

begin :: proc(t: ^testing.T, g: ^Gate, head: string) -> ^Call {
	c := new(Call, runtime.heap_allocator())
	c.g = g
	c.opened, _ = sent(g, "tunnel_open")
	listener, _ := net.listen_tcp(net.Endpoint{net.IP4_Loopback, 0})
	endpoint, _ := net.bound_endpoint(listener)
	c.client, _ = net.dial_tcp(endpoint)
	c.server, c.source, _ = net.accept_tcp(listener)
	net.close(listener)
	_ = net.set_option(c.client, .Receive_Timeout, 5 * time.Second)
	_, send_err := net.send_tcp(c.client, transmute([]byte)head)
	testing.expect(t, send_err == nil)
	context.allocator = runtime.heap_allocator()
	c.worker = thread.create_and_start_with_data(c, proc(data: rawptr) {
		c := (^Call)(data)
		handle_client(c.server, c.source, &c.g.router, c.g.config)
		sync.atomic_store(&c.finished, true)
	})
	return c
}

// finish reads the answer until the Hub closes the connection.
finish :: proc(c: ^Call) -> string {
	out := make([dynamic]byte, context.temp_allocator)
	buf: [4096]byte
	for {
		n, err := net.recv_tcp(c.client, buf[:])
		if err != nil || n <= 0 do break
		append(&out, ..buf[:n])
	}
	net.close(c.client)
	thread.join(c.worker)
	thread.destroy(c.worker)
	free(c, runtime.heap_allocator())
	return string(out[:])
}

// stream waits for the tunnel of a call and returns its id.
stream :: proc(t: ^testing.T, c: ^Call, loc := #caller_location) -> string {
	for _ in 0 ..< 500 {
		if n, last := sent(c.g, "tunnel_open"); n > c.opened {
			id := json_string(last, "stream_id")
			testing.expect(t, strings.contains(last, `"session_id":"sh_app"`), loc = loc)
			return id
		}
		time.sleep(5 * time.Millisecond)
	}
	testing.expect(t, false, "no tunnel was opened", loc = loc)
	return ""
}

request :: proc(method, target, host: string, headers: ..string) -> string {
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&b, "%s %s HTTP/1.1\r\nHost: %s\r\n", method, target, host)
	for h in headers {
		strings.write_string(&b, h)
		strings.write_string(&b, "\r\n")
	}
	strings.write_string(&b, "\r\n")
	return strings.to_string(b)
}

ask :: proc(t: ^testing.T, g: ^Gate, method, target, host: string, headers: ..string) -> string {
	return finish(begin(t, g, request(method, target, host, ..headers)))
}

expect_status :: proc(t: ^testing.T, answer: string, status: int, loc := #caller_location) {
	testing.expectf(t, strings.has_prefix(answer, fmt.tprintf("HTTP/1.1 %d ", status)), "wanted %d: %s", status, answer, loc = loc)
}

header_in :: proc(answer, name: string, prefix := "") -> string {
	head := answer
	for line in strings.split_lines_iterator(&head) {
		if line == "" do break
		key, _, value := strings.partition(line, ": ")
		if strings.equal_fold(key, name) && strings.has_prefix(value, prefix) do return value
	}
	return ""
}

NAVIGATE :: "Sec-Fetch-Mode: navigate"

// sign_in follows the whole flow and returns the Cookie header of the app host.
sign_in :: proc(t: ^testing.T, g: ^Gate, host: string, session: contracts.HTTP_Header) -> string {
	bounce := ask(t, g, "GET", "/page?x=1", host, NAVIGATE)
	expect_status(t, bounce, 302)
	location := header_in(bounce, "Location")
	testing.expect(t, strings.has_prefix(location, HUB + "/api/v1/app-auth/start?app="), location)
	bind, _, _ := strings.partition(header_in(bounce, "Set-Cookie"), ";")
	start := ask(t, g, "GET", location[len(HUB):], "hub.example.com", strings.concatenate({"Cookie: ", session.value}))
	expect_status(t, start, 302)
	back := header_in(start, "Location")
	prefix := strings.concatenate({"https://", host})
	testing.expect(t, strings.has_prefix(back, strings.concatenate({prefix, "/__ninjy/auth?ticket="})), back)
	testing.expect_value(t, header_in(start, "Referrer-Policy"), "no-referrer")
	// Only the browser that started may redeem, and only once.
	redeemed := ask(t, g, "GET", back[len(prefix):], host, strings.concatenate({"Cookie: ", bind}))
	expect_status(t, redeemed, 302)
	testing.expect_value(t, header_in(redeemed, "Location"), "/page?x=1")
	set := header_in(redeemed, "Set-Cookie", "__Host-heimdall_app=")
	testing.expect(t, strings.contains(set, "; Path=/; Secure; HttpOnly; SameSite=Lax") && !strings.contains(strings.to_lower(set), "domain"), set)
	expect_status(t, ask(t, g, "GET", back[len(prefix):], host, strings.concatenate({"Cookie: ", bind})), 403)
	cookie, _, _ := strings.partition(set, ";")
	return strings.concatenate({"Cookie: ", cookie})
}

@(test)
test_app_gateway_dispatch_and_sign_in :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	g: Gate
	open_gate(t, &g)
	defer close_gate(&g)

	// Nothing of the Hub on any app host, whatever the method; unknown and wrong hosts are 404.
	bad_hosts := []string{"unknwn22-app.example.com", "www-app.example.com", "-app.example.com", strings.concatenate({g.host, ":8443"}), strings.concatenate({g.host, "."}), strings.concatenate({"x.", g.host})}
	for host in bad_hosts {
		for method in ([]string{"GET", "POST", "OPTIONS"}) {
			answer := ask(t, &g, method, "/api/v1/me", host, NAVIGATE)
			expect_status(t, answer, 404)
		}
		expect_status(t, ask(t, &g, "GET", "/api/v1/me", host, "Upgrade: websocket", "Connection: Upgrade"), 404)
	}
	for method in ([]string{"GET", "OPTIONS"}) do expect_status(t, ask(t, &g, method, "/api/v1/me", g.host), 401)
	expect_status(t, ask(t, &g, "GET", "/__ninjy/other", g.host, NAVIGATE), 404)
	testing.expect_value(t, g.hub_calls, 0)

	owner := g.wire.user_headers[0]
	cookie := sign_in(t, &g, g.host, owner)
	// The Hub's own session is no sign-in here, and the app cookie none at another app or the Hub.
	expect_status(t, ask(t, &g, "GET", "/", g.host, strings.concatenate({"Cookie: ", owner.value})), 401)
	other_host := strings.concatenate({g.other, "-app.example.com"})
	expect_status(t, ask(t, &g, "GET", "/", other_host, cookie), 401)
	expect_status(t, ask(t, &g, "GET", "/", g.host, strings.concatenate({strings.trim_suffix(cookie, " "), "x"})), 401)

	// A ticket works on its own host only.
	bounce := ask(t, &g, "GET", "/", g.host, NAVIGATE)
	bind, _, _ := strings.partition(header_in(bounce, "Set-Cookie"), ";")
	start := ask(t, &g, "GET", header_in(bounce, "Location")[len(HUB):], "hub.example.com", strings.concatenate({"Cookie: ", owner.value}))
	_, _, path := strings.partition(header_in(start, "Location"), ".example.com")
	stolen := ask(t, &g, "GET", path, other_host, strings.concatenate({"Cookie: ", bind}))
	expect_status(t, stolen, 403)
	testing.expect(t, header_in(stolen, "Set-Cookie", "__Host-heimdall_app=") == "")

	// Another user gets no ticket, and the same answer as for no app.
	stranger := http_test_login(t, &g.wire.auth_svc, "gateway_stranger")[0]
	refused := ask(t, &g, "GET", header_in(bounce, "Location")[len(HUB):], "hub.example.com", strings.concatenate({"Cookie: ", stranger.value}))
	expect_status(t, refused, 404)
	missing_path, _ := strings.replace_all(header_in(bounce, "Location")[len(HUB):], g.label, "abcdefgh")
	missing := ask(t, &g, "GET", missing_path, "hub.example.com", strings.concatenate({"Cookie: ", stranger.value}))
	expect_status(t, missing, 404)
	_, _, refused_body := strings.partition(refused, "\r\n\r\n")
	_, _, missing_body := strings.partition(missing, "\r\n\r\n")
	testing.expect_value(t, refused_body, missing_body)
	// Even with a session for this host.
	principal, _, _ := auth_service.resolve_auth(&g.wire.auth_svc, {headers = {stranger}})
	id, value, _ := auth_service.preview_bind_new(&g.wire.auth_svc)
	ticket, mint := auth_service.app_ticket_mint(&g.wire.auth_svc, principal, g.label, "/", auth_service.sha256_hex(value), id)
	clean(t, mint)
	raw, _, _, _, _, _, redeemed := auth_service.preview_ticket_redeem(&g.wire.auth_svc, ticket, {{"Cookie", strings.concatenate({auth_service.preview_bind_cookie_name(id), "=", value})}}, g.label)
	testing.expect(t, redeemed)
	stranger_cookie := strings.concatenate({"Cookie: __Host-heimdall_app=", raw})
	expect_status(t, ask(t, &g, "GET", "/", g.host, stranger_cookie, NAVIGATE), 404)
	expect_status(t, ask(t, &g, "GET", "/", g.host, stranger_cookie, "Upgrade: websocket", "Connection: Upgrade", strings.concatenate({"Origin: ", g.origin})), 404)
	// An app session opens no preview.
	_, preview_ok, _ := auth_service.resolve_preview_auth(&g.wire.auth_svc, {{"Cookie", strings.concatenate({"__Host-heimdall_preview=", raw})}})
	testing.expect(t, !preview_ok)

	// Return paths stay on the app host and off the gateway's own paths.
	for bad in ([]string{"//evil.org", "/__ninjy/auth?ticket=x", "https://evil.org", "/%2fevil.org\\"}) do testing.expect(t, !auth_service.app_return_to_ok(bad), bad)
	// A label that is no app of anyone never signs in.
	n, _ := sent(&g, "tunnel_open")
	testing.expect_value(t, n, 0)
	g.apps_off = true
	expect_status(t, ask(t, &g, "GET", "/", g.host, cookie, NAVIGATE), 404)
}

@(test)
test_app_gateway_pages_start_nothing :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	g: Gate
	open_gate(t, &g)
	defer close_gate(&g)
	cookie := sign_in(t, &g, g.host, g.wire.user_headers[0])
	page :: proc(t: ^testing.T, g: ^Gate, cookie, host, title: string, reload: bool, loc := #caller_location) {
		answer := ask(t, g, "GET", "/", host, cookie, NAVIGATE)
		expect_status(t, answer, 503, loc)
		testing.expectf(t, strings.contains(answer, fmt.tprintf("<h1>%s</h1>", title)) && strings.contains(answer, "http-equiv=\"refresh\"") == reload, "%s: %s", title, answer, loc = loc)
	}
	g.run.status = .Starting
	change(t, &g)
	page(t, &g, cookie, g.host, "Starting", true)
	g.run.status, g.process.unhealthy_since = .Degraded, "2026-12-01T10:01:00Z"
	change(t, &g)
	page(t, &g, cookie, g.host, "Not available", true)
	g.run.status, g.run.desired, g.run.finished_at = .Stopped, .Running, "2026-12-01T10:02:00Z"
	change(t, &g)
	page(t, &g, cookie, g.host, "Stopped", false)
	g.run.status = .Failed
	change(t, &g)
	page(t, &g, cookie, g.host, "Failed", false)
	// An app that never ran.
	other_host := strings.concatenate({g.other, "-app.example.com"})
	page(t, &g, sign_in(t, &g, other_host, g.wire.user_headers[0]), other_host, "Stopped", false)
	uow, _, _ := iface.unit_of_work_begin(&g.factory)
	open, _ := uow.repos.apps.run_list_open(uow.repos.apps.ctx, 10)
	iface.unit_of_work_rollback(&uow)
	opened, _ := sent(&g, "tunnel_open")
	testing.expect(t, len(open) == 0 && opened == 0)
}

@(test)
test_app_gateway_relay_headers :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	g: Gate
	open_gate(t, &g)
	defer close_gate(&g)
	cookie := sign_in(t, &g, g.host, g.wire.user_headers[0])
	c := begin(t, &g, request("GET", "/data?port=9999&__heimdall_hop=1", g.host,
		strings.concatenate({cookie, "; __Host-heimdall_session=s1; __Host-heimdall_preview=s2; heimdall_x=s3; authentik_session=s4; own=kept"}),
		"X-Authentik-Username: root", "X-Forwarded-User: root", "Remote-User: root", "X-Forwarded-For: 9.9.9.9", "X-Forwarded-Host: evil", "X-Heimdall-Instance-Token: hit_x", "X-Heimdall-Device-Sig: sig",
		"Authorization: Bearer app-own"))
	id := stream(t, c)
	shells.shell_session_tunnel_deliver(&g.tunnel_svc, id, transmute([]byte)string("HTTP/1.1 200 OK\r\nSet-Cookie: a=1; Domain=.example.com; Path=/x; HttpOnly\r\nSet-Cookie: b=2; domain = example.com\r\nSet-Cookie: __Host-heimdall_app=forged; Path=/; Secure\r\nSet-Cookie: authentik_session=forged\r\nClear-Site-Data: \"cookies\"\r\nContent-Security-Policy: default-src 'self'\r\nLocation: http://127.0.0.1:4001/next\r\nContent-Length: 2\r\n\r\nok"))
	shells.shell_session_tunnel_close_stream(&g.tunnel_svc, id)
	answer := finish(c)
	expect_status(t, answer, 200)
	for want in ([]string{"Set-Cookie: a=1; Path=/x; HttpOnly\r\n", "Set-Cookie: b=2\r\n", "Location: /next\r\n", "Content-Security-Policy: default-src 'self'\r\n", "Content-Security-Policy: frame-ancestors 'self' https://hub.example.com\r\n", "\r\n\r\nok"}) {
		testing.expectf(t, strings.contains(answer, want), "missing %q in %s", want, answer)
	}
	lower := strings.to_lower(answer)
	for never in ([]string{"domain", "forged", "clear-site-data"}) do testing.expectf(t, !strings.contains(lower, never), "%s in %s", never, answer)

	_, data := sent(&g, "tunnel_data")
	bytes, _ := base64.decode(json_string(data, "data_b64"))
	upstream := string(bytes)
	// Nothing carries a header past the list of allowed ones.
	before, _ := sent(&g, "tunnel_open")
	for bad in ([]string{
		request("GET", "/x\nX-Authentik-Username:root", g.host, cookie), request("GET", "/x", g.host, cookie, "Accept: a\rX-Authentik-Username: root"),
		request("GET", "/x", g.host, cookie, "Content-Length: 0", "Content-Length: 5"), request("GET", "/x", g.host, cookie, "Content-Length: -5"),
	}) {
		expect_status(t, finish(begin(t, &g, bad)), 400)
	}
	after, _ := sent(&g, "tunnel_open")
	testing.expect_value(t, after, before)
	piped := begin(t, &g, strings.concatenate({request("GET", "/x", g.host, cookie), request("GET", "/y", g.host, "X-Authentik-Username: root")}))
	piped_id := stream(t, piped)
	shells.shell_session_tunnel_close_stream(&g.tunnel_svc, piped_id)
	_ = finish(piped)
	_, piped_data := sent(&g, "tunnel_data")
	piped_bytes, _ := base64.decode(json_string(piped_data, "data_b64"))
	testing.expect(t, strings.has_prefix(string(piped_bytes), "GET /x ") && !strings.contains(string(piped_bytes), "/y"))

	// The port is the stored one.
	// An app host is its own browser origin: its vault device signature is the app's (app_gateway_forward_context).
	device_sig := "X-Heimdall-Device-Sig: sig\r\n"
	for want in ([]string{"GET /data?port=9999 HTTP/1.1\r\n", "Host: 127.0.0.1:4001\r\n", "Cookie: own=kept\r\n", "Authorization: Bearer app-own\r\n", device_sig, strings.concatenate({"X-Forwarded-Host: ", g.host, "\r\n"})}) {
		testing.expectf(t, strings.contains(upstream, want), "missing %q in %s", want, upstream)
	}
	lower, _ = strings.replace_all(strings.to_lower(upstream), strings.to_lower(device_sig), "")
	for never in ([]string{"heimdall", "authentik", "root", "9.9.9.9", "evil", "hit_x"}) do testing.expectf(t, !strings.contains(lower, never), "%s in %s", never, upstream)
}

@(test)
test_app_gateway_streams_end :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	End :: enum {Stop, Logout, Apps_Off, Restart}
	for end in End {
		for websocket in ([]bool{false, true}) {
			g: Gate
			open_gate(t, &g)
			defer close_gate(&g)
			cookie := sign_in(t, &g, g.host, g.wire.user_headers[0])
			head := request("GET", "/live", g.host, cookie)
			if websocket do head = request("GET", "/live", g.host, cookie, "Upgrade: websocket", "Connection: Upgrade", "Sec-WebSocket-Key: k", strings.concatenate({"Origin: ", g.origin}))
			c := begin(t, &g, head)
			id := stream(t, c)
			shells.shell_session_tunnel_deliver(&g.tunnel_svc, id, transmute([]byte)string("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\n\r\n" if websocket else "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n\r\ndata: 1\n\n"))
			// It stays while nothing changes.
			time.sleep(200 * time.Millisecond)
			testing.expectf(t, !sync.atomic_load(&c.finished), "%v websocket=%v ended early", end, websocket)
			if websocket {
				_, _ = net.send_tcp(c.client, transmute([]byte)string("frame"))
			}
			switch end {
			case .Stop:
				clean(t, apps.stop_app(&g.svc, {kind = .Session, user_id = string(g.owner)}, g.run.env_id))
			case .Logout:
				_, _, _, _, err := auth_service.web_logout_ring(&g.wire.auth_svc, g.wire.user_headers, string(g.owner), true)
				clean(t, err)
			case .Apps_Off:
				g.apps_off = true
			case .Restart:
				g.process.generation = 2
				change(t, &g)
			}
			answer := finish(c)
			expect_status(t, answer, 101 if websocket else 200)
			_, closed := sent(&g, "tunnel_close")
			testing.expectf(t, strings.contains(closed, "auth_revoked"), "%v websocket=%v: %s", end, websocket, closed)
			if end == .Logout do expect_status(t, ask(t, &g, "GET", "/", g.host, cookie), 401)
		}
	}
}

// An app is same-site with the Hub, so a browser sends the viewer's Hub cookie along. Every request below
// has it, and none may act, stream or be readable.
@(test)
test_app_origin_cannot_use_the_hub :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	g: Gate
	open_gate(t, &g)
	defer close_gate(&g)
	cookie := strings.concatenate({"Cookie: ", g.wire.user_headers[0].value})
	from_app := strings.concatenate({"Origin: ", g.origin})
	same_site :: "Sec-Fetch-Site: same-site"
	// Mutating, with and without the browser's metadata, and as a form post.
	for headers in ([][]string{{from_app}, {from_app, same_site, "Sec-Fetch-Mode: cors"}, {from_app, same_site, NAVIGATE, "Content-Type: application/x-www-form-urlencoded"}, {same_site}, {}, {"Origin: null", same_site}}) {
		all := make([dynamic]string)
		append(&all, cookie)
		append(&all, ..headers)
		expect_status(t, ask(t, &g, "POST", "/api/v1/me", "hub.example.com", ..all[:]), 403)
	}
	// A WebSocket.
	expect_status(t, ask(t, &g, "GET", "/api/v1/me", "hub.example.com", cookie, from_app, "Upgrade: websocket", "Connection: Upgrade"), 403)
	expect_status(t, ask(t, &g, "GET", "/api/v1/me", "hub.example.com", cookie, from_app, same_site, "Upgrade: websocket", "Connection: Upgrade", "Sec-WebSocket-Protocol: x"), 403)
	// Reading: refused before any route, and a preflight grants nothing.
	read := ask(t, &g, "GET", "/api/v1/me", "hub.example.com", cookie, from_app, same_site, "Sec-Fetch-Mode: cors")
	expect_status(t, read, 403)
	preflight := ask(t, &g, "OPTIONS", "/api/v1/me", "hub.example.com", from_app, "Access-Control-Request-Method: POST", "Access-Control-Request-Headers: authorization")
	expect_status(t, preflight, 403)
	testing.expect_value(t, g.hub_calls, 0)
	// Without an Origin (an image or script tag) the browser hides the answer: nothing allows credentials.
	tag := ask(t, &g, "GET", "/api/v1/me", "hub.example.com", cookie, same_site, "Sec-Fetch-Mode: no-cors")
	testing.expect(t, header_in(tag, "Access-Control-Allow-Credentials") == "" && header_in(tag, "Access-Control-Allow-Origin") != g.origin)
	// The preview host, and app hosts no app has, are refused the same way.
	g.hub_calls = 0
	expect_status(t, ask(t, &g, "POST", "/p/sh_1/", "preview.example.com", from_app), 403)
	expect_status(t, ask(t, &g, "GET", "/p/sh_1/", "preview.example.com", from_app, "Upgrade: websocket", "Connection: Upgrade"), 403)
	expect_status(t, ask(t, &g, "POST", "/api/v1/me", "hub.example.com", cookie, "Origin: https://x-app.example.com"), 403)
	testing.expect_value(t, g.hub_calls, 0)
	// The Hub's own page still works, and so do previews.
	expect_status(t, ask(t, &g, "POST", "/api/v1/me", "hub.example.com", cookie, "Origin: " + HUB, "Sec-Fetch-Site: same-origin"), 200)
	expect_status(t, ask(t, &g, "GET", "/p/sh_1/", "preview.example.com", same_site, NAVIGATE), 200)
	testing.expect_value(t, g.hub_calls, 2)
}

// Another app, a preview or another site cannot use the viewer's cookie on an app host either.
@(test)
test_app_gateway_refuses_other_sites :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	g: Gate
	open_gate(t, &g)
	defer close_gate(&g)
	cookie := sign_in(t, &g, g.host, g.wire.user_headers[0])
	other := strings.concatenate({"Origin: https://", g.other, "-app.example.com"})
	same_site :: "Sec-Fetch-Site: same-site"
	expect_status(t, ask(t, &g, "POST", "/x", g.host, cookie, other), 403)
	expect_status(t, ask(t, &g, "POST", "/x", g.host, cookie, "Origin: " + HUB, same_site), 403)
	expect_status(t, ask(t, &g, "POST", "/x", g.host, cookie), 403)
	expect_status(t, ask(t, &g, "GET", "/x", g.host, cookie, other, "Upgrade: websocket", "Connection: Upgrade"), 403)
	expect_status(t, ask(t, &g, "GET", "/x", g.host, cookie, "Upgrade: websocket", "Connection: Upgrade"), 403)
	expect_status(t, ask(t, &g, "GET", "/x", g.host, cookie, same_site, "Sec-Fetch-Mode: no-cors"), 403)
	expect_status(t, ask(t, &g, "GET", "/x", g.host, cookie, "Sec-Fetch-Site: cross-site", "Sec-Fetch-Mode: cors", other), 403)
	opened, _ := sent(&g, "tunnel_open")
	testing.expect_value(t, opened, 0)
	// Its own pages and a link to it are fine.
	for headers in ([][]string{{strings.concatenate({"Origin: ", g.origin}), "Sec-Fetch-Site: same-origin"}, {same_site, NAVIGATE}}) {
		c := begin(t, &g, request("POST" if len(headers[0]) > 30 else "GET", "/x", g.host, cookie, headers[0], headers[1]))
		id := stream(t, c)
		shells.shell_session_tunnel_deliver(&g.tunnel_svc, id, transmute([]byte)string("HTTP/1.1 204 No Content\r\n\r\n"))
		shells.shell_session_tunnel_close_stream(&g.tunnel_svc, id)
		expect_status(t, finish(c), 204)
	}
}

// ── Secret links ──

LINK_OWNER :: proc(g: ^Gate) -> contracts.Auth_Context {return {kind = .Session, user_id = string(g.owner)}}

make_link :: proc(t: ^testing.T, g: ^Gate, hours := 0) -> (id: domain.App_Link_ID, token: string) {
	link, label, secret, err := apps.create_link(&g.svc, LINK_OWNER(g), "photos", "prod", hours)
	clean(t, err)
	testing.expect_value(t, label, g.label)
	return link.link_id, secret
}

post_link :: proc(t: ^testing.T, g: ^Gate, token, host: string, headers: ..string) -> string {
	all := make([dynamic]string)
	append(&all, ..headers)
	append(&all, fmt.tprintf("Content-Length: %d", len(token)), "Content-Type: text/plain")
	return finish(begin(t, g, strings.concatenate({request("POST", "/__ninjy/link", host, ..all[:]), token})))
}

SAME :: "Sec-Fetch-Site: same-origin"

// enter posts a token as the page does and returns the Cookie header.
enter :: proc(t: ^testing.T, g: ^Gate, token: string) -> string {
	answer := post_link(t, g, token, g.host, strings.concatenate({"Origin: ", g.origin}), SAME)
	expect_status(t, answer, 204)
	set := header_in(answer, "Set-Cookie")
	testing.expect(t, strings.has_prefix(set, "__Host-heimdall_app_link=") && strings.contains(set, "; Path=/; Secure; HttpOnly; SameSite=Lax") && !strings.contains(strings.to_lower(set), "domain"), set)
	private_headers(t, answer)
	cookie, _, _ := strings.partition(set, ";")
	return strings.concatenate({"Cookie: ", cookie})
}

private_headers :: proc(t: ^testing.T, answer: string, loc := #caller_location) {
	testing.expect_value(t, header_in(answer, "Referrer-Policy"), "no-referrer", loc = loc)
	testing.expect(t, strings.has_prefix(header_in(answer, "X-Robots-Tag"), "noindex"), answer, loc = loc)
}

ended :: proc(t: ^testing.T, g: ^Gate, cookie, host: string, loc := #caller_location) {
	for mode in ([]string{NAVIGATE, "Sec-Fetch-Mode: cors"}) {
		answer := ask(t, g, "GET", "/", host, cookie, mode)
		expect_status(t, answer, 403, loc)
		testing.expect(t, strings.contains(answer, "no longer works") && strings.contains(header_in(answer, "Set-Cookie"), "Max-Age=0"), answer, loc = loc)
		private_headers(t, answer, loc)
	}
}

@(test)
test_app_link_opens_one_app :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	g: Gate
	open_gate(t, &g)
	defer close_gate(&g)
	_, token := make_link(t, &g)
	other_host := strings.concatenate({g.other, "-app.example.com"})

	// The page is the same for everyone, carries no token and uses nothing up.
	page := ask(t, &g, "GET", "/__ninjy/link", g.host, NAVIGATE)
	expect_status(t, page, 200)
	private_headers(t, page)
	policy := header_in(page, "Content-Security-Policy")
	testing.expect(t, strings.contains(policy, "default-src 'none'") && strings.contains(policy, "script-src 'sha256-") && strings.contains(policy, "frame-ancestors 'none'"), policy)
	testing.expect(t, strings.contains(page, "history.replaceState") && strings.contains(page, "location.hash") && header_in(page, "Set-Cookie") == "" && header_in(page, "Cache-Control") == "no-store")
	_, _, body := strings.partition(page, "\r\n\r\n")
	_, _, other_body := strings.partition(ask(t, &g, "GET", "/__ninjy/link", other_host), "\r\n\r\n")
	testing.expect_value(t, body, other_body)
	// A token anywhere but in the body is nothing.
	expect_status(t, ask(t, &g, "GET", strings.concatenate({"/?token=", token}), g.host), 401)
	expect_status(t, ask(t, &g, "GET", strings.concatenate({"/__ninjy/link/", token}), g.host), 404)
	expect_status(t, post_link(t, &g, "", g.host, SAME, strings.concatenate({"X-Token: ", token})), 403)
	// No other site may plant a link.
	for headers in ([][]string{{"Sec-Fetch-Site: same-site"}, {"Sec-Fetch-Site: cross-site", NAVIGATE}, {"Origin: https://evil.org"}, {"Cookie: a=b"}, {strings.concatenate({"Origin: https://", other_host})}}) {
		refused := post_link(t, &g, token, g.host, ..headers)
		expect_status(t, refused, 403)
		testing.expect(t, header_in(refused, "Set-Cookie") == "")
	}

	cookie := enter(t, &g, token)
	c := begin(t, &g, request("POST", "/form", g.host, strings.concatenate({cookie, "; own=kept"}), "Origin: null", SAME, NAVIGATE))
	id := stream(t, c)
	shells.shell_session_tunnel_deliver(&g.tunnel_svc, id, transmute([]byte)string("HTTP/1.1 200 OK\r\nReferrer-Policy: unsafe-url\r\nX-Robots-Tag: all\r\nSet-Cookie: __Host-heimdall_app_link=forged; Path=/; Secure\r\nContent-Length: 2\r\n\r\nok"))
	shells.shell_session_tunnel_close_stream(&g.tunnel_svc, id)
	answer := finish(c)
	expect_status(t, answer, 200)
	private_headers(t, answer)
	for never in ([]string{"unsafe-url", "X-Robots-Tag: all", "forged", token}) do testing.expectf(t, !strings.contains(answer, never), "%s in %s", never, answer)
	_, data := sent(&g, "tunnel_data")
	bytes, _ := base64.decode(json_string(data, "data_b64"))
	upstream := string(bytes)
	testing.expect(t, strings.contains(upstream, "Cookie: own=kept\r\n") && strings.contains(upstream, strings.concatenate({"Origin: ", g.origin, "\r\n"})), upstream)
	{
		// The token reached neither the app nor the bridge.
		sync.mutex_guard(&g.mu)
		for command in g.commands do testing.expect(t, !strings.contains(command, token))
	}
	testing.expect(t, !strings.contains(upstream, token) && !strings.contains(upstream, "heimdall"))

	// It is no identity: not at the Hub, the preview host, another app, as a sign-in, or for another app's link.
	expect_status(t, ask(t, &g, "GET", "/api/v1/me", "hub.example.com", cookie, strings.concatenate({"Origin: ", g.origin})), 403)
	ended(t, &g, cookie, other_host)
	_, as_app, _ := auth_service.resolve_app_auth(&g.wire.auth_svc, {{"Cookie", strings.concatenate({"__Host-heimdall_app=", token})}}, g.label)
	testing.expect(t, !as_app)
	ticket := ask(t, &g, "GET", strings.concatenate({APP_AUTH_START_PATH, "?app=", g.label}), "hub.example.com", cookie)
	testing.expect(t, !strings.contains(ticket, "ticket="))
	// Same rules for other sites as for the owner.
	expect_status(t, ask(t, &g, "POST", "/x", g.host, cookie, "Origin: https://evil.org"), 403)
	expect_status(t, ask(t, &g, "GET", "/x", g.host, cookie, "Sec-Fetch-Site: same-site", "Sec-Fetch-Mode: no-cors"), 403)

	// The owner's sign-in comes first, also with a link that has ended.
	signed_in := sign_in(t, &g, g.host, g.wire.user_headers[0])
	own := begin(t, &g, request("GET", "/", g.host, strings.concatenate({signed_in, "; __Host-heimdall_app_link=", "applink_bad"})))
	own_id := stream(t, own)
	shells.shell_session_tunnel_deliver(&g.tunnel_svc, own_id, transmute([]byte)string("HTTP/1.1 204 No Content\r\n\r\n"))
	shells.shell_session_tunnel_close_stream(&g.tunnel_svc, own_id)
	expect_status(t, finish(own), 204)

	// A stopped app is a page; nothing is started.
	before, _ := sent(&g, "tunnel_open")
	clean(t, apps.stop_app(&g.svc, LINK_OWNER(&g), g.run.env_id))
	stopped := ask(t, &g, "GET", "/", g.host, cookie, NAVIGATE)
	expect_status(t, stopped, 503)
	private_headers(t, stopped)
	testing.expect(t, !strings.contains(stopped, "Ninjy"))
	after, _ := sent(&g, "tunnel_open")
	testing.expect_value(t, after, before)
	uow, _, _ := iface.unit_of_work_begin(&g.factory)
	latest, _ := uow.repos.apps.run_latest_app(uow.repos.apps.ctx, g.owner, g.run.env_id)
	iface.unit_of_work_rollback(&uow)
	testing.expect_value(t, latest.run_id, g.run.run_id)
}

@(test)
test_app_link_ends :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	End :: enum {Revoke, All_Off, Stop, Apps_Off, Owner_Disabled}
	for end in End {
		for websocket in ([]bool{false, true}) {
			g: Gate
			open_gate(t, &g)
			defer close_gate(&g)
			link_id, token := make_link(t, &g)
			cookie := enter(t, &g, token)
			head := request("GET", "/live", g.host, cookie)
			if websocket do head = request("GET", "/live", g.host, cookie, "Upgrade: websocket", "Connection: Upgrade", "Sec-WebSocket-Key: k", strings.concatenate({"Origin: ", g.origin}))
			c := begin(t, &g, head)
			id := stream(t, c)
			shells.shell_session_tunnel_deliver(&g.tunnel_svc, id, transmute([]byte)string("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\n\r\n" if websocket else "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n\r\ndata: 1\n\n"))
			time.sleep(200 * time.Millisecond)
			testing.expectf(t, !sync.atomic_load(&c.finished), "%v websocket=%v ended early", end, websocket)
			switch end {
			case .Revoke: clean(t, apps.revoke_link(&g.svc, LINK_OWNER(&g), "photos", "prod", link_id))
			case .All_Off:
				_, err := apps.turn_off_links(&g.svc, LINK_OWNER(&g))
				clean(t, err)
			case .Stop: clean(t, apps.stop_app(&g.svc, LINK_OWNER(&g), g.run.env_id))
			case .Apps_Off: g.apps_off = true
			case .Owner_Disabled: testing.expect(t, sqlite.exec(&g.wire.conn, strings.concatenate({"UPDATE users SET status='disabled' WHERE user_id='", string(g.owner), "';"})))
			}
			answer := finish(c)
			expect_status(t, answer, 101 if websocket else 200)
			_, closed := sent(&g, "tunnel_close")
			testing.expectf(t, strings.contains(closed, "auth_revoked"), "%v websocket=%v: %s", end, websocket, closed)
			testing.expect(t, len(g.gateway.links.link_streams) == 0 && len(g.gateway.links.ip_streams) == 0)
			#partial switch end {
			case .Revoke, .All_Off, .Owner_Disabled:
				ended(t, &g, cookie, g.host)
				// Every token that does not work gets one answer.
				gone := post_link(t, &g, token, g.host, SAME)
				unknown := post_link(t, &g, "applink_00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff", g.host, SAME)
				expect_status(t, gone, 403)
				testing.expect_value(t, gone, unknown)
			}
		}
	}
}

@(test)
test_app_link_expiry :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	g: Gate
	open_gate(t, &g)
	defer close_gate(&g)
	_, token := make_link(t, &g, 1)
	cookie := enter(t, &g, token)
	testing.expect(t, sqlite.exec(&g.wire.conn, "UPDATE app_links SET expires_at='2020-01-01T00:00:00Z';"))
	ended(t, &g, cookie, g.host)
	expect_status(t, post_link(t, &g, token, g.host, SAME), 403)
}

@(test)
test_app_link_limits :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	// Windows are a minute long: one test must not cross two.
	if left := 60 - i64(time.tick_since(time.Tick{})) / i64(time.Second) % 60; left < 10 do time.sleep(time.Duration(left) * time.Second)
	BAD :: "applink_00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff"
	limited :: proc(t: ^testing.T, answer: string, loc := #caller_location) {
		expect_status(t, answer, 429, loc)
		testing.expect_value(t, header_in(answer, "Retry-After"), "60", loc = loc)
	}
	g: Gate
	open_gate(t, &g)
	defer close_gate(&g)
	// Without a proxy named by the operator, what a client says about its address counts for nothing.
	g.gateway.links.limits = {per_link = 100, per_ip = 100, failed_per_ip = 2, streams_per_link = 9, streams_per_ip = 9}
	for n in ([]string{"1", "2"}) do expect_status(t, post_link(t, &g, "x", g.host, SAME, strings.concatenate({"X-Forwarded-For: 198.51.100.", n})), 403)
	limited(t, post_link(t, &g, "x", g.host, SAME, "X-Forwarded-For: 198.51.100.3"))
	g.gateway.trusted_cidrs = []string{"127.0.0.1/32"}
	link_id, token := make_link(t, &g)
	// Failed tokens count per address, as a body and as a cookie; another address is not affected.
	g.gateway.links.limits = {per_link = 100, per_ip = 100, failed_per_ip = 3, streams_per_link = 9, streams_per_ip = 9}
	from_a, from_b :: "X-Forwarded-For: 203.0.113.1", "X-Forwarded-For: 203.0.113.2"
	expect_status(t, post_link(t, &g, BAD, g.host, SAME, from_a), 403)
	expect_status(t, post_link(t, &g, "x", g.host, SAME, from_a), 403)
	expect_status(t, ask(t, &g, "GET", "/", g.host, "Cookie: __Host-heimdall_app_link=" + BAD, from_a), 403)
	limited(t, post_link(t, &g, token, g.host, SAME, from_a))
	// A client cannot choose its address: what a trusted proxy did not add does not count.
	limited(t, post_link(t, &g, token, g.host, SAME, "X-Forwarded-For: 198.51.100.9, 203.0.113.1"))
	expect_status(t, post_link(t, &g, token, g.host, SAME, from_b), 204)
	// A revoked link's holder is not guessing.
	clean(t, apps.revoke_link(&g.svc, LINK_OWNER(&g), "photos", "prod", link_id))
	for _ in 0 ..< 5 do expect_status(t, post_link(t, &g, token, g.host, SAME, from_b), 403)

	// Per address, then per link.
	_, second := make_link(t, &g)
	g.gateway.links.limits.per_ip = 8
	from_c, from_d :: "X-Forwarded-For: 203.0.113.3", "X-Forwarded-For: 203.0.113.4"
	for _ in 0 ..< 8 do expect_status(t, post_link(t, &g, second, g.host, SAME, from_c), 204)
	limited(t, post_link(t, &g, second, g.host, SAME, from_c))
	g.gateway.links.limits.per_link = 9
	expect_status(t, post_link(t, &g, second, g.host, SAME, from_d), 204)
	limited(t, post_link(t, &g, second, g.host, SAME, from_d))

	// Streams at once.
	_, third := make_link(t, &g)
	g.gateway.links.limits = {per_link = 100, per_ip = 100, failed_per_ip = 100, streams_per_link = 1, streams_per_ip = 9}
	cookie := strings.concatenate({"Cookie: __Host-heimdall_app_link=", third})
	c := begin(t, &g, request("GET", "/live", g.host, cookie, from_c))
	id := stream(t, c)
	limited(t, ask(t, &g, "GET", "/live", g.host, cookie, from_d))
	g.gateway.links.limits.streams_per_link, g.gateway.links.limits.streams_per_ip = 9, 1
	limited(t, ask(t, &g, "GET", "/live", g.host, cookie, from_c))
	shells.shell_session_tunnel_deliver(&g.tunnel_svc, id, transmute([]byte)string("HTTP/1.1 204 No Content\r\n\r\n"))
	shells.shell_session_tunnel_close_stream(&g.tunnel_svc, id)
	_ = finish(c)
	testing.expect_value(t, len(g.gateway.links.link_streams), 0)

	// A flood of addresses does not grow the counters.
	for i in 0 ..< APP_LINK_LIMIT_KEYS_MAX + 100 {
		_, refused, admitted := app_link_decide_for_test(&g, fmt.tprintf("10.%d.%d.%d", i / 65536, i / 256 % 256, i % 256))
		testing.expect(t, admitted || refused)
	}
	testing.expect(t, len(g.gateway.links.by_ip) <= APP_LINK_LIMIT_KEYS_MAX + 1)
}

app_link_decide_for_test :: proc(g: ^Gate, ip: string) -> (viewer: App_Viewer, refused, admitted: bool) {
	req := Request{method = "GET", path = "/", remote_addr = "127.0.0.1:1", headers = make([]contracts.HTTP_Header, 1, context.temp_allocator)}
	req.headers[0] = {"X-Forwarded-For", ip}
	resp: Response
	viewer, _, resp, admitted = app_link_decide(&g.gateway, req, g.label, "x")
	return viewer, resp.status != 0, admitted
}

// ── The relay against a hostile visitor ──

// relayed is every byte that went to the app.
relayed :: proc(g: ^Gate) -> string {
	sync.mutex_guard(&g.mu)
	out := strings.builder_make(context.temp_allocator)
	for c in g.commands do if strings.contains(c, "\"type\":\"tunnel_data\"") {
		bytes, _ := base64.decode(json_string(c, "data_b64"), allocator = context.temp_allocator)
		strings.write_bytes(&out, bytes)
	}
	return strings.to_string(out)
}

live_request :: proc(g: ^Gate, cookie: string, websocket: bool) -> string {
	if !websocket do return request("GET", "/live", g.host, cookie)
	return request("GET", "/live", g.host, cookie, "Upgrade: websocket", "Connection: Upgrade", "Sec-WebSocket-Key: k", strings.concatenate({"Origin: ", g.origin}))
}

live_answer :: proc(websocket: bool) -> []byte {
	return transmute([]byte)string("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\n\r\n" if websocket else "HTTP/1.1 200 OK\r\n\r\n")
}

@(test)
test_app_upgrade_not_answered_with_101 :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	SECOND :: "GET /second HTTP/1.1\r\nHost: x\r\nX-Authentik-Username: root\r\n\r\n"
	for same_packet in ([]bool{false, true}) {
		g: Gate
		open_gate(t, &g)
		defer close_gate(&g)
		cookie := sign_in(t, &g, g.host, g.wire.user_headers[0])
		head := live_request(&g, cookie, true)
		c := begin(t, &g, strings.concatenate({head, SECOND if same_packet else ""}))
		id := stream(t, c)
		// Before the answer too, when an app may already read it as its next request.
		_, _ = net.send_tcp(c.client, transmute([]byte)string(SECOND))
		time.sleep(100 * time.Millisecond)
		shells.shell_session_tunnel_deliver(&g.tunnel_svc, id, transmute([]byte)string("HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok"))
		for _ in 0 ..< 400 {
			if sync.atomic_load(&c.finished) do break
			time.sleep(5 * time.Millisecond)
		}
		testing.expect(t, sync.atomic_load(&c.finished), "the tunnel stayed open")
		shells.shell_session_tunnel_deliver(&g.tunnel_svc, id, transmute([]byte)string("HTTP/1.1 200 OK\r\n\r\nsecond"))
		answer := finish(c)
		testing.expect(t, !strings.contains(answer, "second"), answer)
		upstream := relayed(&g)
		testing.expect(t, strings.has_prefix(upstream, "GET /live ") && !strings.contains(upstream, "second") && !strings.contains(upstream, "root"), upstream)
		n, closed := sent(&g, "tunnel_close")
		testing.expect(t, n == 1 && strings.contains(closed, "upgrade_refused"), closed)
	}
	// A 101 opens the way, also for what the client sent early.
	g: Gate
	open_gate(t, &g)
	defer close_gate(&g)
	cookie := sign_in(t, &g, g.host, g.wire.user_headers[0])
	c := begin(t, &g, live_request(&g, cookie, true))
	id := stream(t, c)
	_, _ = net.send_tcp(c.client, transmute([]byte)string("early-"))
	time.sleep(50 * time.Millisecond)
	testing.expect(t, !strings.contains(relayed(&g), "early"))
	shells.shell_session_tunnel_deliver(&g.tunnel_svc, id, transmute([]byte)string("HTTP/1.1 103 Early Hints\r\n\r\n"))
	shells.shell_session_tunnel_deliver(&g.tunnel_svc, id, live_answer(true))
	_, _ = net.send_tcp(c.client, transmute([]byte)string("frame"))
	for _ in 0 ..< 400 {
		if strings.has_suffix(relayed(&g), "early-frame") do break
		time.sleep(5 * time.Millisecond)
	}
	testing.expect(t, strings.has_suffix(relayed(&g), "early-frame"), relayed(&g))
	shells.shell_session_tunnel_deliver(&g.tunnel_svc, id, transmute([]byte)string("reply"))
	shells.shell_session_tunnel_close_stream(&g.tunnel_svc, id)
	testing.expect(t, strings.has_suffix(finish(c), "reply"))
	n, closed := sent(&g, "tunnel_close")
	testing.expect(t, n == 1 && strings.contains(closed, "\"done\""), closed)
}

// fill gives a stream more than the sockets hold, for a visitor who does not read.
fill :: proc(g: ^Gate, id: string, bytes: int) {
	block := make([]byte, 64 * 1024, context.temp_allocator)
	for _ in 0 ..< bytes / len(block) do shells.shell_session_tunnel_deliver(&g.tunnel_svc, id, block)
}

// ends_within waits for a call whose visitor reads nothing.
ends_within :: proc(c: ^Call, limit: time.Duration) -> (time.Duration, bool) {
	started := time.tick_now()
	for time.tick_since(started) < limit {
		if sync.atomic_load(&c.finished) do return time.tick_since(started), true
		time.sleep(2 * time.Millisecond)
	}
	return limit, false
}

@(test)
test_app_stalled_reader :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	End :: enum {Revoke, Logout, Stop, Stall, Queue}
	for end in End {
		for websocket in ([]bool{false, true}) {
			g: Gate
			open_gate(t, &g)
			defer close_gate(&g)
			// Only Stall may end by itself here: 12 re-checks of the others are far off.
			g.gateway.recheck = 50 * time.Millisecond if end == .Stall else 500 * time.Millisecond
			link_id: domain.App_Link_ID
			cookie, token: string
			if end == .Revoke {
				link_id, token = make_link(t, &g)
				cookie = enter(t, &g, token)
			} else {
				cookie = sign_in(t, &g, g.host, g.wire.user_headers[0])
			}
			c := begin(t, &g, live_request(&g, cookie, websocket))
			id := stream(t, c)
			shells.shell_session_tunnel_deliver(&g.tunnel_svc, id, live_answer(websocket))
			fill(&g, id, 24 * 1024 * 1024)
			want := "auth_revoked"
			limit := 3 * time.Second
			if end == .Stall {
				want = "client_stalled"
			} else {
				// The relay is blocked in a send by now, and stays.
				time.sleep(700 * time.Millisecond)
				testing.expectf(t, !sync.atomic_load(&c.finished), "%v websocket=%v ended early", end, websocket)
				// The documented 5 s is the re-check: 500 ms here, and time for the thread.
				limit = 900 * time.Millisecond
			}
			#partial switch end {
			case .Revoke: clean(t, apps.revoke_link(&g.svc, LINK_OWNER(&g), "photos", "prod", link_id))
			case .Stop: clean(t, apps.stop_app(&g.svc, LINK_OWNER(&g), g.run.env_id))
			case .Logout:
				_, _, _, _, err := auth_service.web_logout_ring(&g.wire.auth_svc, g.wire.user_headers, string(g.owner), true)
				clean(t, err)
			case .Queue:
				want = "client_stalled"
				fill(&g, id, APP_STREAM_QUEUE_MAX)
				sync.mutex_guard(&g.tunnel_svc.tunnel_mu)
				if s, found := g.tunnel_svc.tunnel_streams[id]; found {
					sync.mutex_guard(&s.mu)
					testing.expect(t, len(s.chunks) == 0 && sync.atomic_load(&s.queued) <= APP_STREAM_QUEUE_MAX)
				}
			}
			took, over := ends_within(c, limit)
			testing.expectf(t, over, "%v websocket=%v still open after %v", end, websocket, took)
			_ = finish(c)
			n, closed := sent(&g, "tunnel_close")
			testing.expectf(t, n == 1 && strings.contains(closed, want), "%v websocket=%v: %s", end, websocket, closed)
		}
	}
}

// A reader who is slow but reads gets everything.
@(test)
test_app_slow_reader_gets_all :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	g: Gate
	open_gate(t, &g)
	defer close_gate(&g)
	cookie := sign_in(t, &g, g.host, g.wire.user_headers[0])
	c := begin(t, &g, live_request(&g, cookie, false))
	id := stream(t, c)
	shells.shell_session_tunnel_deliver(&g.tunnel_svc, id, live_answer(false))
	TOTAL :: 24 * 1024 * 1024
	fill(&g, id, TOTAL)
	shells.shell_session_tunnel_close_stream(&g.tunnel_svc, id)
	// Pauses longer than the send timeout, shorter than the stall.
	time.sleep(300 * time.Millisecond)
	buf := make([]byte, 1024 * 1024)
	got := 0
	for got < TOTAL / 2 {
		n, err := net.recv_tcp(c.client, buf)
		if err != nil || n <= 0 do break
		got += n
	}
	time.sleep(300 * time.Millisecond)
	got += len(finish(c))
	_, closed := sent(&g, "tunnel_close")
	testing.expect_value(t, got, len("HTTP/1.1 200 OK\r\n\r\n") + TOTAL + policy_bytes())
	testing.expect(t, strings.contains(closed, "\"done\""), closed)
}

// policy_bytes is what the gateway adds to the head of a signed-in viewer's answer.
policy_bytes :: proc() -> int {
	return len("Referrer-Policy: same-origin\r\nCache-Control: private\r\nContent-Security-Policy: frame-ancestors 'self' \r\n") + len(HUB)
}

@(test)
test_app_gateway_method_and_length :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	g: Gate
	open_gate(t, &g)
	defer close_gate(&g)
	cookie := sign_in(t, &g, g.host, g.wire.user_headers[0])
	for method in ([]string{"", "GET\t/admin\tHTTP/1.1\nX-Authentik-Username:root\nA:", "GET\x00", "GET\r", "G\u00c9T", "GE(T", "GET\u00a0"}) {
		expect_status(t, ask(t, &g, method, "/x", g.host, cookie), 400)
	}
	for length in ([]string{"+5", "1_0", "0x5", "-0", "", "5 5", "5,5", "5\u00a0", "\u20005", "\uff15", "99999999999999999999"}) {
		// Straight to the check: the socket reader would wait for a body as long as it understood.
		req := Request{method = "GET", path = "/x", raw_target = "/x", body = "0123456789", headers = {{"Content-Length", length}}}
		testing.expectf(t, !app_request_clean(&req), "%q", length)
	}
	expect_status(t, finish(begin(t, &g, strings.concatenate({request("GET", "/x", g.host, cookie, "Content-Length: +5"), "0123456789"}))), 400)
	opened, _ := sent(&g, "tunnel_open")
	testing.expect_value(t, opened, 0)
	// Usual and unusual tokens, and plain digits, work.
	for method in ([]string{"GET", "PROPFIND", "M-SEARCH"}) {
		c := begin(t, &g, strings.concatenate({request(method, "/x", g.host, cookie, strings.concatenate({"Origin: ", g.origin}), "Content-Length: 05"), "01234"}))
		id := stream(t, c)
		shells.shell_session_tunnel_deliver(&g.tunnel_svc, id, transmute([]byte)string("HTTP/1.1 204 No Content\r\n\r\n"))
		shells.shell_session_tunnel_close_stream(&g.tunnel_svc, id)
		expect_status(t, finish(c), 204)
	}
}

// A browser lets a page set "<U+2000>__Host-x" for the whole domain: it is not the cookie __Host-x.
@(test)
test_unicode_space_cookies :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	g: Gate
	open_gate(t, &g)
	defer close_gate(&g)
	_, token := make_link(t, &g)
	app := sign_in(t, &g, g.host, g.wire.user_headers[0])[len("Cookie: "):]
	link := strings.concatenate({auth_service.APP_LINK_COOKIE, "=", token})
	hub := g.wire.user_headers[0].value
	resolves :: proc(g: ^Gate, text: string) -> bool {
		_, ok, _ := auth_service.resolve_auth(&g.wire.auth_svc, {headers = parse_headers(text)})
		return ok
	}
	planted :: proc(lead, space, cookie: string) -> string {return strings.concatenate({"Cookie: ", lead, space, cookie})}
	testing.expect(t, resolves(&g, request("GET", "/", "h", strings.concatenate({"Cookie: \t ", hub, " \t"}))))
	for space in ([]string{"\u0085", "\u00a0", "\u1680", "\u2000", "\u200a", "\u2028", "\u202f", "\u205f", "\u3000", "\v", "\f"}) {
		for lead in ([]string{"", "a=b; "}) {
			testing.expectf(t, !resolves(&g, request("GET", "/", "h", planted(lead, space, hub))), "%q", space)
			for cookie in ([]string{app, link}) {
				answer := ask(t, &g, "GET", "/", g.host, planted(lead, space, cookie))
				testing.expectf(t, strings.has_prefix(answer, "HTTP/1.1 40"), "%q %s", space, answer)
			}
			for name in ([]string{auth_service.PREVIEW_COOKIE, auth_service.APP_COOKIE, auth_service.APP_LINK_COOKIE}) {
				_, found := auth_service.cookie_value(parse_headers(request("GET", "/", "h", planted(lead, space, strings.concatenate({name, "=v"})))), name)
				testing.expectf(t, !found, "%q %s", space, name)
			}
			testing.expect_value(t, len(auth_service.preview_bind_cookies(parse_headers(request("GET", "/", "h", planted(lead, space, strings.concatenate({auth_service.PREVIEW_BIND_COOKIE, "_x=a.1.b"})))))), 0)
		}
		// A planted one does not make the real one ambiguous: nobody is signed out.
		testing.expect(t, resolves(&g, request("GET", "/", "h", strings.concatenate({"Cookie: ", space, "__Host-heimdall_session=x; ", hub}))))
		// The filters agree: it is a cookie of the app's, kept as it came.
		other := strings.concatenate({space, "__Host-heimdall_session=x"})
		testing.expect_value(t, _preview_filter_cookie_header(strings.concatenate({other, "; a=1"})), strings.concatenate({other, "; a=1"}))
		set := _preview_filter_set_cookie(strings.concatenate({"a=1;", space, "Domain=x; Domain=y"}), "")
		testing.expect_value(t, set, strings.concatenate({"a=1; ", space, "Domain=x"}))
	}
	testing.expect_value(t, _preview_filter_cookie_header("\t __Host-heimdall_session=x;\t__Host-heimdall_app =y; a=1"), "a=1")
	opened, _ := sent(&g, "tunnel_open")
	testing.expect_value(t, opened, 0)
}

@(test)
test_voice_provider_test_re_resolves_app_and_omits_projected_port :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	g: Gate
	open_gate(t, &g)
	defer close_gate(&g)
	g.repos.bridges = g.wire.br_repo
	g.repos.voice = sqlite.new_voice_repository(&g.wire.conn)
	registry: project_service.Bridge_Runtime_Registry
	defer project_service.bridge_runtime_registry_destroy(&registry)
	handlers := Voice_Handlers{auth = &g.wire.auth_svc, factory = &g.factory, ids = &g.wire.ids,
		clock = &g.wire.clock, bridges = &registry}
	router_add_voice(&g.router, &handlers)
	req := Request{method = "POST", path = "/api/v1/voice/providers", request_id = "test-voice-app",
		headers = g.wire.user_headers,
		body = strings.concatenate({`{"name":"App voice","kind":"tts","protocol":"openai-speech","location":{"kind":"app","app_id":"`,
			string(g.run.app_id), `","env":"prod","service":"web"}}`})}
	created := router_dispatch(&g.router, req)
	if !testing.expectf(t, created.status == 201, "%d %s", created.status, created.body) do return
	record: struct {data: contracts.Voice_Provider}
	if !testing.expect(t, json.unmarshal_string(created.body, &record, allocator = context.temp_allocator) == nil && record.data.id != "") do return

	bridge := g.wire.bridge_pin
	_, _, _ = bridge_runtime.runtime_accept_hello(&registry, bridge, bridge_runtime.PROTOCOL_VERSION, "")
	listener, le := net.listen_tcp(net.Endpoint{address = net.IP4_Loopback, port = 0})
	if !testing.expect(t, le == nil) do return
	defer net.close(listener)
	ep, _ := net.bound_endpoint(listener)
	client, de := net.dial_tcp(ep)
	if !testing.expect(t, de == nil) do return
	defer net.close(client)
	hub, _, ae := net.accept_tcp(listener)
	if !testing.expect(t, ae == nil) do return
	defer net.close(hub)
	gen := project_service.bridge_runtime_registry_generation(&registry, bridge)
	project_service.bridge_runtime_registry_set_command_socket(&registry, bridge, hub, gen)
	defer project_service.bridge_runtime_registry_mark_offline(&registry, bridge, gen)
	req.path = fmt.tprintf("/api/v1/voice/providers/%s/test", record.data.id)
	req.body = `{"op":"health"}`
	Job :: struct { router: ^Router, request: Request, status: int, response: string }
	job := Job{router = &g.router, request = req}
	worker := thread.create_and_start_with_data(&job, proc(raw: rawptr) {
		context.allocator = context.temp_allocator
		job := (^Job)(raw)
		response := router_dispatch(job.router, job.request)
		job.status = response.status
		job.response = strings.clone(response.body, runtime.default_allocator())
	})
	reader := bridge_ws_reader_make(client)
	defer bridge_ws_reader_destroy(&reader)
	replied := false
	first_id := ""
	for expected in 1..=2 {
		frame, got, _ := bridge_ws_read_frame(&reader, 5*time.Second)
		if !testing.expect(t, got) do break
		cmd: contracts.Voice_Test_Command
		e := json.unmarshal_string(frame, &cmd, allocator = context.temp_allocator)
		app, app_ok := cmd.app.?
		if !testing.expect(t, e == nil && app_ok && cmd.type == "voice_test") do break
		testing.expect_value(t, app.run_id, string(g.run.run_id))
		testing.expect_value(t, app.service, "web")
		testing.expect_value(t, app.generation, i64(expected))
		testing.expect_value(t, cmd.config.location.port, 0)
		if expected == 1 {
			first_id = cmd.command_id
			// Advance the real app projection before returning a stale-generation
			// error, as if the bridge observed a restart after the first resolve.
			uow, began, _ := iface.unit_of_work_begin(&g.factory)
			if !testing.expect(t, began) do break
			g.process.generation = 2
			r := &uow.repos.apps
			clean(t, r.process_update(r.ctx, g.process))
			clean(t, r.endpoint_put(r.ctx, {"p1", "run1", g.owner, "web", g.run.bridge_id, .HTTP, 4999, 2, "2026-12-01T10:00:01Z", .Ready}))
			clean(t, voice_commit(&uow))
			iface.unit_of_work_rollback(&uow)
		} else {
			testing.expect(t, cmd.command_id != first_id)
		}
		res := contracts.Voice_Test_Result{type = "voice_test_result", command_id = cmd.command_id,
			ok = expected == 2, error = contracts.APP_STREAM_REASON_STALE_GENERATION if expected == 1 else ""}
		if res.ok do res.models = {{id = "fixture-kokoro", voices = {"fixture-voice"}}}
		body, _ := json.marshal(res, allocator = context.temp_allocator)
		replied = bridge_runtime.runtime_command_result_for_connection(&registry, bridge, gen, cmd.command_id, string(body))
		if !testing.expect(t, replied) do break
	}
	if !replied do project_service.bridge_runtime_registry_mark_offline(&registry, bridge, gen)
	thread.join(worker)
	thread.destroy(worker)
	defer delete(job.response, runtime.default_allocator())
	testing.expect_value(t, job.status, 200)
	testing.expect(t, strings.contains(job.response, `"models":[{"id":"fixture-kokoro","voices":["fixture-voice"]}]`))
}
