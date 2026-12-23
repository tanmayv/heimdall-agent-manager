// Worker client (C1.2): the hub's only way to reach the Cloudflare Worker that runs
// each user's remote bridge (deploy/cloudflare, C2). The hub's credential reaches
// exactly four operations (P-cloud3 §4.1 item 6), so Remote_Worker_Op is an enum of
// exactly those four and the route is built only from it; no caller can name a path.
//
//   POST /v1/u/<owner>/start    -> {state, start_id, boot_verifier}
//   POST /v1/u/<owner>/stop     -> {state}
//   POST /v1/u/<owner>/destroy  -> {state}
//   GET  /v1/u/<owner>/status   -> {state, start_id, boot_verifier, enrolled, state_lost, last_restore, generation}
//
// Schemas: docs/plans/c2-cloudflare-worker-increments.md §2.1.
//
// Auth: Authorization: Bearer <HEIMDALL_REMOTE_WORKER_KEY>. The key is never logged
// and never in an error. Retries: 5xx and transport failures (timeouts, connect,
// receive) are retried with bounded attempts and backoff; 4xx is permanent. All four
// operations are idempotent on the Worker (start returns the running container's
// start id; stop, destroy and status are naturally idempotent), so a retry after a
// response was lost (may_have_sent) is safe. The Worker keeps the boot verifier for
// the life of a start and repeats it on every start and in status (C2 plan rev 3), so
// a retried start still returns it.
package remote_bridge

import "core:encoding/json"
import "core:fmt"
import "core:log"
import "core:strings"
import "core:time"
import httpc "odin_test:lib/httpc"

Remote_Worker_Op :: enum u8 {
	Start,
	Stop,
	Status,
	Destroy,
}

@(rodata)
WORKER_OP_NAME := [Remote_Worker_Op]string {
	.Start   = "start",
	.Stop    = "stop",
	.Status  = "status",
	.Destroy = "destroy",
}

@(rodata)
WORKER_OP_METHOD := [Remote_Worker_Op]httpc.Method {
	.Start   = .POST,
	.Stop    = .POST,
	.Status  = .GET,
	.Destroy = .POST,
}

// Per-op total timeouts. Start covers a cold container start (C0: 22.7-27.9 s, p95 25.7 s).
@(rodata)
WORKER_OP_TIMEOUT_MS := [Remote_Worker_Op]int {
	.Start   = 60_000,
	.Stop    = 15_000,
	.Status  = 10_000,
	.Destroy = 30_000,
}

WORKER_MAX_ATTEMPTS :: 3
WORKER_BACKOFF_MS :: 500 // doubled after each failed attempt
WORKER_KEY_MIN_LEN :: 32 // the Worker refuses shorter keys too

// Worker_Send performs one HTTP exchange. The body it returns is in temp memory.
// Tests script it; production uses httpc.send.
Worker_Send :: proc(ctx: rawptr, req: httpc.Request) -> (status: int, body: string, may_have_sent: bool, err: httpc.Error)

// Worker_Sleep waits between attempts (tests record instead of sleeping).
Worker_Sleep :: proc(ctx: rawptr, ms: int)

Worker_Client :: struct {
	enabled:         bool,
	disabled_reason: string, // why it is disabled; names the settings, never a value
	base:            httpc.Url,
	key:             string, // secret; never logged
	send:            Worker_Send,
	send_ctx:        rawptr,
	sleep:           Worker_Sleep,
	sleep_ctx:       rawptr,
	max_attempts:    int,
	backoff_ms:      int,
	timeout_ms:      int, // >0 replaces WORKER_OP_TIMEOUT_MS (keepalive reads); 0 = per op
}

Worker_Error :: enum u8 {
	None,
	Disabled,      // not configured; see disabled_reason
	Invalid_Owner, // owner id outside the Worker's alphabet
	Unauthorized,  // 401/403: the key is wrong, or the route does not exist on the Worker
	Rejected,      // another 4xx: permanent
	Unavailable,   // 5xx or transport failure on every attempt
	Bad_Response,  // 2xx whose body is not the documented schema
}

Worker_Result :: struct {
	err:           Worker_Error,
	status:        int, // last HTTP status (0 when none arrived)
	attempts:      int,
	may_have_sent: bool, // the last attempt may have reached the Worker
	message:       string, // for logs and operators; never contains the key (temp)
}

Worker_Start :: struct {
	state:         string,
	start_id:      string,
	// SHA-256 of this start's boot token (C3 checks the container against it).
	boot_verifier: string,
}

Worker_Status :: struct {
	state:         string,
	start_id:      string,
	boot_verifier: string, // "" while stopped
	enrolled:     bool,
	state_lost:   bool,
	last_restore: string,
	generation:   i64,
}

@(private = "file")
http_send :: proc(ctx: rawptr, req: httpc.Request) -> (int, string, bool, httpc.Error) {
	resp, err := httpc.send(req, context.temp_allocator)
	return resp.status, string(resp.body), resp.may_have_sent, err
}

@(private = "file")
real_sleep :: proc(ctx: rawptr, ms: int) {
	time.sleep(time.Duration(ms) * time.Millisecond)
}

