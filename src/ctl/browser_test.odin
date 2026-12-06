package main

import "core:encoding/base64"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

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
	}
	for argv in bad {
		_, err := ctl_browser_parse(argv)
		testing.expectf(t, err != "", "%v is refused", argv)
	}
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
	result, _ = browser_test_exec(t, failed, "ham-ctl", "browser", "reload", BROWSER_TEST_ID)
	testing.expect_value(t, result.exit_code, 1)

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
