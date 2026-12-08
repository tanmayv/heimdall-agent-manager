package main

// ham-ctl app: Apps & Scripts (docs/apps-api.md). Every call is the normal authenticated REST API, as
// the user or as an agent for its owner. Grants, secrets and files are sealed here, like a shell start,
// and the hub passes them on unread. A secret comes from the inputs file, never from the command line.

import "core:crypto"
import "core:encoding/base64"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strconv"
import "core:strings"
import "core:time"
import "core:unicode/utf8"
import contracts "odin_test:contracts"
import app_manifest "odin_test:lib/app_manifest"
import httpc "odin_test:lib/httpc"
import os_random "odin_test:lib/os_random"
import vault "odin_test:lib/vault"

CTL_APP_FILE_PART :: 256 * 1024 // a bridge command holds 1 MiB, sealed and encoded
CTL_APP_INPUTS_FILE_MAX :: 1024 * 1024

Ctl_App_Verb :: struct {
	name, usage, flags, help: string, // flags: space separated; each takes a value
	args:                     int, // positional arguments after the verb
}

@(rodata)
CTL_APP_VERBS := [?]Ctl_App_Verb {
	{"list", "[--project <id>]", "--project", "List your apps: status, update available, machines.", 0},
	{"show", "<app>|<run-id>", "", "Show an app (by id or name) with the machine of each role, or one run with its processes, the machine (bridge_id) of each and why it waits (reason, reason_detail: a bridge id names the machine it is about).", 1},
	{"create", "--project <id> --manifest <path>/.ninjy/apps/<name>.json [--branch <branch>|--tag <pattern>] [--name <text>] [--description <text>]", "--project --manifest --branch --tag --name --description", "Create an app from a package manifest. The file is checked here; only its name, its path in the repository and the publish rule (default: branch main) are sent.", 0},
	{"update", "<app> [--branch <branch>|--tag <pattern>] [--name <text>] [--description <text>]", "--branch --tag --name --description", "Change settings. After a new publish rule, grant the app again.", 1},
	{"delete", "<app> --confirm <slug>", "--confirm", "Permanently remove the app and its data, but keep the repository and manifest. Review dependent secret references and retry if a machine is offline.", 1},
	{"bind", "<app> <role> <bridge-id> [--env prod|dev]", "--env", "Choose the machine a role of the manifest runs on. Roles may be on different machines: their processes reach each other through the Hub. Each machine needs its own grant and the same commit. Counts from the next start; a role that uses a volume stays on the volume's machine.", 3},
	{"unbind", "<app> <role> [--env prod|dev]", "--env", "Remove a binding: the role then runs where the app starts (the machine of the first process's role, else the first bound one, else the only granted one).", 2},
	{"grants", "<app> [--env prod|dev]", "--env", "Ask each machine whether it would run this app now.", 1},
	{"grant", "<app> --bridge <id> --path <checkout> [--env prod|dev] [--branch <branch>|--tag <pattern>]", "--bridge --path --env --branch --tag", "Let a machine prepare and run this app unattended, from the checkout at <path> (the top of the repository). Sealed here for that machine. prod uses the app's publish rule; dev may name its own.", 1},
	{"revoke", "<app> --bridge <id> [--env prod|dev]", "--bridge --env", "Take the grant back. A running app goes on; it does not start again.", 1},
	{"check", "<app> [--env prod|dev]", "--env", "Look for a new version now. Nothing is started.", 1},
	{"versions", "<app>", "", "List versions. Each is one commit.", 1},
	{"start", "<app> [--env prod|dev] [--version <n>|--commit <sha>]", "--env --version --commit", "Start the newest published version (prod), or a commit of the granted branch (dev). A running app is left as it is.", 1},
	{"stop", "<app>|<run-id> [--env prod|dev]", "--env", "Stop the app, or one run. Data is kept.", 1},
	{"restart", "<app> [--env prod|dev] [--version <n>|--commit <sha>]", "--env --version --commit", "Stop the app and start the newest version.", 1},
	{"rollback", "<app> [--version <n>]", "--version", "Run an older version; by default the one before the version that ran last.", 1},
	{"scripts", "<app> [--env prod|dev]", "--env", "Show the package that would run: processes, scripts and their inputs.", 1},
	{"run", "<app> <script> [--inputs-file <file.json>] [--env prod|dev] [--version <n>|--commit <sha>]", "--inputs-file --env --version --commit", "Run a script. The file is one JSON object: a secret is a string, a file input is a path or a list of paths. Secrets and files are sealed here and never stored at the hub.", 2},
	{"runs", "<app> [--env prod|dev] [--limit <n>]", "--env --limit", "History, newest first.", 1},
	{"link create", "<app> [--expires-hours <n>]", "--expires-hours", "Make a secret link to the published app: whoever has it can open the app, and nothing else. It lasts until revoked unless it expires. The URL is shown once. Only the owner can; an agent asks with an action card (ham-ctl action create, operation app.link.create).", 1},
	{"link list", "<app>", "", "List the app's links and whether they work. Never their URLs.", 1},
	{"link revoke", "<app> <link-id>", "", "End a link for good. What it has open closes within seconds.", 2},
	{"link audit", "<app>", "", "Who made, used and ended links.", 1},
	{"link off", "", "", "End every link of every app of yours.", 0},
	{"secret list", "<app> [--env prod|dev]", "--env", "List the app's secrets: name, version and whether there is a value. Never a value.", 1},
	{"secret set", "<app> <NAME> --value-file <file> [--env prod|dev]", "--value-file --env", "Set or replace a secret from a file (one final line break is dropped; - reads standard input). Sealed here; it cannot be read back. A running process keeps the old value until it starts again.", 2},
	{"secret reuse", "<app> <NAME> --from <app> [--from-env prod|dev] [--from-name <NAME>] [--env prod|dev]", "--from --from-env --from-name --env", "Use another app's or environment's secret here. It follows its changes.", 2},
	{"secret remove", "<app> <NAME> [--env prod|dev]", "--env", "Remove a secret's value.", 2},
	{"volumes", "<app> [--env prod|dev]", "--env", "List the app's volumes and the machine each is on.", 1},
	{"volume delete", "<app> <volume> --confirm <volume> [--env prod|dev]", "--confirm --env", "Delete a volume's data for good. Stop the app first and repeat the volume's name. The order is sealed here; the machine must be online.", 2},
	{"logs", "<app>|<run-id> [--process <name>] [--env prod|dev] [--offset <n>] [--limit <n>] [--grep <text>]", "--process --env --offset --limit --grep", "Output of a process of the app's newest run, or of a run.", 1},
}

