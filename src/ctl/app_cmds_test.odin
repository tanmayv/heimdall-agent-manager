#+private file
package main

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "base:runtime"
import contracts "odin_test:contracts"
import httpc "odin_test:lib/httpc"
import vault "odin_test:lib/vault"

KEY :: "00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff"
BOOT :: "00112233445566778899aabbccddeeff"
APP :: `{"app_id":"app_1","project_id":"prj","manifest_path":".ninjy/apps/photos.json","release":{"kind":"branch","ref":"main"},"envs":[{"env_id":"appenv_p","name":"prod"},{"env_id":"appenv_d","name":"dev"}]}`

object :: proc(text: string) -> json.Object {
	value, _ := ctl_parse_json_document(text)
	out, _ := value.(json.Object)
	return out
}

@(test)
test_app_usage :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	good := [][2][]string {
		{{"delete", "app_1"}, {"--confirm", "photos"}}, {{"list"}, {}}, {{"show", "photos"}, {"--as", "agent"}}, {{"start", "photos"}, {"--env", "prod", "--version", "3"}},
		{{"bind", "photos", "web", "brg"}, {"--env", "dev"}}, {{"link", "create", "photos"}, {"--expires-hours", "24"}}, {{"link", "off"}, {}}, {{"secret", "set", "photos", "API_KEY"}, {"--value-file", "x"}}, {{"secret", "reuse", "photos", "API_KEY"}, {"--from", "other"}}, {{"volumes", "photos"}, {"--env", "dev"}}, {{"volume", "delete", "photos", "db"}, {"--confirm", "db"}}, {{"run", "photos", "load"}, {"--inputs-file", "x.json"}},
	}
	for g in good {
		verb, problem := ctl_app_check_usage(ctl_app_tokens(g[0]), g[1])
		testing.expect(t, verb != nil && problem == "", problem)
	}
	bad := [][2][]string {
		{{"delete", "photos"}, {}}, {{"delete", "photos"}, {"--confirm"}}, {{"share", "photos"}, {}}, {{"link"}, {}}, {{"link", "photos"}, {}}, {{"link", "create", "photos"}, {"--expires-hours", "0"}}, {{"link", "create", "photos"}, {"--env", "dev"}}, {{"link", "revoke", "photos"}, {}}, {{"show"}, {}}, {{"show", "a", "b"}, {}}, {{"show", ""}, {}},
		{{"start", "photos"}, {"--env", "staging"}}, {{"start", "photos"}, {"--version", "0"}}, {{"start", "photos"}, {"--version", "x"}}, {{"start", "photos"}, {"--env"}},
		{{"start", "photos"}, {"--version", "1", "--commit", "x"}}, {{"update", "photos"}, {"--branch", "a", "--tag", "b"}},
		// Nothing on the command line carries a value for a script.
		{{"run", "photos", "load"}, {"--input", "token=x"}}, {{"run", "photos", "load"}, {"--inputs", "{}"}}, {{"run", "photos", "load"}, {"--secret", "token=x"}}, {{"run", "photos", "load", "token=x"}, {}},
		// Nor a secret, and a volume needs its name twice.
		{{"secret", "set", "photos", "API_KEY"}, {}}, {{"secret", "set", "photos", "API_KEY"}, {"--value", "x"}}, {{"secret", "set", "photos", "API_KEY", "x"}, {}}, {{"secret", "set", "photos"}, {"--value-file", "x"}},
		{{"secret", "reuse", "photos", "API_KEY"}, {}}, {{"secret", "reuse", "photos", "API_KEY"}, {"--from", "a", "--from-env", "x"}}, {{"secret", "show", "photos", "API_KEY"}, {}},
		{{"volume", "delete", "photos", "db"}, {}}, {{"volume", "delete", "photos", "db"}, {"--confirm", "DB"}}, {{"volume", "delete", "photos"}, {"--confirm", "db"}},
		// The address is the hub's.
		{{"create"}, {"--url-label", "mine"}}, {{"update", "photos"}, {"--slug", "mine"}},
	}
	for b in bad {
		verb, problem := ctl_app_check_usage(ctl_app_tokens(b[0]), b[1])
		testing.expectf(t, verb == nil && problem != "", "%v", b)
	}
	// Every flag takes its value away from the positionals.
	tokens := command_tokens({"ham-ctl", "app", "start", "--env", "dev", "photos", "--commit", "abc"})
	testing.expect(t, len(tokens) == 3 && tokens[2] == "photos")
	for verb in CTL_APP_VERBS {
		rest := verb.flags
		for flag in strings.split_iterator(&rest, " ") {
			testing.expect_value(t, len(command_tokens({"ham-ctl", flag, "value"})), 0)
			testing.expectf(t, strings.contains(verb.usage, flag), "%s %s is not in the help", verb.name, flag)
		}
	}
}

