package http

import "core:os"
import "core:strings"
import contracts "odin_test:contracts"

// Optional static Web UI on the Hub host (--static-ui-dir / HEIMDALL_STATIC_UI_DIR).
//
// Lets a single Hub container serve the built UI bundle (dist/) next to /api/v1,
// so a homelab reverse proxy needs one upstream. Off unless the operator sets
// the directory; app.validate_static_ui_dir checks it (absolute, a directory
// holding a regular index.html) before the server starts.
//
// Security boundary (see handle_client): this runs only after the App-host,
// app-Origin and preview-origin dispatch returned, after CSRF, after the
// upgrade/raw routes, and only when router_dispatch_matched found NO route. It
// never sees /api or /api/** (unknown API paths keep the router's 404), MCP
// discovery paths, or any method other than GET and HEAD. It serves bytes of
// regular files under the root, nothing else:
//   - the path is strictly percent-decoded once; malformed escapes, NUL and
//     other control bytes, backslashes, "." / ".." and dot-file segments fail;
//   - every component below the root is lstat'ed and a symlink anywhere fails,
//     so nothing outside the root can be reached by a link either;
//   - a refused path is the router's 404, never the SPA fallback.

ROUTE_STATIC_UI :: "static_ui"
STATIC_UI_INDEX :: "index.html"
// Larger than any bundle chunk; a file above it is refused, not streamed.
STATIC_UI_MAX_FILE_BYTES :: 32 * 1024 * 1024
STATIC_UI_CACHE_IMMUTABLE :: "public, max-age=31536000, immutable"
STATIC_UI_CACHE_REVALIDATE :: "no-cache"

// static_ui_applies: whether an unmatched Hub-host request may be answered
// from the static UI at all.
static_ui_applies :: proc(root, method, path: string) -> bool {
	if root == "" do return false
	if method != "GET" && method != "HEAD" do return false
	if path == "/api" || strings.has_prefix(path, "/api/") do return false
	if mcp_discovery_path(path) do return false
	return true
}

// static_ui_response answers a request static_ui_applies admitted. served is
// false when the path is refused or nothing fits; the caller then keeps the
// router's 404. Allocates from context.allocator (the request arena).
static_ui_response :: proc(root, method, path: string) -> (resp: Response, served: bool) {
	rel, rel_ok := static_ui_relative_path(path)
	if !rel_ok do return {}, false
	if rel != "" {
		data, lookup := static_ui_read(root, rel)
		switch lookup {
		case .Found: return static_ui_file_response(method, rel, data, false), true
		case .Refused: return {}, false
		case .Missing:
		}
	}
	// Hashed bundle files are never answered with the SPA page: a stale chunk
	// must 404 so the browser does not execute HTML as script.
	if rel == "assets" || strings.has_prefix(rel, "assets/") do return {}, false
	// SPA fallback: "/" and client-side routes get index.html.
	index, lookup := static_ui_read(root, STATIC_UI_INDEX)
	if lookup != .Found do return {}, false
	return static_ui_file_response(method, STATIC_UI_INDEX, index, true), true
}

// static_ui_relative_path turns a request path into a root-relative path of
// clean segments joined by "/" ("" for the root). ok is false for anything
// that could name a file outside the root or a hidden one. Scratch and the
// result come from context.allocator (the request arena in handle_client).
static_ui_relative_path :: proc(path: string) -> (rel: string, ok: bool) {
	if !strings.has_prefix(path, "/") do return "", false
	decoded := static_ui_percent_decode(path) or_return
	for c in transmute([]byte)decoded {
		if c < 0x20 || c == 0x7f || c == '\\' do return "", false
	}
	segments := make([dynamic]string, 0, 8)
	rest := decoded
	for segment in strings.split_iterator(&rest, "/") {
		if segment == "" do continue
		// Covers "." and ".." and every hidden file or directory (.git, .env).
		if segment[0] == '.' do return "", false
		append(&segments, segment)
	}
	return strings.join(segments[:], "/"), true
}