CTL_APP_COMMON_FLAGS :: "--as --hub-url --user-token --bridge-endpoint --agent-token --vault-keyring --bridge-boot-id --config"

print_app_help :: proc(verb := "") {
	fmt.println("ham-ctl app — apps and scripts of your projects")
	fmt.println("")
	for v in CTL_APP_VERBS {
		if verb != "" && v.name != verb && !strings.has_prefix(v.name, strings.concatenate({verb, " "}, context.temp_allocator)) do continue
		fmt.printfln("  ham-ctl app %s %s", v.name, v.usage)
		fmt.printfln("      %s", v.help)
	}
	fmt.println("")
	fmt.println("<app> is an app id or its name (the manifest's file name). --env is prod by default.")
	fmt.println("Agents act for their owner. Needs the Apps & Scripts experiment.")
}

ctl_app_has_word :: proc(list, word: string) -> bool {
	rest := list
	for item in strings.split_iterator(&rest, " ") do if item == word do return true
	return false
}

// ctl_app_tokens makes one verb of the two words of a link, secret or volume command.
ctl_app_tokens :: proc(tokens: []string) -> []string {
	if len(tokens) < 2 || !ctl_app_has_word("link secret volume", tokens[0]) do return tokens
	out := make([]string, len(tokens) - 1, context.temp_allocator)
	out[0] = strings.concatenate({tokens[0], " ", tokens[1]}, context.temp_allocator)
	copy(out[1:], tokens[2:])
	return out
}

// ctl_app_check_usage returns the verb, or why the command is not valid. Unknown flags are refused, so a
// value meant as a secret is never ignored silently.
ctl_app_check_usage :: proc(tokens, args: []string) -> (verb: ^Ctl_App_Verb, problem: string) {
	for &v in CTL_APP_VERBS do if v.name == pos(tokens, 0) do verb = &v
	if verb == nil do return nil, "unknown app command; see ham-ctl app --help"
	usage := strings.concatenate({"usage: ham-ctl app ", verb.name, " ", verb.usage}, context.temp_allocator)
	for i := 0; i < len(args); i += 1 {
		if !strings.has_prefix(args[i], "--") do continue
		common := ctl_app_has_word(CTL_APP_COMMON_FLAGS, args[i])
		if !common && !ctl_app_has_word(verb.flags, args[i]) do return nil, usage
		if i + 1 >= len(args) || strings.has_prefix(args[i + 1], "--") do return nil, usage
		i += 1
	}
	if len(tokens) != verb.args + 1 do return nil, usage
	for token in tokens do if strings.trim_space(token) == "" do return nil, usage
	if has_flag(args, "--branch") && has_flag(args, "--tag") do return nil, "name a branch or a tag, not both"
	if has_flag(args, "--version") && has_flag(args, "--commit") do return nil, "name a version or a commit, not both"
	if env := option_value(args, "--env", "prod"); env != "prod" && env != "dev" do return nil, "--env is prod or dev"
	if env := option_value(args, "--from-env", "prod"); env != "prod" && env != "dev" do return nil, "--from-env is prod or dev"
	if verb.name == "secret set" && option_value(args, "--value-file", "") == "" do return nil, usage
	if verb.name == "secret reuse" && option_value(args, "--from", "") == "" do return nil, usage
	if verb.name == "delete" && option_value(args, "--confirm", "") == "" do return nil, "--confirm must repeat the app's slug"
	if verb.name == "volume delete" && option_value(args, "--confirm", "") != tokens[2] do return nil, "--confirm must repeat the volume's name: deleting its data cannot be undone"
	if version := option_value(args, "--version", "1"); has_flag(args, "--version") {
		n, ok := strconv.parse_int(version, 10)
		if !ok || n < 1 do return nil, "--version is a version number"
	}
	if hours := option_value(args, "--expires-hours", ""); has_flag(args, "--expires-hours") {
		n, ok := strconv.parse_int(hours, 10)
		if !ok || n < 1 || n > 8784 do return nil, "--expires-hours is 1 to 8784; leave it out for a link that lasts until revoked"
	}
	return verb, ""
}

Ctl_App_Release :: struct {
	kind: string `json:"kind"`,
	ref:  string `json:"ref"`,
}

ctl_app_release :: proc(args: []string, fallback := "") -> Maybe(Ctl_App_Release) {
	if tag := option_value(args, "--tag", ""); tag != "" do return Ctl_App_Release{"tag", tag}
	if branch := option_value(args, "--branch", fallback); branch != "" do return Ctl_App_Release{"branch", branch}
	return nil
}

Ctl_App_Choice :: struct {
	version: Maybe(int) `json:"version,omitempty"`,
	commit:  string     `json:"commit,omitempty"`,
}

ctl_app_choice :: proc(args: []string) -> Ctl_App_Choice {
	choice := Ctl_App_Choice{commit = option_value(args, "--commit", "")}
	if has_flag(args, "--version") do choice.version = int(ctl_parse_int_text(option_value(args, "--version", "")))
	return choice
}

ctl_app_is_run :: proc(ref: string) -> bool {
	return strings.has_prefix(ref, "apprun_")
}