@(test)
test_app_requests :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	cases := []struct {tokens, args: []string, method: httpc.Method, target, body: string} {
		{{"list"}, {"--project", "prj"}, .GET, "/api/v1/apps?project_id=prj", ""},
		{{"show", "photos"}, {}, .GET, "/api/v1/apps/photos", ""},
		{{"show", "apprun_1"}, {}, .GET, "/api/v1/app-runs/apprun_1", ""},
		{{"versions", "photos"}, {}, .GET, "/api/v1/apps/photos/versions", ""},
		{{"start", "photos"}, {}, .POST, "/api/v1/apps/photos/envs/prod/start", `{}`},
		{{"start", "photos"}, {"--env", "dev", "--commit", "abc"}, .POST, "/api/v1/apps/photos/envs/dev/start", `{"commit":"abc"}`},
		{{"restart", "photos"}, {"--version", "2"}, .POST, "/api/v1/apps/photos/envs/prod/restart", `{"version":2}`},
		{{"rollback", "photos"}, {}, .POST, "/api/v1/apps/photos/envs/prod/rollback", `{}`},
		{{"stop", "photos"}, {}, .POST, "/api/v1/apps/photos/envs/prod/stop", `{}`},
		{{"stop", "apprun_1"}, {}, .POST, "/api/v1/app-runs/apprun_1/stop", `{}`},
		{{"bind", "photos", "web", "brg"}, {}, .PUT, "/api/v1/apps/photos/envs/prod/bindings/web", `{"bridge_id":"brg"}`},
		{{"unbind", "photos", "web"}, {}, .DELETE, "/api/v1/apps/photos/envs/prod/bindings/web", ""},
		{{"grants", "photos"}, {"--env", "dev"}, .GET, "/api/v1/apps/photos/envs/dev/grants", ""},
		{{"link create", "photos"}, {}, .POST, "/api/v1/apps/photos/envs/prod/links", `{}`},
		{{"link create", "photos"}, {"--expires-hours", "24"}, .POST, "/api/v1/apps/photos/envs/prod/links", `{"expires_in_hours":24}`},
		{{"link list", "photos"}, {}, .GET, "/api/v1/apps/photos/envs/prod/links", ""},
		{{"link audit", "photos"}, {}, .GET, "/api/v1/apps/photos/envs/prod/links/audit", ""},
		{{"link revoke", "photos", "applnk_1"}, {}, .POST, "/api/v1/apps/photos/envs/prod/links/applnk_1/revoke", `{}`},
		{{"link off"}, {}, .POST, "/api/v1/app-links/off", `{}`},
		{{"secret list", "photos"}, {"--env", "dev"}, .GET, "/api/v1/apps/photos/envs/dev/secrets", ""},
		{{"secret remove", "photos", "API_KEY"}, {}, .DELETE, "/api/v1/apps/photos/envs/prod/secrets/API_KEY", ""},
		{{"volumes", "photos"}, {}, .GET, "/api/v1/apps/photos/envs/prod/volumes", ""},
		{{"check", "photos"}, {}, .POST, "/api/v1/apps/photos/envs/prod/check", `{}`},
		{{"scripts", "photos"}, {}, .GET, "/api/v1/apps/photos/envs/prod/package", ""},
		{{"runs", "photos"}, {"--limit", "5"}, .GET, "/api/v1/apps/photos/envs/prod/runs?limit=5", ""},
	}
	for c in cases {
		req, ok := ctl_app_request(c.tokens, c.args)
		target, err := httpc.build_target(req.path, req.query, context.temp_allocator)
		body, _ := ctl_request_body_text(req.body)
		testing.expectf(t, ok && err == .None && req.method == c.method && target == c.target && body == c.body, "%v: %v %s %s", c.tokens, req.method, target, body)
	}
	// An id stays one path segment.
	req, _ := ctl_app_request({"show", "../me"}, {})
	target, _ := httpc.build_target(req.path, req.query, context.temp_allocator)
	testing.expect(t, !strings.contains(target, "/../"), target)
}

