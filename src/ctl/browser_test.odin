package main

import "core:encoding/base64"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import contracts "odin_test:contracts"

@(private = "file")
BROWSER_TEST_ID :: "0123456789abcdef0123456789abcdef"

@(test)
test_browser_argv_parses_commands :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	parse :: proc(t: ^testing.T, argv: ..string) -> Ctl_Browser_Request {
		req, err := ctl_browser_parse(argv)
		testing.expectf(t, err == "", "%v: %s", argv, err)
		return req
	}
	req := parse(t, "ham-ctl", "browser", "tabs", "--json")
	testing.expect(t, req.verb == "tabs" && req.json_out)
	req = parse(t, "ham-ctl", "--bridge-endpoint", "tcp:127.0.0.1:1", "browser", "open", "https://example.com/")
	testing.expect(t, req.verb == "open" && req.params.url == "https://example.com/")
	req = parse(t, "ham-ctl", "agent", "browser", "navigate", BROWSER_TEST_ID, "https://example.com/a")
	testing.expect(t, req.params.session_id == BROWSER_TEST_ID && req.params.url == "https://example.com/a")
	req = parse(t, "ham-ctl", "browser", "click", BROWSER_TEST_ID, "--ref", "e42")
	testing.expect(t, req.verb == "click" && req.params.ref == "e42" && !req.params.xy)
	req = parse(t, "ham-ctl", "browser", "hover", BROWSER_TEST_ID, "--x", "10.5", "--y", "20")
	testing.expect(t, req.params.xy && req.params.x == 10.5 && req.params.y == 20)
	req = parse(t, "ham-ctl", "browser", "type", BROWSER_TEST_ID, "--text", "hi there", "--ref", "e7", "--clear", "--submit")
	testing.expect(t, req.params.text == "hi there" && req.params.clear && req.params.submit && req.params.ref == "e7")
	req = parse(t, "ham-ctl", "browser", "press", BROWSER_TEST_ID, "Control+a")
	testing.expect(t, req.params.key == "Control+a")
	req = parse(t, "ham-ctl", "browser", "scroll", BROWSER_TEST_ID, "--dy", "-300")
	testing.expect(t, req.params.dy == -300 && req.params.dx == 0)
	req = parse(t, "ham-ctl", "browser", "screenshot", BROWSER_TEST_ID, "--full-page", "--out", "/tmp/x.png", "--artifact", "--name", "Home")
	testing.expect(t, req.params.full_page && req.out == "/tmp/x.png" && req.artifact && req.name == "Home")
	req = parse(t, "ham-ctl", "browser", "record", "start", BROWSER_TEST_ID, "--max-seconds", "30")
	testing.expect(t, req.verb == "record_start" && req.params.session_id == BROWSER_TEST_ID && req.params.max_seconds == 30)
	req = parse(t, "ham-ctl", "browser", "record", "stop", BROWSER_TEST_ID, "--out", "/tmp/r.mp4", "--artifact", "--name", "Demo")
	testing.expect(t, req.verb == "record_stop" && req.out == "/tmp/r.mp4" && req.artifact && req.name == "Demo")
	req = parse(t, "ham-ctl", "browser", "snapshot", BROWSER_TEST_ID, "--format", "json")
	testing.expect(t, req.params.format == "json")

	// The wire params use the Bridge's field names.
	encoded, _ := json.marshal(req.params)
	testing.expect(t, strings.contains(string(encoded), `"session_id":"0123456789abcdef0123456789abcdef"`) && strings.contains(string(encoded), `"format":"json"`), string(encoded))

	bad := [][]string{
		{"ham-ctl", "browser"},
		{"ham-ctl", "browser", "fly", BROWSER_TEST_ID},
		{"ham-ctl", "browser", "snapshot"},
		{"ham-ctl", "browser", "snapshot", "not-a-session"},
		{"ham-ctl", "browser", "snapshot", BROWSER_TEST_ID, "--format", "yaml"},
		{"ham-ctl", "browser", "click", BROWSER_TEST_ID},
		{"ham-ctl", "browser", "click", BROWSER_TEST_ID, "--x", "1"},
		{"ham-ctl", "browser", "click", BROWSER_TEST_ID, "--ref", "e1", "--x", "1", "--y", "2"},
		{"ham-ctl", "browser", "click", BROWSER_TEST_ID, "--x", "one", "--y", "2"},
		{"ham-ctl", "browser", "type", BROWSER_TEST_ID},
		{"ham-ctl", "browser", "scroll", BROWSER_TEST_ID},
		{"ham-ctl", "browser", "reload", BROWSER_TEST_ID, "--ref", "e1"},
		{"ham-ctl", "browser", "snapshot", BROWSER_TEST_ID, "--out", "x.png"},
		{"ham-ctl", "browser", "tabs", "--frobnicate"},
		{"ham-ctl", "browser", "press", BROWSER_TEST_ID},
		{"ham-ctl", "browser", "navigate", BROWSER_TEST_ID},
		{"ham-ctl", "browser", "screenshot", BROWSER_TEST_ID, "--format", "json"},
		{"ham-ctl", "browser", "record", BROWSER_TEST_ID},
		{"ham-ctl", "browser", "record", "pause", BROWSER_TEST_ID},
		{"ham-ctl", "browser", "record", "start"},
		{"ham-ctl", "browser", "record", "start", BROWSER_TEST_ID, "--max-seconds", "0"},
		{"ham-ctl", "browser", "record", "start", BROWSER_TEST_ID, "--max-seconds", "601"},
		{"ham-ctl", "browser", "record", "start", BROWSER_TEST_ID, "--out", "x.mp4"},
		{"ham-ctl", "browser", "record", "stop", BROWSER_TEST_ID, "--max-seconds", "5"},
		{"ham-ctl", "browser", "record", "stop", BROWSER_TEST_ID, "--full-page"},
		{"ham-ctl", "browser", "screenshot", BROWSER_TEST_ID, "--max-seconds", "5"},
	}
	for argv in bad {
		_, err := ctl_browser_parse(argv)
		testing.expectf(t, err != "", "%v is refused", argv)
	}
}