// ctl_app_request is the request of a verb that needs nothing but its arguments.
ctl_app_request :: proc(tokens, args: []string) -> (req: Ctl_Request, ok: bool) {
	ref, env := pos(tokens, 1), option_value(args, "--env", "prod")
	query := ctl_query_make()
	in_env :: proc(method: httpc.Method, ref, env: string, rest: ..string) -> Ctl_Request {
		path := make([dynamic]string, context.temp_allocator)
		append(&path, "apps", ref, "envs", env)
		append(&path, ..rest)
		return {method = method, path = ctl_api(..path[:]), body = ctl_empty_object_body() if method == .POST else nil}
	}
	switch tokens[0] {
	case "list":
		ctl_query_add(&query, "project_id", option_value(args, "--project", ""))
		return {method = .GET, path = ctl_api("apps"), query = query[:]}, true
	case "show":
		if ctl_app_is_run(ref) do return {method = .GET, path = ctl_api("app-runs", ref)}, true
		return {method = .GET, path = ctl_api("apps", ref)}, true
	case "versions": return {method = .GET, path = ctl_api("apps", ref, "versions")}, true
	case "bind":
		req = in_env(.PUT, ref, env, "bindings", tokens[2])
		req.body = httpc.json_body(struct {bridge_id: string `json:"bridge_id"`}{tokens[3]})
		return req, true
	case "unbind": return in_env(.DELETE, ref, env, "bindings", tokens[2]), true
	case "grants": return in_env(.GET, ref, env, "grants"), true
	case "link create":
		body: struct {expires_in_hours: Maybe(int) `json:"expires_in_hours,omitempty"`}
		if has_flag(args, "--expires-hours") do body.expires_in_hours = int(ctl_parse_int_text(option_value(args, "--expires-hours", "")))
		req = in_env(.POST, ref, "prod", "links")
		req.body = httpc.json_body(body)
		return req, true
	case "link list": return in_env(.GET, ref, "prod", "links"), true
	case "link audit": return in_env(.GET, ref, "prod", "links", "audit"), true
	case "link revoke": return in_env(.POST, ref, "prod", "links", tokens[2], "revoke"), true
	case "link off": return {method = .POST, path = ctl_api("app-links", "off"), body = ctl_empty_object_body()}, true
	case "secret list": return in_env(.GET, ref, env, "secrets"), true
	case "secret remove": return in_env(.DELETE, ref, env, "secrets", tokens[2]), true
	case "volumes": return in_env(.GET, ref, env, "volumes"), true
	case "check": return in_env(.POST, ref, env, "check"), true
	case "scripts": return in_env(.GET, ref, env, "package"), true
	case "stop":
		if ctl_app_is_run(ref) do return {method = .POST, path = ctl_api("app-runs", ref, "stop"), body = ctl_empty_object_body()}, true
		return in_env(.POST, ref, env, "stop"), true
	case "start", "restart", "rollback":
		req = in_env(.POST, ref, env, tokens[0])
		req.body = httpc.json_body(ctl_app_choice(args))
		return req, true
	case "runs":
		ctl_query_add(&query, "limit", ctl_shell_uint_flag(args, "--limit", ""))
		req = in_env(.GET, ref, env, "runs")
		req.query = query[:]
		return req, true
	}
	return {}, false
}

ctl_app_command :: proc(cmd: []string, args: []string) {
	tokens := ctl_app_tokens(cmd[1:])
	if pos(tokens, 0) == "" || pos(tokens, 0) == "help" || has_flag(args, "--help") || has_flag(args, "-h") {
		print_app_help(pos(tokens, 1) if pos(tokens, 0) == "help" else pos(tokens, 0))
		return
	}
	verb, problem := ctl_app_check_usage(tokens, args[1:])
	if verb == nil {
		fmt.println(ctl_error_json(problem))
		os.exit(2)
	}
	transport, transport_ok := resolve_ctl_transport(args)
	if !transport_ok do os.exit(1)
	if req, simple := ctl_app_request(tokens, args); simple {
		ctl_projects_request_and_decrypt(transport, req, args)
		return
	}
	switch verb.name {
	case "create": ctl_app_create(transport, args)
	case "update": ctl_app_update(transport, tokens[1], args)
	case "delete": ctl_app_delete(transport, tokens[1], args)
	case "grant": ctl_app_grant(transport, tokens[1], args)
	case "revoke": ctl_app_revoke(transport, tokens[1], args)
	case "run": ctl_app_run(transport, tokens[1], tokens[2], args)
	case "secret set": ctl_app_secret_set(transport, tokens[1], tokens[2], args)
	case "secret reuse": ctl_app_secret_reuse(transport, tokens[1], tokens[2], args)
	case "volume delete": ctl_app_volume_delete(transport, tokens[1], tokens[2], args)
	case "logs": ctl_app_logs(transport, tokens[1], args)
	}
}

// ctl_app_fetch returns the data of a response; a failure is printed and exits.
ctl_app_fetch :: proc(transport: Ctl_Transport, req: Ctl_Request) -> json.Object {
	data, response, ok := ctl_app_try(transport, req)
	if !ok {
		fmt.println(response)
		os.exit(1)
	}
	return data
}

ctl_app_try :: proc(transport: Ctl_Transport, req: Ctl_Request) -> (data: json.Object, response: string, ok: bool) {
	status: int
	if transport.kind == .User do response, status, ok = ctl_hub_fetch(transport.hub, req, context.temp_allocator)
	else do response, ok = ctl_tasks_request_local(transport, req)
	if !ok && response == "" do response = CTL_HUB_REQUEST_FAILED
	if !ok || !ctl_capability_success(transport.kind, status, response) do return nil, response, false
	value, _ := ctl_parse_json_document(response)
	// The bridge wraps the hub's own envelope.
	for _ in 0 ..< 2 {
		object, is_object := value.(json.Object)
		if !is_object do break
		inner, has := object["data"]
		if !has do break
		value = inner
	}
	data, ok = value.(json.Object)
	return data, response, ok
}

