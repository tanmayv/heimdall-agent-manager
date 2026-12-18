package http

import "core:net"
import "core:os"
import "core:strings"
import "core:testing"
import "core:thread"
import domain "odin_test:hub/domain"

// Static Web UI (static_ui.odin) through the real handle_client dispatch.

STATIC_UI_TEST_INDEX :: "<!doctype html><title>INDEX-MARKER</title>"
STATIC_UI_TEST_ASSET :: "console.log('ASSET-MARKER')"
STATIC_UI_TEST_SECRET :: "SECRET-MARKER"
STATIC_UI_TEST_HIDDEN :: "HIDDEN-MARKER"

// static_ui_test_fixture builds <base>/dist (the root) under
// $HOME/.cache/heimdall-tests, with a secret file next to the root and
// symlinks inside it that point out of it. Remove it with static_ui_test_cleanup.
@(private = "file")
static_ui_test_fixture :: proc(t: ^testing.T) -> (base, root: string) {
	home := os.get_env_alloc("HOME", context.temp_allocator)
	parent := strings.concatenate({home, "/.cache/heimdall-tests"}, context.temp_allocator)
	_ = os.make_directory_all(parent)
	err: os.Error
	base, err = os.make_directory_temp(parent, "static-ui-*", context.temp_allocator)
	if err != nil do testing.fail_now(t, "could not create the fixture directory")
	root = strings.concatenate({base, "/dist"}, context.temp_allocator)
	path :: proc(dir, name: string) -> string {return strings.concatenate({dir, "/", name}, context.temp_allocator)}
	must :: proc(t: ^testing.T, err: os.Error, what: string) {if err != nil do testing.fail_now(t, what)}
	must(t, os.make_directory(root), "mkdir dist")
	must(t, os.make_directory(path(root, "assets")), "mkdir assets")
	must(t, os.make_directory(path(root, "icons")), "mkdir icons")
	must(t, os.write_entire_file(path(root, "index.html"), STATIC_UI_TEST_INDEX), "index.html")
	must(t, os.write_entire_file(path(root, "assets/app-abc123.js"), STATIC_UI_TEST_ASSET), "asset js")
	must(t, os.write_entire_file(path(root, "assets/style-abc123.css"), "body{}"), "asset css")
	must(t, os.write_entire_file(path(root, "notification-sw.js"), "self.SW_MARKER=1"), "sw")
	must(t, os.write_entire_file(path(root, "manifest.webmanifest"), `{"name":"Heimdall"}`), "manifest")
	must(t, os.write_entire_file(path(root, "icons/icon.png"), "\x89PNG"), "icon")
	must(t, os.write_entire_file(path(root, ".env"), STATIC_UI_TEST_HIDDEN), "hidden")
	must(t, os.write_entire_file(path(base, "secret.txt"), STATIC_UI_TEST_SECRET), "secret")
	must(t, os.symlink(path(base, "secret.txt"), path(root, "link.txt")), "file symlink")
	must(t, os.symlink(base, path(root, "linkdir")), "dir symlink")
	must(t, os.symlink(path(base, "secret.txt"), path(root, "assets/evil.js")), "asset symlink")
	return
}

// The links go first so removing the tree never walks through linkdir (-> base).
@(private = "file")
static_ui_test_cleanup :: proc(base: string) {
	for link in ([]string{"/dist/link.txt", "/dist/linkdir", "/dist/assets/evil.js"}) {
		_ = os.remove(strings.concatenate({base, link}, context.temp_allocator))
	}
	_ = os.remove_all(base)
}

@(private = "file")
Static_UI_Test_State :: struct {
	router: ^Router,
	config: Server_Config,
	socket: net.TCP_Socket,
	source: net.Endpoint,
}

@(private = "file")
static_ui_test_thread :: proc(data: rawptr) {
	s := (^Static_UI_Test_State)(data)
	handle_client(s.socket, s.source, s.router, s.config)
}