@(test)
test_app_inputs_file :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	dir := fmt.tprintf("%s/.cache/heimdall-tests/app-inputs-%d", os.get_env("HOME", context.temp_allocator), os.get_pid())
	_ = os.make_directory_all(dir)
	defer os.remove_all(dir)
	photo := fmt.tprintf("%s/a.png", dir)
	testing.expect(t, os.write_entire_file(photo, "abcdef") == nil)
	value, _ := ctl_parse_json_document(`[{"name":"title","type":"text"},{"name":"n","type":"number"},{"name":"f","type":"number"},{"name":"dry","type":"toggle"},{"name":"tags","type":"multi-choice"},{"name":"token","type":"secret"},{"name":"photos","type":"file"}]`)
	definitions := value.(json.Array)
	inputs, problem := ctl_app_inputs(definitions, object(fmt.tprintf(`{{"title":"it's \"x\"","n":42,"f":1.5,"dry":true,"tags":["a"],"token":"hunter2","photos":["%s"]}}`, photo)))
	testing.expect(t, problem == "", problem)
	testing.expect_value(t, inputs.submission, `{"dry":true,"f":"1.5","n":"42","photos":[{"name":"a.png","size":6}],"tags":["a"],"title":"it's \"x\"","token":{"secret":true}}`)
	testing.expect(t, len(inputs.secrets) == 1 && inputs.secrets[0] == {"token", "hunter2"})
	testing.expect(t, len(inputs.files) == 1 && inputs.files[0] == {"photos", photo, "a.png", 6})
	for bad in ([]string{`{"token":{"secret":true}}`, `{"token":["hunter2"]}`, `{"other":"hunter2"}`, `{"photos":"/nope/hunter2"}`, `{"photos":[1]}`, `{"n":[1]}`}) {
		_, problem = ctl_app_inputs(definitions, object(bad))
		testing.expect(t, problem != "" && !strings.contains(problem, "hunter2"), problem)
	}
}

@(test)
test_app_grant_document :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	binding := Ctl_App_Binding{BOOT, "nonce", 5}
	spec, problem := ctl_app_grant_spec(object(APP), "prod", "brg", "/src/photos", nil, binding)
	testing.expect_value(t, problem, "")
	text, _ := vault.wire_encode(spec)
	// The bridge accepts exactly these members (app_grant_open).
	names := []string{"bridge_id", "session_id", "kind", "boot_id", "nonce", "app_id", "project_id", "project_path", "manifest_path", "ref_kind", "ref", "timestamp"}
	document := object(text)
	testing.expect_value(t, len(document), len(names))
	for name in names do testing.expect(t, name in document, name)
	testing.expect(t, spec.session_id == "appenv_p" && spec.kind == "app_grant" && spec.ref_kind == "branch" && spec.ref == "main" && spec.project_path == "/src/photos")
	_, problem = ctl_app_grant_spec(object(APP), "prod", "brg", "/p", Ctl_App_Release{"branch", "side"}, binding)
	testing.expect(t, problem != "")
	spec, problem = ctl_app_grant_spec(object(APP), "dev", "brg", "/p", Ctl_App_Release{"branch", "side"}, binding)
	testing.expect(t, problem == "" && spec.session_id == "appenv_d" && spec.ref == "side")
	revoke, _ := vault.wire_encode(Ctl_App_Revoke_Spec{kind = "app_grant_remove"})
	testing.expect_value(t, len(object(revoke)), 7)
}