ctl_app_text :: proc(object: json.Object, name: string) -> string {
	text, _ := object[name].(json.String)
	return string(text)
}

// ctl_app_env is an environment of an app as the hub shows it.
ctl_app_env :: proc(app: json.Object, name: string) -> json.Object {
	envs, _ := app["envs"].(json.Array)
	for item in envs do if env, is_object := item.(json.Object); is_object && ctl_app_text(env, "name") == name do return env
	return nil
}

// ── Create and update ────────────────────────────────────────────────────────

Ctl_App_Body :: struct {
	project_id:    string                 `json:"project_id,omitempty"`,
	name:          string                 `json:"name,omitempty"`,
	description:   string                 `json:"description,omitempty"`,
	manifest_path: string                 `json:"manifest_path,omitempty"`,
	release:       Maybe(Ctl_App_Release) `json:"release,omitempty"`,
}

// ctl_app_manifest checks a manifest file and returns its name and its path in the repository. Nothing
// else of it is sent: a bridge reads it from the commit.
ctl_app_manifest :: proc(path: string) -> (name, manifest_path, problem: string) {
	absolute, abs_err := filepath.abs(path, context.temp_allocator)
	if abs_err != nil do return "", "", "the manifest could not be read"
	slashed, _ := strings.replace_all(absolute, "\\", "/", context.temp_allocator)
	at := strings.last_index(slashed, "/.ninjy/apps/")
	if at < 0 || strings.contains(slashed[at + len("/.ninjy/apps/"):], "/") || !strings.has_suffix(slashed, ".json") do return "", "", "the manifest must be .ninjy/apps/<name>.json in the repository"
	bytes, read_err := os.read_entire_file(absolute, context.temp_allocator)
	if read_err != nil do return "", "", "the manifest could not be read"
	manifest, wrong, valid := app_manifest.parse(string(bytes))
	if !valid {
		defer app_manifest.error_destroy(wrong)
		return "", "", fmt.tprintf("%s %s", wrong.path, wrong.message)
	}
	defer app_manifest.manifest_destroy(&manifest)
	return strings.clone(manifest.name, context.temp_allocator), slashed[at + 1:], ""
}

ctl_app_create :: proc(transport: Ctl_Transport, args: []string) {
	project, file := option_value(args, "--project", ""), option_value(args, "--manifest", "")
	if project == "" || file == "" do ctl_print_error_exit("app create needs --project and --manifest")
	name, manifest_path, problem := ctl_app_manifest(file)
	if problem != "" do ctl_print_error_exit(problem)
	keyring := ctl_vault_keyring_for_write(args)
	body := Ctl_App_Body{project_id = project, manifest_path = manifest_path, release = ctl_app_release(args, "main")}
	body.name = ctl_seal_if(option_value(args, "--name", name), keyring)
	body.description = ctl_seal_if(option_value(args, "--description", ""), keyring)
	ctl_projects_request_and_decrypt(transport, {method = .POST, path = ctl_api("apps"), body = httpc.json_body(body)}, args)
}

ctl_app_update :: proc(transport: Ctl_Transport, ref: string, args: []string) {
	body := Ctl_App_Body{release = ctl_app_release(args)}
	name, description := option_value(args, "--name", ""), option_value(args, "--description", "")
	if name != "" || description != "" {
		keyring := ctl_vault_keyring_for_write(args)
		body.name, body.description = ctl_seal_if(name, keyring), ctl_seal_if(description, keyring)
	}
	ctl_projects_request_and_decrypt(transport, {method = .PATCH, path = ctl_api("apps", ref), body = httpc.json_body(body)}, args)
}

// ── Sealing ──────────────────────────────────────────────────────────────────

Ctl_App_Binding :: struct {
	boot_id, nonce: string,
	timestamp:      i64,
}

// ctl_app_binding is what makes a sealed document usable once, now, by one bridge process.
ctl_app_binding :: proc(transport: Ctl_Transport, bridge_id: string, args: []string) -> (b: Ctl_App_Binding, problem: string) {
	b.boot_id = option_value(args, "--bridge-boot-id", "") when ODIN_TEST else ""
	if b.boot_id == "" {
		response, ok := ctl_transport_fetch(transport, {method = .GET, path = ctl_api("bridges", bridge_id, "public-key")})
		if ok do b.boot_id = ctl_boot_id_from_response(response)
	}
	if !ctl_shell_boot_id_valid(b.boot_id) do return {}, "the machine has not announced a boot id; is it online?"
	return ctl_app_fresh(b.boot_id)
}

ctl_app_fresh :: proc(boot_id: string) -> (b: Ctl_App_Binding, problem: string) {
	random: [16]byte
	if !os_random.fill(random[:]) do return {}, "system randomness unavailable"
	return {boot_id, vault.hex_encode_lower(random[:], context.temp_allocator), time.to_unix_nanoseconds(time.now()) / 1_000_000}, ""
}

Ctl_App_Grant_Spec :: struct {
	bridge_id, session_id, kind, boot_id, nonce, app_id:       string,
	project_id, project_path, manifest_path, ref_kind, ref: string,
	timestamp: i64,
}

Ctl_App_Revoke_Spec :: struct {
	bridge_id, session_id, kind, boot_id, nonce, app_id: string,
	timestamp: i64,
}

Ctl_App_Sealed_Body :: struct {
	bridge_id: string `json:"bridge_id,omitempty"`,
	sealed:    string `json:"sealed"`,
}