// Every <id> argument also takes a Browser tab link (any origin, or just the
// #/streams/<id> part), as the Copy link button gives it.
@(test)
test_browser_session_arg_accepts_links :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	good := []string{
		BROWSER_TEST_ID,
		"https://heimdall.example/#/streams/" + BROWSER_TEST_ID,
		"http://127.0.0.1:5173/app/#/streams/" + BROWSER_TEST_ID + "/",
		"https://heimdall.example/#/streams/" + BROWSER_TEST_ID + "?from=chat",
		"#/streams/" + BROWSER_TEST_ID,
		"  #/streams/" + BROWSER_TEST_ID + "\n",
	}
	for arg in good {
		id, ok := ctl_browser_session_arg(arg)
		testing.expectf(t, ok && id == BROWSER_TEST_ID, "%q gives %q", arg, id)
	}
	bad := []string{
		"",
		"https://heimdall.example/#/streams/",
		"https://heimdall.example/#/streams/not-a-session",
		"https://heimdall.example/#/streams/0123456789ABCDEF0123456789ABCDEF",
		"https://heimdall.example/#/streams/" + BROWSER_TEST_ID + "00",
		"https://heimdall.example/#/agents/" + BROWSER_TEST_ID,
		"streams/" + BROWSER_TEST_ID,
	}
	for arg in bad {
		_, ok := ctl_browser_session_arg(arg)
		testing.expectf(t, !ok, "%q is refused", arg)
	}
	req, err := ctl_browser_parse({"ham-ctl", "browser", "snapshot", "https://heimdall.example/#/streams/" + BROWSER_TEST_ID})
	testing.expect(t, err == "" && req.params.session_id == BROWSER_TEST_ID, err)
	req, err = ctl_browser_parse({"ham-ctl", "browser", "record", "start", "#/streams/" + BROWSER_TEST_ID})
	testing.expect(t, err == "" && req.verb == "record_start" && req.params.session_id == BROWSER_TEST_ID, err)
	req, err = ctl_browser_parse({"ham-ctl", "browser", "navigate", "https://h.example/#/streams/" + BROWSER_TEST_ID, "https://example.com/"})
	testing.expect(t, err == "" && req.params.session_id == BROWSER_TEST_ID && req.params.url == "https://example.com/", err)
}