// static_ui_test_request sends one raw request through handle_client and
// returns the whole response (the server closes the connection after it).
@(private = "file")
static_ui_test_request :: proc(t: ^testing.T, router: ^Router, config: Server_Config, request: string) -> string {
	listener, listen_err := net.listen_tcp(net.Endpoint{address = net.IP4_Loopback, port = 0})
	if listen_err != nil do testing.fail_now(t, "could not listen on loopback")
	defer net.close(listener)
	endpoint, _ := net.bound_endpoint(listener)
	client, dial_err := net.dial_tcp(endpoint)
	if dial_err != nil do testing.fail_now(t, "could not dial loopback")
	defer net.close(client)
	server_socket, source, accept_err := net.accept_tcp(listener)
	if accept_err != nil do testing.fail_now(t, "could not accept loopback")
	state := Static_UI_Test_State{router = router, config = config, socket = server_socket, source = source}
	worker := thread.create_and_start_with_data(rawptr(&state), static_ui_test_thread)
	defer {thread.join(worker); thread.destroy(worker)}
	_, _ = net.send_tcp(client, transmute([]byte)request)
	out := make([dynamic]byte, context.temp_allocator)
	buf: [4096]byte
	for {
		n, err := net.recv_tcp(client, buf[:])
		if err != nil || n <= 0 do break
		append(&out, ..buf[:n])
	}
	return string(out[:])
}

@(private = "file")
static_ui_test_hub_handler :: proc(ctx: rawptr, req: Request) -> Response {
	(^int)(ctx)^ += 1
	return Response{status = 200, content_type = "text/plain", body = "hub-route"}
}

@(private = "file")
static_ui_test_preview_handler :: proc(ctx: rawptr, req: Request, client: net.TCP_Socket) {
	(^int)(ctx)^ += 1
	write_http_response(client, Response{status = 404, content_type = "text/plain", body = "preview-only"})
}

@(private = "file")
static_ui_test_header :: proc(response, name: string) -> string {
	head := response[:strings.index(response, "\r\n\r\n")] if strings.contains(response, "\r\n\r\n") else response
	for line in strings.split_lines_iterator(&head) {
		colon := strings.index_byte(line, ':')
		if colon > 0 && strings.equal_fold(line[:colon], name) do return strings.trim_space(line[colon + 1:])
	}
	return ""
}

@(private = "file")
static_ui_test_body :: proc(response: string) -> string {
	idx := strings.index(response, "\r\n\r\n")
	return response[idx + 4:] if idx >= 0 else ""
}

@(test)
test_static_ui_relative_path :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	Case :: struct {path, rel: string, ok: bool}
	for c in ([]Case{
		{"/", "", true}, {"/index.html", "index.html", true}, {"/assets/app-1.js", "assets/app-1.js", true},
		{"//assets///app.js", "assets/app.js", true}, {"/chains/abc/", "chains/abc", true},
		{"/a%20b.txt", "a b.txt", true}, {"/%41ssets/x.js", "Assets/x.js", true},
		{"/%252e%252e/x", "%2e%2e/x", true}, // decoded once only: a literal "%2e%2e" name
		{"/..", "", false}, {"/../secret", "", false}, {"/assets/../../secret", "", false}, {"/./index.html", "", false},
		{"/%2e%2e/secret", "", false}, {"/%2E%2E%2Fsecret", "", false}, {"/.%2e/secret", "", false},
		{"/.env", "", false}, {"/assets/.git/config", "", false}, {"/%2eenv", "", false},
		{"/a%00b", "", false}, {"/a%0ab", "", false}, {"/a%7fb", "", false}, {"/..%5csecret", "", false}, {"/a\\b", "", false},
		{"/%zz", "", false}, {"/abc%", "", false}, {"/abc%4", "", false}, {"/%%41", "", false},
		{"index.html", "", false}, {"", "", false},
	}) {
		rel, ok := static_ui_relative_path(c.path)
		testing.expectf(t, ok == c.ok && rel == c.rel, "%q: got %q %v, want %q %v", c.path, rel, ok, c.rel, c.ok)
	}
}