// ctl_app_grant_spec is the grant of one environment, from the app as the hub shows it.
ctl_app_grant_spec :: proc(app: json.Object, env_name, bridge_id, path: string, rule: Maybe(Ctl_App_Release), b: Ctl_App_Binding) -> (spec: Ctl_App_Grant_Spec, problem: string) {
	env := ctl_app_env(app, env_name)
	release, _ := app["release"].(json.Object)
	if env == nil || release == nil do return {}, "the app's environment could not be read"
	spec = {
		bridge_id = bridge_id, session_id = ctl_app_text(env, "env_id"), kind = "app_grant", boot_id = b.boot_id, nonce = b.nonce, app_id = ctl_app_text(app, "app_id"),
		project_id = ctl_app_text(app, "project_id"), project_path = path, manifest_path = ctl_app_text(app, "manifest_path"),
		ref_kind = ctl_app_text(release, "kind"), ref = ctl_app_text(release, "ref"), timestamp = b.timestamp,
	}
	if own, given := rule.?; given {
		if env_name == "prod" do return {}, "prod is granted the app's publish rule; change it with ham-ctl app update"
		spec.ref_kind, spec.ref = own.kind, own.ref
	}
	return spec, ""
}

// ctl_app_seal seals an app document the bridge executes or reads (grant, grant
// removal, run input, volume delete, stored secret, secret reference) under the
// command label. With an agent's delegated keyring, the agent's bridge seals it
// (agent.app.seal), so ham-ctl never holds the key.
ctl_app_seal :: proc(spec: $T, args: []string) -> string {
	text, encoded := vault.wire_encode(spec, context.temp_allocator)
	if !encoded do ctl_print_error_exit("the sealed document could not be encoded")
	defer crypto.zero_explicit(raw_data(text), len(text))
	keyring := ctl_vault_keyring_for_write(args)
	if vault.keyring_is_delegated(keyring) {
		sealed, problem := ctl_vault_bridge_app_seal(text, context.temp_allocator)
		if problem != "" do ctl_print_error_exit(problem)
		return sealed
	}
	sealed, ok := vault.seal_command_string(text, keyring, context.temp_allocator)
	if !ok do ctl_print_error_exit("vault encryption failed; refusing to send plaintext")
	return sealed
}

ctl_app_grant :: proc(transport: Ctl_Transport, ref: string, args: []string) {
	bridge_id, path, env := option_value(args, "--bridge", ""), option_value(args, "--path", ""), option_value(args, "--env", "prod")
	// The checkout is on that machine, which may not be this one.
	if bridge_id == "" || path == "" do ctl_print_error_exit("app grant needs --bridge and --path (the top of the checkout on that machine)")
	app := ctl_app_fetch(transport, {method = .GET, path = ctl_api("apps", ref)})
	binding, problem := ctl_app_binding(transport, bridge_id, args)
	spec: Ctl_App_Grant_Spec
	if problem == "" do spec, problem = ctl_app_grant_spec(app, env, bridge_id, path, ctl_app_release(args), binding)
	if problem != "" do ctl_print_error_exit(problem)
	body := Ctl_App_Sealed_Body{bridge_id, ctl_app_seal(spec, args)}
	ctl_projects_request_and_decrypt(transport, {method = .POST, path = ctl_api("apps", ref, "envs", env, "grants"), body = httpc.json_body(body)}, args)
}

ctl_app_revoke :: proc(transport: Ctl_Transport, ref: string, args: []string) {
	bridge_id, env_name := option_value(args, "--bridge", ""), option_value(args, "--env", "prod")
	if bridge_id == "" do ctl_print_error_exit("app revoke needs --bridge")
	app := ctl_app_fetch(transport, {method = .GET, path = ctl_api("apps", ref)})
	env := ctl_app_env(app, env_name)
	binding, problem := ctl_app_binding(transport, bridge_id, args)
	if problem == "" && env == nil do problem = "the app's environment could not be read"
	if problem != "" do ctl_print_error_exit(problem)
	spec := Ctl_App_Revoke_Spec {
		bridge_id = bridge_id, session_id = ctl_app_text(env, "env_id"), kind = "app_grant_remove", boot_id = binding.boot_id, nonce = binding.nonce,
		app_id = ctl_app_text(app, "app_id"), timestamp = binding.timestamp,
	}
	body := Ctl_App_Sealed_Body{bridge_id, ctl_app_seal(spec, args)}
	ctl_projects_request_and_decrypt(transport, {method = .POST, path = ctl_api("apps", ref, "envs", env_name, "grants", "revoke"), body = httpc.json_body(body)}, args)
}

// ── Secrets and volumes (docs/app-data.md) ───────────────────────────────────

Ctl_App_Secret_Body :: struct {
	sealed:      string `json:"sealed"`,
	from_env_id: string `json:"from_env_id,omitempty"`,
	from_name:   string `json:"from_name,omitempty"`,
}

// ctl_app_secret_value reads a secret from a file, without the line break an editor adds. A message
// never repeats it.
ctl_app_secret_value :: proc(path: string, allocator := context.allocator) -> (value, problem: string) {
	bytes: []byte
	err: os.Error
	if path == "-" do bytes, err = os.read_entire_file(os.stdin, allocator)
	else do bytes, err = os.read_entire_file(path, allocator)
	if err != nil do return "", "the value file could not be read"
	value = strings.trim_suffix(strings.trim_suffix(string(bytes), "\n"), "\r")
	switch {
	case value == "": problem = "the value file is empty"
	case len(value) > app_manifest.VALUE_MAX_BYTES: problem = "the value is too large"
	case strings.index_byte(value, 0) >= 0 || !utf8.valid_string(value): problem = "the value must be text without NUL"
	}
	return
}

// ctl_app_must_env is an environment of an app, or an error.
ctl_app_must_env :: proc(transport: Ctl_Transport, ref, name: string) -> (app_id, env_id: string) {
	app := ctl_app_fetch(transport, {method = .GET, path = ctl_api("apps", ref)})
	app_id, env_id = ctl_app_text(app, "app_id"), ctl_app_text(ctl_app_env(app, name), "env_id")
	if app_id == "" || env_id == "" do ctl_print_error_exit("the app's environment could not be read")
	return
}