@(private = "file")
browser_test_line :: proc(data: string) -> string {
	return strings.concatenate({`{"v":1,"id":"ham-ctl-agent","ok":true,"data":`, data, "}\n"})
}

@(private = "file")
browser_test_exec :: proc(t: ^testing.T, response: string, argv: ..string) -> (result: Ctl_Browser_Result, request: string) {
	responses := []string{response}
	fb := fake_bridge_start(t, responses)
	if fb == nil do return
	defer fake_bridge_stop(fb)
	result = ctl_browser_exec(fb.endpoint, "tok", argv)
	request = strings.clone(fake_bridge_request(fb, 0))
	return
}

// Each command reaches the Bridge as agent.browser.<verb> and its reply is
// shown as text; a person holding control is exit code 3.
@(test)
test_browser_exec_against_bridge :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	result, request := browser_test_exec(t, browser_test_line(strings.concatenate({`{"tabs":[{"id":"`, BROWSER_TEST_ID,
		`","url":"https://example.com/","title":"Example","controller":"person","backing":"stream","opened_by":"person","loading":false}]}`})),
		"ham-ctl", "browser", "tabs")
	testing.expect(t, strings.contains(request, `"method":"agent.browser.tabs"`), request)
	testing.expect_value(t, result.exit_code, 0)
	testing.expect_value(t, result.stdout, strings.concatenate({BROWSER_TEST_ID, "  control=person  opened_by=person  backing=stream  Example  https://example.com/\n"}))

	result, request = browser_test_exec(t, browser_test_line(strings.concatenate({`{"session_id":"`, BROWSER_TEST_ID, `","link":"https://ui.example/#/streams/`, BROWSER_TEST_ID, `"}`})),
		"ham-ctl", "browser", "open", "https://example.com/")
	testing.expect(t, strings.contains(request, `"method":"agent.browser.open"`) && strings.contains(request, `"url":"https://example.com/"`), request)
	testing.expect_value(t, result.stdout, strings.concatenate({BROWSER_TEST_ID, "\nhttps://ui.example/#/streams/", BROWSER_TEST_ID, "\n"}))

	result, request = browser_test_exec(t, browser_test_line(`{"done":"click","x":12.5,"y":40}`),
		"ham-ctl", "browser", "click", BROWSER_TEST_ID, "--ref", "e5")
	testing.expect(t, strings.contains(request, `"method":"agent.browser.click"`) && strings.contains(request, `"ref":"e5"`), request)
	testing.expect_value(t, result.stdout, "click at 12.5,40.0\n")

	result, _ = browser_test_exec(t, browser_test_line(`{"url":"https://example.com/","title":"Example","count":1,"truncated":false,"text":"- link \"More\" [ref=e9]\n"}`),
		"ham-ctl", "browser", "snapshot", BROWSER_TEST_ID)
	testing.expect_value(t, result.stdout, "url: https://example.com/\ntitle: Example\n- link \"More\" [ref=e9]\n")

	refused := `{"v":1,"id":"ham-ctl-agent","ok":false,"error":{"code":"human_control","message":"a person has control of this tab (human has control, wait)"}}` + "\n"
	result, _ = browser_test_exec(t, refused, "ham-ctl", "browser", "press", BROWSER_TEST_ID, "Enter")
	testing.expect_value(t, result.exit_code, CTL_BROWSER_EXIT_HUMAN_CONTROL)
	testing.expect(t, result.stdout == "" && strings.contains(result.stderr, "(human has control, wait) (human_control)"), result.stderr)

	failed := `{"v":1,"id":"ham-ctl-agent","ok":false,"error":{"code":"not_found","message":"no such browser session"}}` + "\n"
	result, _ = browser_test_exec(t, failed, "ham-ctl", "browser", "reload", "https://ui.example/#/streams/" + BROWSER_TEST_ID)
	testing.expect_value(t, result.exit_code, 1)
	// An id this Bridge does not know may be a tab on another bridge, or closed.
	testing.expect(t, strings.contains(result.stderr, "(not_found)\n") && strings.contains(result.stderr, "on another bridge") &&
		strings.contains(result.stderr, "closed"), result.stderr)

	result = ctl_browser_exec("tcp:127.0.0.1:1", "tok", {"ham-ctl", "browser", "click", BROWSER_TEST_ID})
	testing.expect_value(t, result.exit_code, 2)
}