@(test)
test_static_ui_content_type_and_cache_policy :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	Case :: struct {rel, content_type: string}
	for c in ([]Case{
		{"index.html", "text/html; charset=utf-8"}, {"assets/a.js", "text/javascript; charset=utf-8"},
		{"assets/a.MJS", "text/javascript; charset=utf-8"}, {"assets/a.css", "text/css; charset=utf-8"},
		{"a.json", "application/json"}, {"assets/a.js.map", "application/json"}, {"i.svg", "image/svg+xml"},
		{"i.png", "image/png"}, {"favicon.ico", "image/x-icon"}, {"i.webp", "image/webp"}, {"f.woff", "font/woff"},
		{"f.woff2", "font/woff2"}, {"manifest.webmanifest", "application/manifest+json"},
		{"robots.txt", "text/plain; charset=utf-8"}, {"LICENSE", "application/octet-stream"},
		{"a.b/LICENSE", "application/octet-stream"}, {"x.exe", "application/octet-stream"},
	}) {
		testing.expectf(t, static_ui_content_type(c.rel) == c.content_type, "%s: %s", c.rel, static_ui_content_type(c.rel))
	}
	testing.expect_value(t, static_ui_cache_control("assets/app-abc.js", false), STATIC_UI_CACHE_IMMUTABLE)
	for rel in ([]string{"index.html", "notification-sw.js", "manifest.webmanifest", "icons/icon.png"}) {
		testing.expect_value(t, static_ui_cache_control(rel, false), STATIC_UI_CACHE_REVALIDATE)
	}
	testing.expect_value(t, static_ui_cache_control("index.html", true), STATIC_UI_CACHE_REVALIDATE)

	// Only GET/HEAD outside /api and MCP discovery, and only when configured.
	testing.expect(t, static_ui_applies("/ui", "GET", "/") && static_ui_applies("/ui", "HEAD", "/chains"))
	testing.expect(t, !static_ui_applies("", "GET", "/"))
	for method in ([]string{"POST", "PUT", "PATCH", "DELETE", "OPTIONS", "get", "TRACE"}) do testing.expect(t, !static_ui_applies("/ui", method, "/"), method)
	for path in ([]string{"/api", "/api/", "/api/v1/nope", "/api/v2/x", "/.well-known/oauth-authorization-server"}) do testing.expect(t, !static_ui_applies("/ui", "GET", path), path)
	testing.expect(t, static_ui_applies("/ui", "GET", "/apiary"))
}

@(test)
test_static_ui_serves_files_with_types_caching_and_spa_fallback :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	base, root := static_ui_test_fixture(t)
	defer static_ui_test_cleanup(base)
	hub_calls := 0
	router := new_router()
	defer router_free(&router)
	router_add(&router, "GET", "/api/v1/me", rawptr(&hub_calls), static_ui_test_hub_handler)
	config := Server_Config{ui_origin = "https://hub.example", static_ui_dir = root}

	Case :: struct {target, content_type, cache, marker: string}
	for c in ([]Case{
		{"/", "text/html; charset=utf-8", "no-cache", "INDEX-MARKER"},
		{"/index.html", "text/html; charset=utf-8", "no-cache", "INDEX-MARKER"},
		{"/assets/app-abc123.js", "text/javascript; charset=utf-8", STATIC_UI_CACHE_IMMUTABLE, "ASSET-MARKER"},
		{"/assets/style-abc123.css?v=1", "text/css; charset=utf-8", STATIC_UI_CACHE_IMMUTABLE, "body{}"},
		{"/notification-sw.js", "text/javascript; charset=utf-8", "no-cache", "SW_MARKER"},
		{"/manifest.webmanifest", "application/manifest+json", "no-cache", "Heimdall"},
		{"/icons/icon.png", "image/png", "no-cache", "PNG"},
		// SPA fallback: client routes, directories and missing non-asset files.
		{"/chains/chain_1/tasks", "text/html; charset=utf-8", "no-cache", "INDEX-MARKER"},
		{"/icons", "text/html; charset=utf-8", "no-cache", "INDEX-MARKER"},
		{"/settings?tab=bridges", "text/html; charset=utf-8", "no-cache", "INDEX-MARKER"},
		{"/apiary", "text/html; charset=utf-8", "no-cache", "INDEX-MARKER"},
	}) {
		response := static_ui_test_request(t, &router, config, strings.concatenate({"GET ", c.target, " HTTP/1.1\r\nHost: hub.example\r\n\r\n"}))
		testing.expectf(t, strings.has_prefix(response, "HTTP/1.1 200"), "%s: %s", c.target, response)
		testing.expectf(t, static_ui_test_header(response, "Content-Type") == c.content_type, "%s: %s", c.target, static_ui_test_header(response, "Content-Type"))
		testing.expectf(t, static_ui_test_header(response, "Cache-Control") == c.cache, "%s: %s", c.target, static_ui_test_header(response, "Cache-Control"))
		testing.expectf(t, static_ui_test_header(response, "X-Content-Type-Options") == "nosniff", "%s nosniff", c.target)
		testing.expectf(t, strings.contains(static_ui_test_body(response), c.marker), "%s body", c.target)
	}

	// Missing hashed assets and every /api path keep the router's 404; API routes still win.
	for target in ([]string{"/assets/missing-123.js", "/assets", "/assets/", "/assets/sub/missing.css", "/api/v1/nope", "/api/v1", "/api", "/api/", "/api/other"}) {
		response := static_ui_test_request(t, &router, config, strings.concatenate({"GET ", target, " HTTP/1.1\r\nHost: hub.example\r\n\r\n"}))
		testing.expectf(t, strings.has_prefix(response, "HTTP/1.1 404"), "%s: %s", target, response)
		testing.expectf(t, strings.contains(response, "route not found"), "%s is the router's JSON 404", target)
		testing.expectf(t, !strings.contains(response, "INDEX-MARKER"), "%s must not fall back to index.html", target)
	}
	api := static_ui_test_request(t, &router, config, "GET /api/v1/me HTTP/1.1\r\nHost: hub.example\r\n\r\n")
	testing.expect(t, strings.has_prefix(api, "HTTP/1.1 200") && strings.contains(api, "hub-route"), api)
	testing.expect_value(t, hub_calls, 1)

	// HEAD: same headers and Content-Length, no body.
	head := static_ui_test_request(t, &router, config, "HEAD /assets/app-abc123.js HTTP/1.1\r\nHost: hub.example\r\n\r\n")
	testing.expect(t, strings.has_prefix(head, "HTTP/1.1 200"), head)
	testing.expect_value(t, static_ui_test_header(head, "Content-Length"), "27")
	testing.expect_value(t, len(STATIC_UI_TEST_ASSET), 27)
	testing.expect_value(t, static_ui_test_header(head, "Cache-Control"), STATIC_UI_CACHE_IMMUTABLE)
	testing.expect_value(t, static_ui_test_body(head), "")
	head_spa := static_ui_test_request(t, &router, config, "HEAD /chains HTTP/1.1\r\nHost: hub.example\r\n\r\n")
	testing.expect(t, strings.has_prefix(head_spa, "HTTP/1.1 200") && static_ui_test_body(head_spa) == "", head_spa)

	// Other methods never reach the static UI.
	for request in ([]string{
		"POST / HTTP/1.1\r\nHost: hub.example\r\nContent-Length: 0\r\n\r\n",
		"PUT /index.html HTTP/1.1\r\nHost: hub.example\r\nContent-Length: 0\r\n\r\n",
		"DELETE /assets/app-abc123.js HTTP/1.1\r\nHost: hub.example\r\n\r\n",
	}) {
		response := static_ui_test_request(t, &router, config, request)
		testing.expectf(t, strings.has_prefix(response, "HTTP/1.1 404") && !strings.contains(response, "MARKER"), "%s: %s", request, response)
	}
}