ctl_app_secret_set :: proc(transport: Ctl_Transport, ref, name: string, args: []string) {
	env := option_value(args, "--env", "prod")
	value, problem := ctl_app_secret_value(option_value(args, "--value-file", ""))
	if problem != "" do ctl_print_error_exit(problem)
	app_id, env_id := ctl_app_must_env(transport, ref, env)
	body := Ctl_App_Secret_Body{sealed = ctl_app_seal(contracts.App_Secret_Document{contracts.APP_SECRET_DOCUMENT, app_id, env_id, name, value}, args)}
	ctl_projects_request_and_decrypt(transport, {method = .PUT, path = ctl_api("apps", ref, "envs", env, "secrets", name), body = httpc.json_body(body)}, args)
}

ctl_app_secret_reuse :: proc(transport: Ctl_Transport, ref, name: string, args: []string) {
	env := option_value(args, "--env", "prod")
	app_id, env_id := ctl_app_must_env(transport, ref, env)
	from_app, from_env := ctl_app_must_env(transport, option_value(args, "--from", ""), option_value(args, "--from-env", "prod"))
	from_name := option_value(args, "--from-name", name)
	document := contracts.App_Secret_Reference_Document{contracts.APP_SECRET_REFERENCE_DOCUMENT, app_id, env_id, name, from_app, from_env, from_name}
	body := Ctl_App_Secret_Body{ctl_app_seal(document, args), from_env, from_name}
	ctl_projects_request_and_decrypt(transport, {method = .PUT, path = ctl_api("apps", ref, "envs", env, "secrets", name), body = httpc.json_body(body)}, args)
}

Ctl_App_Volume_Delete_Body :: struct {
	confirm: string `json:"confirm"`,
	sealed:  string `json:"sealed"`,
}

// ctl_app_live_volume is the volume that has a name now.
ctl_app_live_volume :: proc(data: json.Object, name: string) -> (volume_id, bridge_id: string) {
	volumes, _ := data["volumes"].(json.Array)
	for item in volumes do if v, is_object := item.(json.Object); is_object && ctl_app_text(v, "name") == name && ctl_app_text(v, "state") != "deleted" {
		return ctl_app_text(v, "volume_id"), ctl_app_text(v, "bridge_id")
	}
	return
}

ctl_app_volume_order :: proc(app_id, env_id, bridge_id, name: string, b: Ctl_App_Binding) -> contracts.App_Volume_Delete_Document {
	return {bridge_id = bridge_id, session_id = env_id, kind = contracts.APP_VOLUME_DELETE_COMMAND, boot_id = b.boot_id, nonce = b.nonce, app_id = app_id, name = name, timestamp = b.timestamp}
}

ctl_app_volume_delete :: proc(transport: Ctl_Transport, ref, name: string, args: []string) {
	env := option_value(args, "--env", "prod")
	app_id, env_id := ctl_app_must_env(transport, ref, env)
	volume_id, bridge_id := ctl_app_live_volume(ctl_app_fetch(transport, {method = .GET, path = ctl_api("apps", ref, "envs", env, "volumes")}), name)
	if volume_id == "" do ctl_print_error_exit("the app has no volume with this name")
	binding, problem := ctl_app_binding(transport, bridge_id, args)
	if problem != "" do ctl_print_error_exit(problem)
	body := Ctl_App_Volume_Delete_Body{name, ctl_app_seal(ctl_app_volume_order(app_id, env_id, bridge_id, name, binding), args)}
	ctl_projects_request_and_decrypt(transport, {method = .POST, path = ctl_api("apps", ref, "envs", env, "volumes", volume_id, "delete"), body = httpc.json_body(body)}, args)
}

// ── Script runs ──────────────────────────────────────────────────────────────

Ctl_App_Input_File :: struct {
	input, path, name: string,
	size:              i64,
}

Ctl_App_Inputs :: struct {
	submission: string, // what the hub gets and stores: no secret, no file content
	secrets:    [][2]string,
	files:      []Ctl_App_Input_File,
}

// ctl_app_inputs turns an inputs file into a submission and what is sent sealed. Only the types of the
// inputs are read here; the hub and the bridge check the values. A message never repeats a value.
ctl_app_inputs :: proc(definitions: json.Array, values: json.Object, allocator := context.temp_allocator) -> (out: Ctl_App_Inputs, problem: string) {
	context.allocator = allocator
	Wire_File :: struct {name: string, size: i64}
	document := make(json.Object)
	secrets := make([dynamic][2]string)
	files := make([dynamic]Ctl_App_Input_File)
	for name, value in values {
		type := ""
		for item in definitions do if d, is_object := item.(json.Object); is_object && ctl_app_text(d, "name") == name do type = ctl_app_text(d, "type")
		wrong := fmt.aprintf("%s: this is the wrong kind of value", name)
		switch type {
		case "": return {}, "the inputs file has a value that is not one of this script's inputs"
		case "secret":
			text, is_text := value.(json.String)
			if !is_text do return {}, wrong
			append(&secrets, [2]string{strings.clone(name), string(text)})
			marker := make(json.Object)
			marker["secret"] = json.Boolean(true)
			document[name] = marker
		case "file":
			paths := make([dynamic]string)
			#partial switch v in value {
			case json.String: append(&paths, string(v))
			case json.Array:
				for item in v {
					path, is_text := item.(json.String)
					if !is_text do return {}, wrong
					append(&paths, string(path))
				}
			case: return {}, wrong
			}
			list := make(json.Array)
			for path in paths {
				info, err := os.stat(path, allocator)
				if err != nil || info.type != .Regular do return {}, fmt.aprintf("%s: a file could not be read", name)
				append(&files, Ctl_App_Input_File{strings.clone(name), path, filepath.base(path), info.size})
				entry := make(json.Object)
				entry["name"], entry["size"] = json.String(filepath.base(path)), json.Integer(info.size)
				append(&list, json.Value(entry))
			}
			document[name] = list
		case "number":
			#partial switch v in value {
			case json.String: document[name] = v
			case json.Integer: document[name] = json.String(fmt.aprintf("%d", i64(v)))
			case json.Float:
				buffer := make([]byte, 400)
				document[name] = json.String(strings.trim_prefix(strconv.write_float(buffer, f64(v), 'f', -1, 64), "+"))
			case: return {}, wrong
			}
		case: document[name] = value
		}
	}
	bytes, err := json.marshal(document, {sort_maps_by_key = true})
	if err != nil do return {}, "the inputs could not be encoded"
	return {string(bytes), secrets[:], files[:]}, ""
}