// valid_worker_owner mirrors the Worker's owner check (^[A-Za-z0-9_-]{1,128}$).
valid_worker_owner :: proc(owner: string) -> bool {
	if len(owner) == 0 || len(owner) > 128 do return false
	for c in transmute([]u8)owner {
		switch c {
		case 'A' ..= 'Z', 'a' ..= 'z', '0' ..= '9', '_', '-':
		case:
			return false
		}
	}
	return true
}

@(private)
loopback_host :: proc(rest: string) -> bool {
	host := rest
	if i := strings.index_any(host, ":/"); i >= 0 do host = host[:i]
	return host == "127.0.0.1" || host == "localhost" || host == "[::1]"
}

// new_worker_client builds the client from configuration. A missing URL or key, a
// short key, an unparsable URL, or plain http to a non-loopback host gives a
// disabled client whose disabled_reason says what to set. Neither value is logged.
new_worker_client :: proc(url, key: string) -> Worker_Client {
	c := Worker_Client {
		send         = http_send,
		sleep        = real_sleep,
		max_attempts = WORKER_MAX_ATTEMPTS,
		backoff_ms   = WORKER_BACKOFF_MS,
	}
	base := strings.trim_right(strings.trim_space(url), "/")
	k := strings.trim_space(key)
	switch {
	case base == "" && k == "":
		c.disabled_reason = "remote bridges are not configured: set HEIMDALL_REMOTE_WORKER_URL and HEIMDALL_REMOTE_WORKER_KEY (or _FILE)"
		return c
	case base == "":
		c.disabled_reason = "remote bridges are not configured: HEIMDALL_REMOTE_WORKER_URL (--remote-worker-url) is missing"
		return c
	case k == "":
		c.disabled_reason = "remote bridges are not configured: HEIMDALL_REMOTE_WORKER_KEY (or HEIMDALL_REMOTE_WORKER_KEY_FILE) is missing"
		return c
	case len(k) < WORKER_KEY_MIN_LEN:
		c.disabled_reason = "remote bridges are disabled: HEIMDALL_REMOTE_WORKER_KEY must be at least 32 characters"
		return c
	}
	if strings.has_prefix(base, "http://") {
		if !loopback_host(base[len("http://"):]) {
			c.disabled_reason = "remote bridges are disabled: HEIMDALL_REMOTE_WORKER_URL must use https (http only for loopback)"
			return c
		}
	} else if !strings.has_prefix(base, "https://") {
		c.disabled_reason = "remote bridges are disabled: HEIMDALL_REMOTE_WORKER_URL must be an https URL"
		return c
	}
	parsed, err := httpc.parse_url(base, context.allocator)
	if err != .None {
		c.disabled_reason = "remote bridges are disabled: HEIMDALL_REMOTE_WORKER_URL is not a valid URL"
		return c
	}
	c.base = parsed
	c.key = strings.clone(k)
	c.enabled = true
	return c
}

worker_client_destroy :: proc(c: ^Worker_Client) {
	httpc.url_destroy(&c.base)
	delete(c.key)
	c.key = ""
	c.enabled = false
}

@(private = "file")
retryable_transport :: proc(err: httpc.Error) -> bool {
	#partial switch err {
	case .Dns, .Connect, .Tls, .Timeout, .Send, .Recv, .Protocol, .Aborted:
		return true
	}
	return false
}

// worker_call runs one operation with retries and returns the 2xx body (temp).
// Exported for tests of the request shape; callers use worker_start and friends.
worker_call :: proc(c: ^Worker_Client, owner: string, op: Remote_Worker_Op) -> (body: string, res: Worker_Result) {
	if !c.enabled {
		res.err = .Disabled
		res.message = c.disabled_reason
		return
	}
	if !valid_worker_owner(owner) {
		res.err = .Invalid_Owner
		res.message = "remote worker: invalid owner id"
		return
	}
	auth := fmt.tprintf("Bearer %s", c.key)
	headers := []httpc.Header{{name = "Authorization", value = auth}, {name = "Accept", value = "application/json"}}
	path := []string{"v1", "u", owner, WORKER_OP_NAME[op]}
	req := httpc.Request {
		method        = WORKER_OP_METHOD[op],
		url           = c.base,
		path          = path,
		headers       = headers,
		timeout_ms    = c.timeout_ms if c.timeout_ms > 0 else WORKER_OP_TIMEOUT_MS[op],
		max_redirects = 0, // never follow a redirect with the key attached
	}
	if op != .Status do req.body = httpc.raw_body("application/json", transmute([]byte)string("{}")) // nothing from callers
	attempts := max(c.max_attempts, 1)
	backoff := c.backoff_ms
	for attempt in 1 ..= attempts {
		status, resp_body, sent, err := c.send(c.send_ctx, req)
		res.attempts = attempt
		res.status = status
		res.may_have_sent = sent
		switch {
		case err == .None && status >= 200 && status < 300:
			res.err = .None
			return resp_body, res
		case err == .None && (status == 401 || status == 403):
			res.err = .Unauthorized
			res.message = fmt.tprintf("remote worker %s: refused (HTTP %d)", WORKER_OP_NAME[op], status)
			log.warn(res.message)
			return
		case err == .None && status >= 400 && status < 500:
			res.err = .Rejected
			res.message = fmt.tprintf("remote worker %s: rejected (HTTP %d)", WORKER_OP_NAME[op], status)
			log.warn(res.message)
			return
		case err == .None:
			res.message = fmt.tprintf("remote worker %s: HTTP %d", WORKER_OP_NAME[op], status)
		case retryable_transport(err):
			res.message = fmt.tprintf("remote worker %s: %s", WORKER_OP_NAME[op], httpc.error_string(err))
		case:
			// Not retryable (invalid request, certificate, local setup): permanent.
			res.err = .Unavailable
			res.message = fmt.tprintf("remote worker %s: %s", WORKER_OP_NAME[op], httpc.error_string(err))
			log.warn(res.message)
			return
		}
		if attempt < attempts {
			c.sleep(c.sleep_ctx, backoff)
			backoff *= 2
		}
	}
	res.err = .Unavailable
	res.message = fmt.tprintf("%s (after %d attempts)", res.message, res.attempts)
	log.warn(res.message)
	return
}