@(test)
test_static_ui_rejects_traversal_hidden_files_and_symlinks :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	base, root := static_ui_test_fixture(t)
	defer static_ui_test_cleanup(base)
	router := new_router()
	defer router_free(&router)
	config := Server_Config{ui_origin = "https://hub.example", static_ui_dir = root}
	refused := []string{
		"/../secret.txt", "/assets/../../secret.txt", "/%2e%2e/secret.txt", "/%2E%2E%2Fsecret.txt",
		"/.%2e/secret.txt", "/..%2f..%2fsecret.txt", "/..%5csecret.txt", "/%5c..%5csecret.txt",
		"/index.html%00.js", "/a%0d%0aX-Injected:%201", "/%zz", "/abc%", "/.env", "/%2eenv",
		// Symlinks below the root are refused even where the SPA fallback would apply.
		"/link.txt", "/linkdir/secret.txt", "/linkdir/dist/index.html", "/assets/evil.js",
	}
	for target in refused {
		response := static_ui_test_request(t, &router, config, strings.concatenate({"GET ", target, " HTTP/1.1\r\nHost: hub.example\r\n\r\n"}))
		testing.expectf(t, strings.has_prefix(response, "HTTP/1.1 404"), "%s: %s", target, response)
		testing.expectf(t, !strings.contains(response, STATIC_UI_TEST_SECRET) && !strings.contains(response, STATIC_UI_TEST_HIDDEN), "%s leaked", target)
		testing.expectf(t, !strings.contains(response, "INDEX-MARKER"), "%s: a refused path is not the SPA fallback", target)
		testing.expectf(t, static_ui_test_header(response, "X-Injected") == "", "%s injected a header", target)
	}
	// Names that only look like traversal stay inside the root (decoded once).
	for target in ([]string{"/%252e%252e/secret.txt", "//etc/passwd", "/secret.txt"}) {
		response := static_ui_test_request(t, &router, config, strings.concatenate({"GET ", target, " HTTP/1.1\r\nHost: hub.example\r\n\r\n"}))
		testing.expectf(t, !strings.contains(response, STATIC_UI_TEST_SECRET) && !strings.contains(response, "root:"), "%s leaked", target)
		testing.expectf(t, strings.contains(response, "INDEX-MARKER"), "%s: missing in the root, so the SPA page", target)
	}
}

