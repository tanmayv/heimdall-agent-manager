package remote_bridge

import "core:log"
import "core:strings"
import "core:testing"
import httpc "odin_test:lib/httpc"

@(private = "file")
TEST_KEY :: "hubkey-0123456789abcdef0123456789abcdef"

@(private = "file")
Step :: struct {
	status: int,
	body:   string,
	sent:   bool,
	err:    httpc.Error,
}

@(private = "file")
Seen :: struct {
	method:        httpc.Method,
	url:           string,
	path:          string,
	auth:          string,
	timeout_ms:    int,
	max_redirects: int,
	body:          string,
	has_body:      bool,
}

@(private = "file")
Script :: struct {
	steps:  []Step,
	next:   int,
	seen:   [dynamic]Seen,
	sleeps: [dynamic]int,
}

@(private = "file")
scripted :: proc(ctx: rawptr, req: httpc.Request) -> (int, string, bool, httpc.Error) {
	s := (^Script)(ctx)
	seen := Seen {
		method        = req.method,
		url           = httpc.url_string(req.url),
		path          = strings.join(req.path, "/", context.temp_allocator),
		timeout_ms    = req.timeout_ms,
		max_redirects = req.max_redirects,
	}
	for h in req.headers do if h.name == "Authorization" do seen.auth = strings.clone(h.value, context.temp_allocator)
	if raw, ok := req.body.(httpc.Raw_Body); ok {
		seen.body = strings.clone(string(raw.bytes), context.temp_allocator)
		seen.has_body = true
	}
	append(&s.seen, seen)
	step := s.steps[min(s.next, len(s.steps) - 1)]
	s.next += 1
	return step.status, step.body, step.sent, step.err
}

@(private = "file")
record_sleep :: proc(ctx: rawptr, ms: int) {
	append(&(^Script)(ctx).sleeps, ms)
}

@(private = "file")
test_client :: proc(s: ^Script) -> Worker_Client {
	c := new_worker_client("https://rb.example.test/", TEST_KEY)
	c.send = scripted
	c.send_ctx = s
	c.sleep = record_sleep
	c.sleep_ctx = s
	return c
}

@(private = "file")
script_destroy :: proc(s: ^Script) {
	delete(s.seen)
	delete(s.sleeps)
}

@(private = "file")
Log_Capture :: struct {
	b: strings.Builder,
}

@(private = "file")
capture_logger :: proc(cap: ^Log_Capture) -> log.Logger {
	return log.Logger {
		procedure = proc(data: rawptr, level: log.Level, text: string, options: log.Options, location := #caller_location) {
			c := (^Log_Capture)(data)
			strings.write_string(&c.b, text)
			strings.write_byte(&c.b, '\n')
		},
		data = cap,
		lowest_level = .Debug,
	}
}

@(test)
test_worker_request_shape_per_op :: proc(t: ^testing.T) {
	OK_BODY :: `{"state":"running","start_id":"s1","boot_verifier":"v1","enrolled":false,"state_lost":false,"last_restore":"none","generation":0}`
	s := Script{steps = []Step{{status = 200, body = OK_BODY, sent = true}}}
	defer script_destroy(&s)
	c := test_client(&s)
	defer worker_client_destroy(&c)
	_, r1 := worker_start(&c, "usr_a")
	_, r2 := worker_stop(&c, "usr_a")
	_, r3 := worker_status(&c, "usr_a")
	_, r4 := worker_destroy(&c, "usr_a")
	for r in ([]Worker_Result{r1, r2, r3, r4}) do testing.expect_value(t, r.err, Worker_Error.None)
	testing.expect_value(t, len(s.seen), 4)
	want := [4]struct {
		method:  httpc.Method,
		path:    string,
		timeout: int,
	}{{.POST, "v1/u/usr_a/start", 60_000}, {.POST, "v1/u/usr_a/stop", 15_000}, {.GET, "v1/u/usr_a/status", 10_000}, {.POST, "v1/u/usr_a/destroy", 30_000}}
	for w, i in want {
		got := s.seen[i]
		testing.expect_value(t, got.method, w.method)
		testing.expect_value(t, got.path, w.path)
		testing.expect_value(t, got.timeout_ms, w.timeout)
		testing.expect_value(t, got.auth, "Bearer " + TEST_KEY)
		testing.expect_value(t, got.max_redirects, 0)
		testing.expect(t, strings.has_prefix(got.url, "https://rb.example.test"), got.url)
		// POSTs carry an empty object; nothing from callers. GET has no body.
		testing.expect_value(t, got.has_body, w.method == .POST)
		if w.method == .POST do testing.expect_value(t, got.body, "{}")
	}
}