// static_ui_percent_decode decodes %XX escapes once. Unlike core:net it treats
// "%%" and any escape without two hex digits as malformed rather than guessing.
static_ui_percent_decode :: proc(s: string) -> (string, bool) {
	hex :: proc(c: byte) -> (byte, bool) {
		switch c {
		case '0' ..= '9': return c - '0', true
		case 'a' ..= 'f': return c - 'a' + 10, true
		case 'A' ..= 'F': return c - 'A' + 10, true
		}
		return 0, false
	}
	if strings.index_byte(s, '%') < 0 do return s, true
	out := make([dynamic]byte, 0, len(s))
	for i := 0; i < len(s); i += 1 {
		if s[i] != '%' {
			append(&out, s[i])
			continue
		}
		if i + 2 >= len(s) {
			delete(out)
			return "", false
		}
		hi, hi_ok := hex(s[i + 1])
		lo, lo_ok := hex(s[i + 2])
		if !hi_ok || !lo_ok {
			delete(out)
			return "", false
		}
		append(&out, hi << 4 | lo)
		i += 2
	}
	return string(out[:]), true
}

Static_UI_Lookup :: enum { Missing, Found, Refused }

// static_ui_read reads root/rel after lstat'ing every component: a symlink,
// a non-regular file or an oversized one is Refused; an absent path or one
// that names a directory is Missing (eligible for the SPA fallback).
static_ui_read :: proc(root, rel: string) -> (data: []byte, lookup: Static_UI_Lookup) {
	current := root
	rest := rel
	for segment in strings.split_iterator(&rest, "/") {
		current = strings.concatenate({current, "/", segment})
		info, err := os.lstat(current, context.allocator)
		if err != nil {
			if general, is_general := err.(os.General_Error); is_general && general == .Not_Exist do return nil, .Missing
			return nil, .Refused
		}
		last := rest == ""
		#partial switch info.type {
		case .Symlink: return nil, .Refused
		case .Directory:
			if last do return nil, .Missing
		case .Regular:
			if !last do return nil, .Missing // a file used as a directory
			if info.size < 0 || info.size > STATIC_UI_MAX_FILE_BYTES do return nil, .Refused
		case: return nil, .Refused
		}
	}
	bytes, read_err := os.read_entire_file_from_path(current, context.allocator)
	if read_err != nil do return nil, .Refused
	return bytes, .Found
}

static_ui_file_response :: proc(method, rel: string, data: []byte, fallback: bool) -> Response {
	headers := make([]contracts.HTTP_Header, 2)
	headers[0] = {"Cache-Control", static_ui_cache_control(rel, fallback)}
	headers[1] = {"X-Content-Type-Options", "nosniff"}
	return Response{
		status = 200,
		content_type = static_ui_content_type(rel),
		body = string(data),
		headers = headers,
		omit_body = method == "HEAD",
	}
}

// static_ui_cache_control: content-hashed /assets/* are immutable; the entry
// points (index.html, notification-sw.js, manifest.webmanifest), the SPA
// fallback and every other unhashed file revalidate so a deploy shows at once.
static_ui_cache_control :: proc(rel: string, fallback: bool) -> string {
	if !fallback && strings.has_prefix(rel, "assets/") do return STATIC_UI_CACHE_IMMUTABLE
	return STATIC_UI_CACHE_REVALIDATE
}

static_ui_content_type :: proc(rel: string) -> string {
	dot := strings.last_index_byte(rel, '.')
	if dot < 0 || strings.index_byte(rel[dot:], '/') >= 0 do return "application/octet-stream"
	switch strings.to_lower(rel[dot:]) {
	case ".html":        return "text/html; charset=utf-8"
	case ".js", ".mjs":  return "text/javascript; charset=utf-8"
	case ".css":         return "text/css; charset=utf-8"
	case ".json", ".map": return "application/json"
	case ".webmanifest": return "application/manifest+json"
	case ".svg":         return "image/svg+xml"
	case ".png":         return "image/png"
	case ".jpg", ".jpeg": return "image/jpeg"
	case ".gif":         return "image/gif"
	case ".ico":         return "image/x-icon"
	case ".webp":        return "image/webp"
	case ".woff":        return "font/woff"
	case ".woff2":       return "font/woff2"
	case ".ttf":         return "font/ttf"
	case ".wasm":        return "application/wasm"
	case ".txt":         return "text/plain; charset=utf-8"
	}
	return "application/octet-stream"
}