Ctl_App_Run_Body :: struct {
	inputs:  string     `json:"inputs"`,
	version: Maybe(int) `json:"version,omitempty"`,
	commit:  string     `json:"commit,omitempty"`,
}

Ctl_App_Input_Spec :: struct {
	bridge_id, session_id, kind, boot_id, nonce, app_id, env_id, input, name, data: string,
	timestamp, offset: i64,
}

ctl_app_run :: proc(transport: Ctl_Transport, ref, script: string, args: []string) {
	env, choice := option_value(args, "--env", "prod"), ctl_app_choice(args)
	inputs := Ctl_App_Inputs{submission = "{}"}
	if file := option_value(args, "--inputs-file", ""); file != "" {
		info, stat_err := os.stat(file, context.temp_allocator)
		if stat_err != nil || info.size > CTL_APP_INPUTS_FILE_MAX do ctl_print_error_exit("the inputs file could not be read, or is larger than 1 MiB")
		bytes, read_err := os.read_entire_file(file, context.temp_allocator)
		values: json.Value
		parsed := read_err == nil
		if parsed do values, parsed = ctl_parse_json_document(string(bytes))
		object, is_object := values.(json.Object)
		if !parsed || !is_object do ctl_print_error_exit("the inputs file must be one JSON object")
		problem: string
		inputs, problem = ctl_app_inputs(ctl_app_definitions(transport, ref, env, script, choice), object)
		if problem != "" do ctl_print_error_exit(problem)
	}
	body := Ctl_App_Run_Body{inputs.submission, choice.version, choice.commit}
	request := Ctl_Request{method = .POST, path = ctl_api("apps", ref, "envs", env, "scripts", script, "runs"), body = httpc.json_body(body)}
	if len(inputs.secrets) == 0 && len(inputs.files) == 0 {
		ctl_projects_request_and_decrypt(transport, request, args)
		return
	}
	data := ctl_app_fetch(transport, request)
	run, _ := data["run"].(json.Object)
	if problem := ctl_app_send_inputs(transport, run, &inputs, args); problem != "" {
		// Without its inputs the run would only wait until it fails.
		run_id := ctl_app_text(run, "run_id")
		_, _, stopped := ctl_app_try(transport, {method = .POST, path = ctl_api("app-runs", run_id, "stop"), body = ctl_empty_object_body()})
		ctl_print_error_exit(fmt.tprintf("the inputs of run %s were not delivered (%s); %s", run_id, problem, "the run was stopped" if stopped else "stop it with ham-ctl app stop"))
	}
	ctl_projects_request_and_decrypt(transport, {method = .GET, path = ctl_api("app-runs", ctl_app_text(run, "run_id"))}, args)
}

// ctl_app_definitions are the inputs of the script that would run.
ctl_app_definitions :: proc(transport: Ctl_Transport, ref, env, script: string, choice: Ctl_App_Choice) -> json.Array {
	commit := choice.commit
	if version, given := choice.version.?; given {
		list, _ := ctl_app_fetch(transport, {method = .GET, path = ctl_api("apps", ref, "versions")})["versions"].(json.Array)
		for item in list do if v, is_object := item.(json.Object); is_object {
			if number, is_int := v["number"].(json.Integer); is_int && int(number) == version do commit = ctl_app_text(v, "commit")
		}
	}
	get :: proc(transport: Ctl_Transport, ref, env, commit: string) -> json.Object {
		query := ctl_query_make()
		ctl_query_add(&query, "commit", commit)
		return ctl_app_fetch(transport, {method = .GET, path = ctl_api("apps", ref, "envs", env, "package"), query = query[:]})
	}
	data := get(transport, ref, env, commit)
	if known, _ := data["known"].(json.Boolean); !known && choice.version == nil {
		// Never looked at: ask the machine.
		found := ctl_app_fetch(transport, {method = .POST, path = ctl_api("apps", ref, "envs", env, "check"), body = ctl_empty_object_body()})
		if commit == "" do commit = ctl_app_text(found, "commit")
		data = get(transport, ref, env, commit)
	}
	scripts, _ := data["scripts"].(json.Array)
	for item in scripts do if s, is_object := item.(json.Object); is_object && ctl_app_text(s, "name") == script {
		definitions, _ := s["inputs"].(json.Array)
		return definitions
	}
	ctl_print_error_exit("the script was not found in the version that would run")
}