@(test)
test_worker_only_four_ops :: proc(t: ^testing.T) {
	testing.expect_value(t, len(Remote_Worker_Op), 4)
	names: [dynamic]string
	defer delete(names)
	for op in Remote_Worker_Op do append(&names, WORKER_OP_NAME[op])
	testing.expect_value(t, strings.join(names[:], ",", context.temp_allocator), "start,stop,status,destroy")
	// The owner is the only caller-supplied part of the path, and it is checked.
	s := Script{steps = []Step{{status = 200, body = `{"state":"stopped"}`, sent = true}}}
	defer script_destroy(&s)
	c := test_client(&s)
	defer worker_client_destroy(&c)
	for bad in ([]string{"", "..", "a/b", "a.b", "a:b", "usr a", "é", strings.repeat("x", 129, context.temp_allocator)}) {
		_, r := worker_stop(&c, bad)
		testing.expectf(t, r.err == .Invalid_Owner, "owner %q: %v", bad, r.err)
	}
	testing.expect_value(t, len(s.seen), 0)
	_, ok := worker_stop(&c, strings.repeat("x", 128, context.temp_allocator))
	testing.expect_value(t, ok.err, Worker_Error.None)
}

@(test)
test_worker_retries_503_then_succeeds :: proc(t: ^testing.T) {
	s := Script{steps = []Step{{status = 503, body = `{"error":"draining"}`, sent = true}, {status = 200, body = `{"state":"draining"}`, sent = true}}}
	defer script_destroy(&s)
	c := test_client(&s)
	defer worker_client_destroy(&c)
	state, r := worker_stop(&c, "usr_a")
	testing.expect_value(t, r.err, Worker_Error.None)
	testing.expect_value(t, state, "draining")
	testing.expect_value(t, r.attempts, 2)
	testing.expect_value(t, len(s.sleeps), 1)
	testing.expect_value(t, s.sleeps[0], WORKER_BACKOFF_MS)
}

@(test)
test_worker_retries_timeout_after_may_have_sent :: proc(t: ^testing.T) {
	// The first start timed out after the request may have reached the Worker; the
	// retry is safe because start is idempotent, and it repeats the same verifier.
	s := Script{steps = []Step{{err = .Timeout, sent = true}, {status = 200, body = `{"state":"running","start_id":"s1","boot_verifier":"v1"}`, sent = true}}}
	defer script_destroy(&s)
	c := test_client(&s)
	defer worker_client_destroy(&c)
	out, r := worker_start(&c, "usr_a")
	testing.expect_value(t, r.err, Worker_Error.None)
	testing.expect_value(t, r.attempts, 2)
	testing.expect_value(t, out.start_id, "s1")
	testing.expect_value(t, out.boot_verifier, "v1")
}