// Preview origin and App hosts are dispatched before anything else and never
// see a static UI file, with the static UI enabled for the Hub host.
@(test)
test_static_ui_never_served_on_preview_origin_or_app_hosts :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	base, root := static_ui_test_fixture(t)
	defer static_ui_test_cleanup(base)
	preview_calls, hub_calls := 0, 0
	router := new_router()
	defer router_free(&router)
	router_add(&router, "GET", "/api/v1/me", rawptr(&hub_calls), static_ui_test_hub_handler)
	gateway := App_Gateway{}
	config := Server_Config{
		ui_origin = "https://hub.example",
		preview_origin = "https://preview.example",
		preview_ctx = rawptr(&preview_calls),
		preview_handler = static_ui_test_preview_handler,
		app_hosts = domain.App_Hosts{suffix = "-app.example.com"},
		app_gateway = &gateway,
		static_ui_dir = root,
	}
	paths := []string{"/", "/index.html", "/assets/app-abc123.js", "/chains/x", "/manifest.webmanifest", "/notification-sw.js"}
	for path in paths {
		for host in ([]string{"preview.example", "PREVIEW.example:443"}) {
			response := static_ui_test_request(t, &router, config, strings.concatenate({"GET ", path, " HTTP/1.1\r\nHost: ", host, "\r\n\r\n"}))
			testing.expectf(t, strings.has_prefix(response, "HTTP/1.1 404") && strings.contains(response, "preview-only"), "%s %s: %s", host, path, response)
			testing.expectf(t, !strings.contains(response, "MARKER"), "%s %s served a UI file", host, path)
		}
		// App hosts no app has (the gateway answers without looking anything up).
		for host in ([]string{"www-app.example.com", "abcd2345-app.example.com:8443", "abcd2345-app.example.com."}) {
			response := static_ui_test_request(t, &router, config, strings.concatenate({"GET ", path, " HTTP/1.1\r\nHost: ", host, "\r\n\r\n"}))
			testing.expectf(t, strings.has_prefix(response, "HTTP/1.1 404") && strings.contains(response, "There is no app at this address"), "%s %s: %s", host, path, response)
			testing.expectf(t, !strings.contains(response, "MARKER"), "%s %s served a UI file", host, path)
		}
		// An app page's request to the Hub host is refused before routing.
		from_app := static_ui_test_request(t, &router, config, strings.concatenate({"GET ", path, " HTTP/1.1\r\nHost: hub.example\r\nOrigin: https://abcd2345-app.example.com\r\n\r\n"}))
		testing.expectf(t, strings.has_prefix(from_app, "HTTP/1.1 403") && !strings.contains(from_app, "MARKER"), "app Origin %s: %s", path, from_app)
	}
	testing.expect_value(t, preview_calls, 2 * len(paths))
	testing.expect_value(t, hub_calls, 0)
	// The same requests on the Hub host do get the UI.
	hub := static_ui_test_request(t, &router, config, "GET /assets/app-abc123.js HTTP/1.1\r\nHost: hub.example\r\n\r\n")
	testing.expect(t, strings.has_prefix(hub, "HTTP/1.1 200") && strings.contains(hub, "ASSET-MARKER"), hub)
}

// Default (no directory): nothing changes, every non-API path stays a 404.
@(test)
test_static_ui_disabled_by_default :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	base, _ := static_ui_test_fixture(t)
	defer static_ui_test_cleanup(base)
	router := new_router()
	defer router_free(&router)
	config := Server_Config{ui_origin = "https://hub.example"}
	for target in ([]string{"/", "/index.html", "/assets/app-abc123.js", "/chains/x"}) {
		response := static_ui_test_request(t, &router, config, strings.concatenate({"GET ", target, " HTTP/1.1\r\nHost: hub.example\r\n\r\n"}))
		testing.expectf(t, strings.has_prefix(response, "HTTP/1.1 404") && strings.contains(response, "route not found"), "%s: %s", target, response)
	}
}