@(test)
test_browser_screenshot_writes_png :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	dir, dir_err := os.make_directory_temp("", "ham-browser-shot-*", context.temp_allocator)
	if !testing.expect(t, dir_err == nil) do return
	defer os.remove_all(dir)
	out := fmt.tprintf("%s/shot.png", dir)
	png := "\x89PNG\r\n\x1a\nfake image bytes"
	data := strings.concatenate({`{"url":"https://example.com/","title":"Example","format":"png","data":"`,
		base64.encode(transmute([]byte)png), `","width":1280,"height":800}`})
	result, request := browser_test_exec(t, browser_test_line(data), "ham-ctl", "browser", "screenshot", BROWSER_TEST_ID, "--full-page", "--out", out, "--artifact")
	testing.expect(t, strings.contains(request, `"full_page":true`), request)
	testing.expect_value(t, result.exit_code, 0)
	testing.expect_value(t, result.stdout, fmt.tprintf("%s  (1280x800, %d bytes)\n", out, len(png)))
	written, read_err := os.read_entire_file(out, context.temp_allocator)
	testing.expect(t, read_err == nil && string(written) == png, "the PNG is written as sent")
	testing.expect(t, result.upload_path == out && result.upload_name == "Screenshot: Example", "--artifact uploads the file")
}