@(private = "file")
json_str :: proc(obj: json.Object, key: string) -> (string, bool) {
	v, present := obj[key]
	if !present do return "", false
	#partial switch x in v {
	case json.String:
		return string(x), true
	case json.Null:
		return "", true
	}
	return "", false
}

@(private = "file")
parse_object :: proc(body: string) -> (json.Object, json.Value, bool) {
	v, err := json.parse_string(body, allocator = context.temp_allocator)
	if err != .None do return nil, nil, false
	obj, is_obj := v.(json.Object)
	return obj, v, is_obj
}

@(private = "file")
bad_response :: proc(res: ^Worker_Result, op: Remote_Worker_Op) {
	res.err = .Bad_Response
	res.message = fmt.tprintf("remote worker %s: unexpected response", WORKER_OP_NAME[op])
	log.warn(res.message)
}

// worker_start asks the Worker to start the owner's container (idempotent).
// Strings in the result are temp-allocated.
worker_start :: proc(c: ^Worker_Client, owner: string) -> (out: Worker_Start, res: Worker_Result) {
	body: string
	body, res = worker_call(c, owner, .Start)
	if res.err != .None do return
	obj, _, ok := parse_object(body)
	if !ok {bad_response(&res, .Start); return}
	ok_state, ok_id, ok_ver: bool
	out.state, ok_state = json_str(obj, "state")
	out.start_id, ok_id = json_str(obj, "start_id")
	out.boot_verifier, ok_ver = json_str(obj, "boot_verifier")
	if !ok_state || !ok_id || !ok_ver || out.state == "" {bad_response(&res, .Start); return}
	return
}

// worker_stop signals the owner's container to drain and stop (idempotent).
worker_stop :: proc(c: ^Worker_Client, owner: string) -> (state: string, res: Worker_Result) {
	return worker_state_only(c, owner, .Stop)
}

// worker_destroy hard-stops the container and deletes its Worker-side state.
worker_destroy :: proc(c: ^Worker_Client, owner: string) -> (state: string, res: Worker_Result) {
	return worker_state_only(c, owner, .Destroy)
}

@(private = "file")
worker_state_only :: proc(c: ^Worker_Client, owner: string, op: Remote_Worker_Op) -> (state: string, res: Worker_Result) {
	body: string
	body, res = worker_call(c, owner, op)
	if res.err != .None do return
	obj, _, ok := parse_object(body)
	if !ok {bad_response(&res, op); return}
	state, ok = json_str(obj, "state")
	if !ok || state == "" {bad_response(&res, op); return}
	return
}

// worker_status reads the owner's container and state-store status.
worker_status :: proc(c: ^Worker_Client, owner: string) -> (out: Worker_Status, res: Worker_Result) {
	body: string
	body, res = worker_call(c, owner, .Status)
	if res.err != .None do return
	obj, _, ok := parse_object(body)
	if !ok {bad_response(&res, .Status); return}
	ok_state, ok_id, ok_ver, ok_restore: bool
	out.state, ok_state = json_str(obj, "state")
	out.start_id, ok_id = json_str(obj, "start_id")
	out.boot_verifier, ok_ver = json_str(obj, "boot_verifier")
	out.last_restore, ok_restore = json_str(obj, "last_restore")
	enrolled, e_ok := obj["enrolled"].(json.Boolean)
	lost, l_ok := obj["state_lost"].(json.Boolean)
	gen_ok := false
	#partial switch g in obj["generation"] {
	case json.Integer:
		out.generation = i64(g); gen_ok = true
	case json.Float:
		out.generation = i64(g); gen_ok = f64(i64(g)) == f64(g)
	}
	if !ok_state || !ok_id || !ok_ver || !ok_restore || !e_ok || !l_ok || !gen_ok || out.state == "" {bad_response(&res, .Status); return}
	out.enrolled = bool(enrolled)
	out.state_lost = bool(lost)
	return
}