// The bridge accepts exactly these members (app_data.odin).
@(test)
test_app_data_documents :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	secret, _ := vault.wire_encode(contracts.App_Secret_Document{contracts.APP_SECRET_DOCUMENT, "app_1", "appenv_p", "API_KEY", "v"})
	testing.expect_value(t, secret, `{"type":"app_secret","app_id":"app_1","env_id":"appenv_p","name":"API_KEY","value":"v"}`)
	reference, _ := vault.wire_encode(contracts.App_Secret_Reference_Document{contracts.APP_SECRET_REFERENCE_DOCUMENT, "app_1", "appenv_p", "API_KEY", "app_2", "appenv_q", "KEY"})
	testing.expect_value(t, reference, `{"type":"app_secret_reference","app_id":"app_1","env_id":"appenv_p","name":"API_KEY","from_app_id":"app_2","from_env_id":"appenv_q","from_name":"KEY"}`)
	order, _ := vault.wire_encode(ctl_app_volume_order("app_1", "appenv_p", "brg", "db", {BOOT, "nonce", 5}))
	document := object(order)
	testing.expect_value(t, len(document), 8)
	for name in ([]string{"bridge_id", "session_id", "kind", "boot_id", "nonce", "app_id", "name", "timestamp"}) do testing.expect(t, name in document, name)
	testing.expect(t, ctl_app_text(document, "session_id") == "appenv_p" && ctl_app_text(document, "kind") == "app_volume_delete" && ctl_app_text(document, "name") == "db")
	volume, bridge := ctl_app_live_volume(object(`{"volumes":[{"volume_id":"v1","name":"db","bridge_id":"old","state":"deleted"},{"volume_id":"v2","name":"db","bridge_id":"brg","state":"ready"}]}`), "db")
	testing.expect(t, volume == "v2" && bridge == "brg")

	dir := fmt.tprintf("%s/.cache/heimdall-tests/app-secret-%d", os.get_env("HOME", context.temp_allocator), os.get_pid())
	_ = os.make_directory_all(dir)
	defer os.remove_all(dir)
	path := fmt.tprintf("%s/value", dir)
	for c in ([][2]string{{"hunter2\n", "hunter2"}, {"hunter2\r\n", "hunter2"}, {"a\nb\n\n", "a\nb\n"}, {" hunter2 ", " hunter2 "}}) {
		testing.expect(t, os.write_entire_file(path, c[0]) == nil)
		value, problem := ctl_app_secret_value(path)
		testing.expect(t, value == c[1] && problem == "", problem)
	}
	for bad in ([]string{"", "\n", "hunter2\x00", "hunter2\xff", strings.repeat("hunter2", 100_000)}) {
		testing.expect(t, os.write_entire_file(path, bad) == nil)
		_, problem := ctl_app_secret_value(path)
		testing.expect(t, problem != "" && !strings.contains(problem, "hunter2"), problem)
	}
	_, problem := ctl_app_secret_value(fmt.tprintf("%s/hunter2", dir))
	testing.expect(t, problem != "" && !strings.contains(problem, "hunter2"))
}

@(test)
test_app_manifest_file :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	dir := fmt.tprintf("%s/.cache/heimdall-tests/app-manifest-%d", os.get_env("HOME", context.temp_allocator), os.get_pid())
	_ = os.make_directory_all(fmt.tprintf("%s/.ninjy/apps", dir))
	defer os.remove_all(dir)
	path := fmt.tprintf("%s/.ninjy/apps/photos.json", dir)
	testing.expect(t, os.write_entire_file(path, `{"version":1,"name":"Photo search","scripts":{"load":{"run":"./load","role":"web"}}}`) == nil)
	name, manifest_path, problem := ctl_app_manifest(path)
	testing.expect(t, name == "Photo search" && manifest_path == ".ninjy/apps/photos.json" && problem == "", problem)
	testing.expect(t, os.write_entire_file(path, `{"version":1}`) == nil)
	_, _, problem = ctl_app_manifest(path)
	testing.expect(t, problem != "")
	_, _, problem = ctl_app_manifest(fmt.tprintf("%s/other.json", dir))
	testing.expect(t, problem != "")
}