@(test)
test_worker_no_retry_on_4xx :: proc(t: ^testing.T) {
	cases := []struct {
		status: int,
		want:   Worker_Error,
	}{{400, .Rejected}, {404, .Rejected}, {409, .Rejected}, {413, .Rejected}, {401, .Unauthorized}, {403, .Unauthorized}}
	for tc in cases {
		s := Script{steps = []Step{{status = tc.status, body = `{"error":"x"}`, sent = true}, {status = 200, body = `{"state":"stopped"}`, sent = true}}}
		c := test_client(&s)
		_, r := worker_stop(&c, "usr_a")
		testing.expectf(t, r.err == tc.want, "HTTP %d: %v", tc.status, r.err)
		testing.expect_value(t, r.attempts, 1)
		testing.expect_value(t, len(s.sleeps), 0)
		worker_client_destroy(&c)
		script_destroy(&s)
	}
}

@(test)
test_worker_attempt_cap :: proc(t: ^testing.T) {
	s := Script{steps = []Step{{status = 503, sent = true}}}
	defer script_destroy(&s)
	c := test_client(&s)
	defer worker_client_destroy(&c)
	_, r := worker_status(&c, "usr_a")
	testing.expect_value(t, r.err, Worker_Error.Unavailable)
	testing.expect_value(t, r.attempts, WORKER_MAX_ATTEMPTS)
	testing.expect_value(t, len(s.seen), WORKER_MAX_ATTEMPTS)
	testing.expect_value(t, len(s.sleeps), WORKER_MAX_ATTEMPTS - 1)
	testing.expect_value(t, s.sleeps[0], WORKER_BACKOFF_MS)
	testing.expect_value(t, s.sleeps[1], WORKER_BACKOFF_MS * 2)
	// Repeated timeouts hit the same cap.
	s2 := Script{steps = []Step{{err = .Timeout, sent = true}}}
	defer script_destroy(&s2)
	c2 := test_client(&s2)
	defer worker_client_destroy(&c2)
	_, r2 := worker_start(&c2, "usr_a")
	testing.expect_value(t, r2.err, Worker_Error.Unavailable)
	testing.expect_value(t, r2.attempts, WORKER_MAX_ATTEMPTS)
	testing.expect(t, strings.contains(r2.message, "timed out"), r2.message)
	// A non-retryable transport failure is permanent.
	s3 := Script{steps = []Step{{err = .Certificate}}}
	defer script_destroy(&s3)
	c3 := test_client(&s3)
	defer worker_client_destroy(&c3)
	_, r3 := worker_start(&c3, "usr_a")
	testing.expect_value(t, r3.err, Worker_Error.Unavailable)
	testing.expect_value(t, r3.attempts, 1)
}

@(test)
test_worker_parses_schemas_and_refuses_bad_bodies :: proc(t: ^testing.T) {
	s := Script {
		steps = []Step {
			{status = 200, body = `{"state":"running","start_id":"s9","boot_verifier":"ab12"}`, sent = true},
			{status = 200, body = `{"state":"running","start_id":"s9","boot_verifier":"ab12","enrolled":true,"state_lost":true,"last_restore":"fallback","generation":42}`, sent = true},
			{status = 200, body = `not json`, sent = true},
			{status = 200, body = `{"state":"running","start_id":"s9","boot_verifier":null,"enrolled":"yes","state_lost":false,"last_restore":"none","generation":1}`, sent = true},
			{status = 200, body = `{"start_id":"s9","boot_verifier":"x"}`, sent = true},
		},
	}
	defer script_destroy(&s)
	c := test_client(&s)
	defer worker_client_destroy(&c)
	st, r1 := worker_start(&c, "usr_a")
	testing.expect_value(t, r1.err, Worker_Error.None)
	testing.expect_value(t, st.start_id, "s9")
	testing.expect_value(t, st.boot_verifier, "ab12")
	status, r2 := worker_status(&c, "usr_a")
	testing.expect_value(t, r2.err, Worker_Error.None)
	testing.expect(t, status.enrolled && status.state_lost)
	testing.expect_value(t, status.last_restore, "fallback")
	testing.expect_value(t, status.generation, 42)
	testing.expect_value(t, status.boot_verifier, "ab12")
	_, r3 := worker_status(&c, "usr_a")
	testing.expect_value(t, r3.err, Worker_Error.Bad_Response)
	_, r4 := worker_status(&c, "usr_a")
	testing.expect_value(t, r4.err, Worker_Error.Bad_Response)
	_, r5 := worker_start(&c, "usr_a")
	testing.expect_value(t, r5.err, Worker_Error.Bad_Response)
}

