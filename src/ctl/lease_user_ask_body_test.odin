package main

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import contracts "odin_test:contracts"

@(private = "file")
body_test_file :: proc(t: ^testing.T, name, text: string) -> string {
	dir := os.get_env("HOME", context.temp_allocator)
	path := fmt.tprintf("%s/.cache/heimdall-tests/ask_body_%d_%s.md", dir, os.get_pid(), name)
	err := os.write_entire_file(path, transmute([]byte)text)
	testing.expectf(t, err == nil, "write %s: %v", path, err)
	return path
}

@(test)
test_lease_user_ask_body_file :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	path := body_test_file(t, "good", "- **Pilot** first\r\n- Then \"everyone\"\r\n")
	defer os.remove(path)
	// Submit and block take the same ask flags.
	for submit in ([]bool{true, false}) {
		raw, why := ctl_lease_user_ask({"--headline", "Choose", "--gist", "Ready.", "--option", "a=A", "--body-file", path}, submit)
		if !testing.expect_value(t, why, "") do continue
		ask, parse_why := contracts.user_ask_parse(raw)
		testing.expect_value(t, parse_why, "")
		testing.expect_value(t, ask.body, "- **Pilot** first\n- Then \"everyone\"")
	}
	raw, why := ctl_lease_user_ask({"--headline", "Choose", "--gist", "Ready."}, true)
	testing.expect(t, why == "" && !strings.contains(raw, "body"), "no body flag, no body field")
	tokens := command_tokens({"ham-ctl", "lease", "submit", "--body-file", path, "--summary", "s"})
	defer delete(tokens)
	testing.expect_value(t, len(tokens), 2)

	for c in ([]struct{args: []string, why: string}{
		{{"--body-file", path}, "--headline and --gist"},
		{{"--headline", "Choose", "--body-file", path}, "--headline and --gist"},
		{{"--headline", "Choose", "--gist", "Ready.", "--body-file", path, "--body-file", path}, "once"},
		{{"--headline", "Choose", "--gist", "Ready.", "--body-file", "/nonexistent/body.md"}, "could not read"},
		{{"--headline", "Choose", "--gist", "Ready.", "--body-file"}, "requires a value"},
	}) {
		_, bad := ctl_lease_user_ask(c.args, true)
		testing.expectf(t, strings.contains(bad, c.why), "%v: %q", c.args, bad)
	}
	for c in ([]struct{name, text, why: string}{
		{"empty", " \n", "nonempty"},
		{"long", strings.repeat("a", 801), "body text is 801"},
		{"huge", strings.repeat("a", 100_000), "too long"},
		{"id", "See task_abc", "task_abc"},
		{"two", "```mermaid\nA\n```\n```mermaid\nB\n```", "more than one"},
		{"sealed", "vault:v2:synthetic", "sealed"},
	}) {
		bad_path := body_test_file(t, c.name, c.text)
		defer os.remove(bad_path)
		_, bad := ctl_lease_user_ask({"--headline", "Choose", "--gist", "Ready.", "--body-file", bad_path}, true)
		testing.expectf(t, strings.contains(bad, c.why), "%s: %q", c.name, bad)
	}
}