// Secrets and files leave only sealed, each bound to its run, bridge and bridge process.
@(test)
test_app_sends_inputs_sealed :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	dir := fmt.tprintf("%s/.cache/heimdall-tests/app-send-%d", os.get_env("HOME", context.temp_allocator), os.get_pid())
	_ = os.make_directory_all(dir)
	defer os.remove_all(dir)
	path := fmt.tprintf("%s/a.png", dir)
	testing.expect(t, os.write_entire_file(path, "PLAINTEXT") == nil)
	empty := fmt.tprintf("%s/b.png", dir)
	testing.expect(t, os.write_entire_file(empty, "") == nil)
	ok_line := "{\"ok\":true,\"data\":{\"data\":{\"accepted\":true}}}\n"
	fb: ^Fake_Bridge
	{
		context.allocator = runtime.heap_allocator()
		fb = fake_bridge_start(t, {ok_line, ok_line, ok_line})
	}
	if fb == nil do return
	args := []string{"--vault-keyring", tkr_b64(KEY), "--bridge-boot-id", BOOT}
	inputs := Ctl_App_Inputs{secrets = {{"token", "hunter2"}}, files = {{"photos", path, "a.png", 9}, {"photos", empty, "b.png", 0}}}
	transport := Ctl_Transport{kind = .Agent, agent_endpoint = fb.endpoint, agent_token = "hlat_test"}
	problem := ctl_app_send_inputs(transport, object(`{"run_id":"apprun_1","app_id":"app_1","env_id":"appenv_p","bridge_id":"brg"}`), &inputs, args)
	testing.expect(t, problem == "", problem)
	nonces: [3]string
	want := [3]string{"hunter2", "UExBSU5URVhU", ""}
	for i in 0 ..< 3 {
		line := strings.clone(fake_bridge_request(fb, i))
		testing.expect(t, strings.contains(line, "/api/v1/app-runs/apprun_1/inputs") && !strings.contains(line, "hunter2") && !strings.contains(line, "PLAINTEXT"), line)
		request := object(strings.trim_space(line))
		params, _ := request["params"].(json.Object)
		sealed := ctl_app_text(object(ctl_app_text(params, "body")), "sealed")
		text, opened := vault.open_command(sealed, tkr(KEY), 0, context.temp_allocator)
		testing.expect(t, opened == .Ok, line)
		document := object(text)
		testing.expect_value(t, len(document), 12)
		testing.expect(t, ctl_app_text(document, "session_id") == "apprun_1" && ctl_app_text(document, "bridge_id") == "brg" && ctl_app_text(document, "boot_id") == BOOT && ctl_app_text(document, "env_id") == "appenv_p")
		testing.expect_value(t, ctl_app_text(document, "kind"), "app_run_secret" if i == 0 else "app_run_file")
		testing.expect_value(t, ctl_app_text(document, "data"), want[i])
		nonces[i] = ctl_app_text(document, "nonce")
	}
	testing.expect(t, nonces[0] != nonces[1] && nonces[1] != nonces[2] && len(nonces[0]) == 32)
	context.allocator = runtime.heap_allocator()
	fake_bridge_stop(fb)
}

@(test)
test_app_orders_are_command_sealed :: proc(t: ^testing.T) {
	// App documents are sealed under the command label, so the content opener (and the
	// agent vault service built on it) never reads them.
	kr := tkr(KEY)
	testing.expect(t, !vault.keyring_is_delegated(kr))
	sealed, ok := vault.seal_command_string(`{"kind":"app_volume_delete"}`, kr, context.temp_allocator)
	testing.expect(t, ok)
	_, as_content := vault.open(sealed, kr, context.temp_allocator)
	testing.expect_value(t, as_content, vault.Open_Result.Auth_Failed)
}

@(test)
test_app_delete_seals_orders_for_each_machine :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	plan := object(`{"volumes":[{"id":"vol_a","env_id":"env_prod","bridge_id":"brg_a","name":"db"},{"id":"vol_b","env_id":"env_dev","bridge_id":"brg_b","name":"db"},{"id":"vol_removed","env_id":"env_dev","bridge_id":"brg_removed","name":"db","removed":true}],"grants":[{"id":"g_b","env_id":"env_dev","bridge_id":"brg_b"},{"id":"g_removed","env_id":"env_dev","bridge_id":"brg_removed","removed":true}]}`)
	args := []string{"--vault-keyring", tkr_b64(KEY), "--bridge-boot-id", BOOT}
	volumes := ctl_app_delete_orders({}, plan, "app_1", "volumes", args)
	grants := ctl_app_delete_orders({}, plan, "app_1", "grants", args)
	if !testing.expect(t, len(volumes) == 2 && len(grants) == 1) do return
	want := [][4]string{{"vol_a", "env_prod", "brg_a", "app_volume_delete"}, {"vol_b", "env_dev", "brg_b", "app_volume_delete"}, {"g_b", "env_dev", "brg_b", "app_grant_remove"}}
	sealed := []Ctl_App_Delete_Order{volumes[0], volumes[1], grants[0]}
	nonces: [3]string
	for order, i in sealed {
		clear, opened := vault.open_command(order.sealed, tkr(KEY), 0, context.temp_allocator)
		testing.expect(t, opened == .Ok)
		doc := object(clear)
		testing.expect(t, order.id == want[i][0] && ctl_app_text(doc, "session_id") == want[i][1] && ctl_app_text(doc, "bridge_id") == want[i][2] && ctl_app_text(doc, "kind") == want[i][3], clear)
		testing.expect(t, ctl_app_text(doc, "app_id") == "app_1" && ctl_app_text(doc, "boot_id") == BOOT && ctl_app_text(doc, "name") == ("db" if i < 2 else ""))
		nonces[i] = ctl_app_text(doc, "nonce")
	}
	testing.expect(t, nonces[0] != nonces[1] && nonces[1] != nonces[2] && len(nonces[0]) == 32)
}