@(test)
test_worker_key_never_in_errors_or_logs :: proc(t: ^testing.T) {
	cap: Log_Capture
	strings.builder_init(&cap.b)
	defer strings.builder_destroy(&cap.b)
	saved := context.logger
	context.logger = capture_logger(&cap)
	messages: [dynamic]string
	defer delete(messages)
	for step in ([]Step{{status = 401, sent = true}, {status = 404, sent = true}, {status = 503, sent = true}, {err = .Timeout, sent = true}, {err = .Certificate}, {status = 200, body = "{", sent = true}}) {
		s := Script{steps = []Step{step}}
		c := test_client(&s)
		_, r1 := worker_start(&c, "usr_a")
		_, r2 := worker_status(&c, "usr_a")
		append(&messages, r1.message, r2.message)
		worker_client_destroy(&c)
		script_destroy(&s)
	}
	// Disabled clients name the setting, never a value.
	for pair in ([][2]string{{"", TEST_KEY}, {"http://rb.example.test", TEST_KEY}, {"https://rb.example.test", "short-" + TEST_KEY[:8]}}) {
		c := new_worker_client(pair[0], pair[1])
		_, r := worker_stop(&c, "usr_a")
		append(&messages, c.disabled_reason, r.message)
		worker_client_destroy(&c)
	}
	context.logger = saved
	logs := strings.to_string(cap.b)
	testing.expect(t, len(logs) > 0, "failures are logged")
	testing.expect(t, !strings.contains(logs, TEST_KEY) && !strings.contains(logs, "hubkey-"), "key in logs")
	testing.expect(t, !strings.contains(logs, "Bearer"), "auth header in logs")
	for m in messages {
		testing.expect(t, !strings.contains(m, TEST_KEY) && !strings.contains(m, "hubkey-") && !strings.contains(m, "short-"), m)
	}
}

@(test)
test_worker_missing_config_disables_with_clear_error :: proc(t: ^testing.T) {
	cases := []struct {
		url, key: string,
		enabled:  bool,
		mention:  string,
	} {
		{"", "", false, "HEIMDALL_REMOTE_WORKER_URL and HEIMDALL_REMOTE_WORKER_KEY"},
		{"", TEST_KEY, false, "HEIMDALL_REMOTE_WORKER_URL"},
		{"https://rb.example.test", "", false, "HEIMDALL_REMOTE_WORKER_KEY"},
		{"https://rb.example.test", "too-short", false, "at least 32"},
		{"http://rb.example.test", TEST_KEY, false, "https"},
		{"ftp://rb.example.test", TEST_KEY, false, "https"},
		{"http://127.0.0.1:8787", TEST_KEY, true, ""},
		{"https://rb.example.test", TEST_KEY, true, ""},
	}
	for tc in cases {
		c := new_worker_client(tc.url, tc.key)
		testing.expectf(t, c.enabled == tc.enabled, "%q enabled=%v", tc.url, c.enabled)
		if !tc.enabled {
			testing.expectf(t, strings.contains(c.disabled_reason, tc.mention), "%q: %q", tc.url, c.disabled_reason)
			s := Script{steps = []Step{{status = 200, body = `{"state":"stopped"}`, sent = true}}}
			c.send = scripted
			c.send_ctx = &s
			_, r := worker_stop(&c, "usr_a")
			testing.expect_value(t, r.err, Worker_Error.Disabled)
			testing.expect_value(t, r.message, c.disabled_reason)
			testing.expect_value(t, len(s.seen), 0)
			script_destroy(&s)
		}
		worker_client_destroy(&c)
	}
}