// ctl_app_send_inputs seals each secret and each file part to the run's bridge. The first problem ends it.
ctl_app_send_inputs :: proc(transport: Ctl_Transport, run: json.Object, inputs: ^Ctl_App_Inputs, args: []string) -> (problem: string) {
	base := Ctl_App_Input_Spec{bridge_id = ctl_app_text(run, "bridge_id"), session_id = ctl_app_text(run, "run_id"), app_id = ctl_app_text(run, "app_id"), env_id = ctl_app_text(run, "env_id")}
	binding: Ctl_App_Binding
	binding, problem = ctl_app_binding(transport, base.bridge_id, args)
	if problem != "" do return
	base.boot_id = binding.boot_id
	send :: proc(transport: Ctl_Transport, spec: Ctl_App_Input_Spec, args: []string) -> (problem: string) {
		spec, fresh := spec, Ctl_App_Binding{}
		fresh, problem = ctl_app_fresh(spec.boot_id)
		if problem != "" do return
		spec.nonce, spec.timestamp = fresh.nonce, fresh.timestamp
		body := Ctl_App_Sealed_Body{sealed = ctl_app_seal(spec, args)}
		_, response, ok := ctl_app_try(transport, {method = .POST, path = ctl_api("app-runs", spec.session_id, "inputs"), body = httpc.json_body(body)})
		return "" if ok else response
	}
	for secret in inputs.secrets {
		spec := base
		spec.kind, spec.input, spec.data = "app_run_secret", secret[0], secret[1]
		if problem = send(transport, spec, args); problem != "" do return
	}
	for file in inputs.files {
		handle, open_err := os.open(file.path)
		if open_err != nil do return "a file could not be read"
		defer os.close(handle)
		part := make([]byte, CTL_APP_FILE_PART)
		defer delete(part)
		for offset := i64(0); offset < file.size || offset == 0; {
			want := int(min(file.size - offset, CTL_APP_FILE_PART))
			got := 0
			if want > 0 {
				read_err: os.Error
				got, read_err = os.read_at(handle, part[:want], offset)
				if read_err != nil || got <= 0 do return "a file changed while it was read"
			}
			spec := base
			spec.kind, spec.input, spec.name, spec.offset = "app_run_file", file.input, file.name, offset
			encoded, encode_err := base64.encode(part[:got])
			if encode_err != nil do return "a file could not be encoded"
			spec.data = encoded
			problem = send(transport, spec, args)
			delete(encoded)
			if problem != "" do return
			offset += i64(got)
			if file.size == 0 do break
		}
	}
	return ""
}

// ── Logs ─────────────────────────────────────────────────────────────────────

ctl_app_logs :: proc(transport: Ctl_Transport, ref: string, args: []string) {
	run_id := ref
	if !ctl_app_is_run(ref) {
		env := ctl_app_env(ctl_app_fetch(transport, {method = .GET, path = ctl_api("apps", ref)}), option_value(args, "--env", "prod"))
		run, _ := env["run"].(json.Object)
		run_id = ctl_app_text(run, "run_id")
		if run_id == "" do ctl_print_error_exit("the app never ran in this environment")
	}
	query := ctl_query_make()
	for flag in ([]string{"process", "offset", "limit", "grep"}) do ctl_query_add(&query, flag, option_value(args, strings.concatenate({"--", flag}, context.temp_allocator), ""))
	ctl_projects_request_and_decrypt(transport, {method = .GET, path = ctl_api("app-runs", run_id, "logs"), query = query[:]}, args)
}


// The preview is owner-authenticated; use its stable app id for machine orders and the mutation.
ctl_app_delete :: proc(transport: Ctl_Transport, ref: string, args: []string) {
	plan := ctl_app_fetch(transport, {method = .GET, path = ctl_api("apps", ref, "deletion")})
	id, slug := ctl_app_text(plan, "app_id"), ctl_app_text(plan, "slug")
	confirm := option_value(args, "--confirm", "")
	if id == "" || slug == "" || confirm != slug do ctl_print_error_exit("--confirm must repeat the app's slug")
	references, _ := plan["references"].(json.Array)
	for item in references {
		if row, ok := item.(json.Object); ok {
			fmt.eprintfln("Will unset %s / %s / %s", ctl_app_text(row, "slug"), ctl_app_text(row, "env"), ctl_app_text(row, "name"))
		}
	}
	grants := ctl_app_delete_orders(transport, plan, id, "grants", args)
	volumes := ctl_app_delete_orders(transport, plan, id, "volumes", args)
	body := struct {confirm: string, references: json.Array, grants, volumes: []Ctl_App_Delete_Order}{confirm, references, grants, volumes}
	ctl_projects_request_and_decrypt(transport, {method = .DELETE, path = ctl_api("apps", id), body = httpc.json_body(body)}, args)
}

Ctl_App_Delete_Order :: struct {
	id, sealed: string,
}

ctl_app_delete_orders :: proc(transport: Ctl_Transport, plan: json.Object, app_id, kind: string, args: []string) -> []Ctl_App_Delete_Order {
	items, _ := plan[kind].(json.Array)
	result := make([dynamic]Ctl_App_Delete_Order, 0, len(items), context.temp_allocator)
	for item in items {
		row, ok := item.(json.Object)
		if !ok do continue
		id, env, bridge := ctl_app_text(row, "id"), ctl_app_text(row, "env_id"), ctl_app_text(row, "bridge_id")
		if removed, _ := row["removed"].(json.Boolean); removed {
			if kind == "volumes" {
				fmt.eprintfln("Volume %s on removed machine %s will be forgotten. Data on that machine will not be erased.", ctl_app_text(row, "name"), bridge)
			} else {
				fmt.eprintfln("Grant %s on removed machine %s will be forgotten.", id, bridge)
			}
			continue
		}
		binding, problem := ctl_app_binding(transport, bridge, args)
		if problem != "" {
			fmt.eprintfln("%s: %s", bridge, problem)
			continue // report any pending work in the Hub response, preserving progress on online machines
		}
		sealed: string
		if kind == "grants" {
			sealed = ctl_app_seal(Ctl_App_Revoke_Spec{bridge, env, "app_grant_remove", binding.boot_id, binding.nonce, app_id, binding.timestamp}, args)
		} else {
			sealed = ctl_app_seal(ctl_app_volume_order(app_id, env, bridge, ctl_app_text(row, "name"), binding), args)
		}
		append(&result, Ctl_App_Delete_Order{id, sealed})
	}
	return result[:]
}