// record start/stop reach the Bridge as agent.browser.record_start|record_stop;
// stop writes the MP4 and uploads it as a video artifact only when it fits
// the artifact limit.
@(test)
test_browser_record_writes_mp4 :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	result, request := browser_test_exec(t, browser_test_line(`{"recording":true,"max_seconds":45}`),
		"ham-ctl", "browser", "record", "start", BROWSER_TEST_ID, "--max-seconds", "45")
	testing.expect(t, strings.contains(request, `"method":"agent.browser.record_start"`) && strings.contains(request, `"max_seconds":45`), request)
	testing.expect_value(t, result.exit_code, 0)
	testing.expect(t, strings.has_prefix(result.stdout, "recording; it stops capturing after 45 s.") && strings.contains(result.stdout, BROWSER_TEST_ID), result.stdout)

	failed := `{"v":1,"id":"ham-ctl-agent","ok":false,"error":{"code":"encoder_missing","message":"ffmpeg is not installed"}}` + "\n"
	result, _ = browser_test_exec(t, failed, "ham-ctl", "browser", "record", "start", BROWSER_TEST_ID)
	testing.expect(t, result.exit_code == 1 && result.stderr == "ham-ctl browser record start: ffmpeg is not installed (encoder_missing)\n", result.stderr)

	dir, dir_err := os.make_directory_temp("", "ham-browser-record-*", context.temp_allocator)
	if !testing.expect(t, dir_err == nil) do return
	defer os.remove_all(dir)
	out := fmt.tprintf("%s/rec.mp4", dir)
	mp4 := "\x00\x00\x00\x18ftypmp42 fake video bytes"
	reply :: proc(video, stopped: string) -> string {
		return strings.concatenate({`{"data":"`, base64.encode(transmute([]byte)video), `","bytes":`, fmt.tprintf("%d", len(video)),
			`,"frames":75,"width":1280,"height":800,"duration_ms":3000,"stopped_early":"`, stopped, `","url":"https://example.com/","title":"Example"}`})
	}
	result, request = browser_test_exec(t, browser_test_line(reply(mp4, "")), "ham-ctl", "browser", "record", "stop", BROWSER_TEST_ID, "--out", out, "--artifact")
	testing.expect(t, strings.contains(request, `"method":"agent.browser.record_stop"`), request)
	testing.expect_value(t, result.exit_code, 0)
	testing.expect_value(t, result.stdout, fmt.tprintf("%s  (1280x800, 3.0 s, 75 frames, %d bytes)\n", out, len(mp4)))
	written, read_err := os.read_entire_file(out, context.temp_allocator)
	testing.expect(t, read_err == nil && string(written) == mp4, "the MP4 is written as sent")
	testing.expect(t, result.upload_path == out && result.upload_kind == "video" && result.upload_type == "video/mp4" && result.upload_name == "Recording: Example.mp4", "--artifact uploads a video")

	// The time limit is reported; without --out the file goes to the temp directory.
	result, _ = browser_test_exec(t, browser_test_line(reply(mp4, "max_seconds")), "ham-ctl", "browser", "record", "stop", BROWSER_TEST_ID, "--json")
	testing.expect(t, result.exit_code == 0 && strings.contains(result.stderr, "--max-seconds limit"), result.stderr)
	shown: struct {path: string, duration_seconds: f64}
	testing.expect(t, json.unmarshal_string(result.stdout, &shown) == nil && strings.has_suffix(shown.path, ".mp4") && shown.duration_seconds == 3, result.stdout)
	if shown.path != "" do os.remove(shown.path)

	// Over the artifact limit: the file stays local, nothing is uploaded, exit 1.
	// (Straight to the output step: a 15 MiB reply through the fake Bridge is slow.)
	big := strings.repeat("v", contracts.ARTIFACT_MAX_CONTENT_BYTES + 1)
	big_req, _ := ctl_browser_parse({"ham-ctl", "browser", "record", "stop", BROWSER_TEST_ID, "--out", out, "--artifact"})
	result = ctl_browser_recording(big_req, reply(big, ""))
	testing.expect_value(t, result.exit_code, 1)
	testing.expect(t, result.upload_path == "" && strings.contains(result.stderr, "not uploaded") && strings.contains(result.stderr, out) && strings.contains(result.stdout, out), result.stderr)
	info, stat_err := os.stat(out, context.temp_allocator)
	testing.expect(t, stat_err == nil && info.size == i64(len(big)), "the large video stays at --out")

	// Too large for the reply: the Bridge kept it on this machine and sent its path.
	kept_reply :: proc(path: string) -> string {
		return strings.concatenate({`{"path":"`, path, `","bytes":52428800,"frames":9,"width":1280,"height":800,"duration_ms":600000,"stopped_early":"max_seconds","title":"Feed"}`})
	}
	kept := fmt.tprintf("%s/kept.mp4", dir)
	testing.expect(t, os.write_entire_file(kept, transmute([]byte)mp4) == nil)
	plain_req, _ := ctl_browser_parse({"ham-ctl", "browser", "record", "stop", BROWSER_TEST_ID})
	result = ctl_browser_recording(plain_req, kept_reply(kept))
	testing.expect_value(t, result.exit_code, 0)
	testing.expect(t, strings.has_prefix(result.stdout, kept) && strings.contains(result.stderr, "too large to pass back") && strings.contains(result.stderr, "--max-seconds limit"), result.stderr)
	testing.expect(t, os.exists(kept), "without --out the kept file is the result")
	// With --out it is copied there and the Bridge's copy removed; --artifact refuses it.
	moved := fmt.tprintf("%s/moved.mp4", dir)
	out_req, _ := ctl_browser_parse({"ham-ctl", "browser", "record", "stop", BROWSER_TEST_ID, "--out", moved, "--artifact"})
	result = ctl_browser_recording(out_req, kept_reply(kept))
	testing.expect_value(t, result.exit_code, 1)
	copied, copied_err := os.read_entire_file(moved, context.temp_allocator)
	testing.expect(t, copied_err == nil && string(copied) == mp4 && !os.exists(kept), "copied to --out")
	testing.expect(t, result.upload_path == "" && strings.contains(result.stderr, "not uploaded") && strings.contains(result.stderr, moved), result.stderr)
}
