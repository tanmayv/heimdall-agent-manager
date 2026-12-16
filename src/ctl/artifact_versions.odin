package main

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import jsonx "odin_test:lib/jsonx"
import vault "odin_test:lib/vault"

// ── Versioned artifacts: update, versions, rollback, outline, read, patch ────
// (REQ-ART-P1..P4). The Hub is blind (vault:v2): content and change_summary are
// sealed here with the account keyring before they leave ham-ctl, and every
// structural operation (outline, scoped read, patch) runs on content decrypted
// locally. Each `artifact_*_run` proc returns its stdout text and exit code
// instead of exiting, so tests drive them against a fake Bridge.

// Exit codes: 0 ok, 1 error, 2 usage, 3 version_conflict (the artifact moved on
// since --base-version; re-read it and retry).
ARTIFACT_EXIT_CONFLICT :: 3

// ctl_artifact_value_flag names the artifact flags that take a value, so
// command_tokens never mistakes their values for positionals.
ctl_artifact_value_flag :: proc(flag: string) -> bool {
	switch flag {
	case "--base-version", "--to-version", "--lines", "--section", "--ops-file", "--replace",
	     "--with", "--with-file", "--element-id", "--directory", "--before",
	     "--thread", "--thread-id", "--anchor-file", "--mention", "--mentions", "--context-lines",
	     "--addressed-in-version", "--body-file":
		return true
	}
	return false
}

Artifact_Run_Result :: struct {
	out:  string,
	code: int,
}

@(private = "file")
run_error :: proc(message: string, code := 1, extra: ..string) -> Artifact_Run_Result {
	return Artifact_Run_Result{out = ctl_error_json(message, ..extra), code = code}
}

// Artifact_Fetched is one version of an artifact with its content DECRYPTED.
Artifact_Fetched :: struct {
	id, kind, content_type, mime, ext: string,
	version_no, current_version:      int,
	content:                          string,
}

@(private = "file")
json_field_string :: proc(root: json.Value, key: string) -> string {
	v, ok := jsonx.find_value(root, key)
	if !ok do return ""
	if s, is_s := v.(json.String); is_s do return string(s)
	return ""
}

@(private = "file")
json_field_int :: proc(root: json.Value, key: string) -> int {
	v, ok := jsonx.find_value(root, key)
	if !ok do return 0
	#partial switch n in v {
	case json.Integer: return int(n)
	case json.Float: return int(n)
	}
	return 0
}

// artifact_hub_failure turns a non-ok Bridge response into a result: 409
// version_conflict becomes a clear, structured error with exit code 3.
artifact_hub_failure :: proc(response, artifact_id: string, base_version: int) -> Artifact_Run_Result {
	if strings.contains(response, "version_conflict") {
		current := artifact_conflict_current_version(response)
		msg := fmt.tprintf("version_conflict: artifact %s is at v%d, not v%d. Re-read it (`ham-ctl artifact outline %s` or `artifact read %s`) and retry with --base-version %d.", artifact_id, current, base_version, artifact_id, artifact_id, current)
		if current <= 0 do msg = fmt.tprintf("version_conflict: artifact %s changed since v%d. Re-read it and retry with its current version as --base-version.", artifact_id, base_version)
		return run_error(msg, ARTIFACT_EXIT_CONFLICT, json_kv("code", "version_conflict"), json_kv("artifact_id", artifact_id), json_kv_raw("base_version", fmt.tprintf("%d", base_version)), json_kv_raw("current_version", fmt.tprintf("%d", current)))
	}
	return Artifact_Run_Result{out = strings.trim_space(response), code = 1}
}

// artifact_conflict_current_version finds "current_version":N in a Hub error
// body, which the Bridge forwards as an escaped string inside its message.
artifact_conflict_current_version :: proc(response: string) -> int {
	at := strings.index(response, "current_version")
	if at < 0 do return 0
	i := at + len("current_version")
	for i < len(response) && (response[i] < '0' || response[i] > '9') {
		if i - at > 32 do return 0
		i += 1
	}
	n := 0
	for i < len(response) && response[i] >= '0' && response[i] <= '9' {
		n = n * 10 + int(response[i] - '0')
		i += 1
	}
	return n
}

@(private = "file")
artifact_call :: proc(endpoint, token, method, params: string) -> (string, bool) {
	response, ok := ctl_agent_local_call(endpoint, token, method, params)
	if !ok do return `{"ok":false,"message":"local Bridge endpoint is not reachable"}`, false
	return response, strings.contains(response, `"ok":true`)
}

// artifact_fetch reads one version (0 = current) with its content and opens it
// locally. Sealed content without a usable keyring is an error, never shown.
artifact_fetch :: proc(endpoint, token, id: string, version: int, keyring: ^vault.Vault_Keyring, key_ok: bool) -> (Artifact_Fetched, Artifact_Run_Result) {
	fields := make([dynamic]string, context.temp_allocator)
	append(&fields, json_kv("artifact_id", id), json_kv_raw("with_content", "true"))
	if version > 0 do append(&fields, json_kv_raw("version", fmt.tprintf("%d", version)))
	response, ok := artifact_call(endpoint, token, "agent.artifact.show", json_object_from_slice(fields[:]))
	if !ok do return {}, artifact_hub_failure(response, id, version)
	root, parsed := jsonx.parse_body(response, context.temp_allocator)
	if !parsed do return {}, run_error("artifact response is not valid JSON")
	f := Artifact_Fetched{
		id = id,
		kind = json_field_string(root, "kind"),
		content_type = json_field_string(root, "content_type"),
		mime = json_field_string(root, "mime"),
		ext = json_field_string(root, "ext"),
		current_version = json_field_int(root, "current_version"),
	}
	f.version_no = version if version > 0 else f.current_version
	if v := json_field_int(root, "version_no"); v > 0 do f.version_no = v
	if version > 0 && f.version_no != version do return {}, run_error(fmt.tprintf("asked for v%d of %s but the Hub served v%d", version, id, f.version_no))
	sealed := json_field_string(root, "content")
	if !vault.is_armored(sealed) {
		f.content = sealed // legacy plaintext content
		return f, {}
	}
	if !key_ok || keyring == nil do return {}, run_error("vault keyring unavailable: cannot decrypt the artifact locally (see `ham-ctl vault status`)")
	plain, res := ctl_vault_open(sealed, keyring, context.temp_allocator)
	if res != .Ok do return {}, run_error(fmt.tprintf("cannot decrypt artifact %s v%d (%v; see `ham-ctl vault status`)", id, f.version_no, res))
	f.content = plain
	return f, {}
}

@(private = "file")
artifact_id_from_args :: proc(tokens, args: []string) -> string {
	id := pos(tokens, 1)
	if id == "" do id = option_value(args, "--artifact-id", option_value(args, "--artifact", ""))
	return id
}

@(private = "file")
base_version_flag :: proc(args: []string, name := "--base-version") -> (int, string) {
	raw := option_value(args, name, "")
	if raw == "" do return 0, fmt.tprintf("%s <N> is required: the version your change is based on (see `artifact versions`)", name)
	n, ok := artifact_version_arg(raw)
	if !ok do return 0, fmt.tprintf("%s %q must be a positive version number", name, raw)
	return n, ""
}

@(private = "file")
summary_flag :: proc(args: []string) -> (string, string) {
	s := strings.trim_space(option_value(args, "--summary", ""))
	if s == "" do return "", "--summary '<what changed>' is required (stored sealed as the version's change_summary)"
	return s, ""
}

// artifact_write_version seals content + summary and uploads v(base+1).
artifact_write_version :: proc(endpoint, token, id: string, base_version: int, content, summary, content_type, mime, ext: string, keyring: ^vault.Vault_Keyring) -> Artifact_Run_Result {
	if size_err := ctl_artifact_content_size_error(len(content)); size_err != "" do return run_error(size_err)
	sealed_content, c_ok := ctl_vault_seal(content, keyring, context.temp_allocator)
	sealed_summary, s_ok := ctl_vault_seal(summary, keyring, context.temp_allocator)
	if !c_ok || !s_ok do return run_error("vault encryption failed; refusing to send plaintext")
	fields := make([dynamic]string, context.temp_allocator)
	append(&fields, json_kv("artifact_id", id), json_kv_raw("base_version", fmt.tprintf("%d", base_version)), json_kv("content", sealed_content), json_kv("change_summary", sealed_summary))
	if content_type != "" do append(&fields, json_kv("content_type", content_type))
	if mime != "" do append(&fields, json_kv("mime", mime))
	if ext != "" do append(&fields, json_kv("ext", ext))
	response, ok := artifact_call(endpoint, token, "agent.artifact.update", json_object_from_slice(fields[:]))
	if !ok do return artifact_hub_failure(response, id, base_version)
	return artifact_version_success(response, id, base_version, len(content))
}

@(private = "file")
artifact_version_success :: proc(response, id: string, base_version, size: int) -> Artifact_Run_Result {
	root, _ := jsonx.parse_body(response, context.temp_allocator)
	v := json_field_int(root, "version_no")
	fields := make([dynamic]string, context.temp_allocator)
	append(&fields, json_kv_raw("ok", "true"), json_kv("artifact_id", id), json_kv_raw("version_no", fmt.tprintf("%d", v)))
	if base_version > 0 do append(&fields, json_kv_raw("base_version", fmt.tprintf("%d", base_version)))
	if rb := json_field_int(root, "rollback_of"); rb > 0 do append(&fields, json_kv_raw("rollback_of", fmt.tprintf("%d", rb)))
	if size >= 0 do append(&fields, json_kv_raw("size_bytes", fmt.tprintf("%d", size)))
	append(&fields, json_kv("link", fmt.tprintf("artifact://%s@v%d", id, v)))
	return Artifact_Run_Result{out = json_object_from_slice(fields[:]), code = 0}
}

// artifact_update_run: `artifact update <id> --base-version N --summary S
// (--file P | --directory D [--entry E] | --content T | --stdin) [--content-type T]`.
artifact_update_run :: proc(endpoint, token: string, tokens, args: []string) -> Artifact_Run_Result {
	context.allocator = context.temp_allocator // one short-lived command: the JSON helpers allocate freely
	raw_id := artifact_id_from_args(tokens, args)
	if raw_id == "" do return run_error("usage: ham-ctl artifact update <id> --base-version N --summary '...' (--file <path> | --directory <dir> | --content <text> | --stdin)", 2)
	id, _, ref_err := artifact_ref_parse(raw_id)
	if ref_err != "" do return run_error(ref_err, 2)
	base, base_err := base_version_flag(args)
	if base_err != "" do return run_error(base_err, 2)
	summary, sum_err := summary_flag(args)
	if sum_err != "" do return run_error(sum_err, 2)
	sources := 0
	for f in ([]string{"--file", "--directory", "--content"}) do if has_flag(args, f) do sources += 1
	if has_flag(args, "--stdin") do sources += 1
	if sources != 1 do return run_error("give exactly one of --file, --directory, --content or --stdin", 2)
	keyring, key_ok := ctl_read_vault_keyring(args, context.temp_allocator)
	if !key_ok do return run_error("vault keyring unavailable; refusing to send plaintext (approve or unseal the bridge and retry)")

	// The head's type travels with the new version unless --content-type says otherwise.
	meta, meta_ok := artifact_call(endpoint, token, "agent.artifact.show", json_object(json_kv("artifact_id", id)))
	if !meta_ok do return artifact_hub_failure(meta, id, base)
	root, _ := jsonx.parse_body(meta, context.temp_allocator)
	kind := json_field_string(root, "kind")
	content_type := option_value(args, "--content-type", json_field_string(root, "content_type"))
	mime := json_field_string(root, "mime")
	if has_flag(args, "--content-type") do mime = content_type
	ext := json_field_string(root, "ext")

	content: string
	if kind == HTML_BUNDLE_KIND {
		bundle, bundle_err := html_bundle_package_from_args(args, context.temp_allocator)
		if bundle_err != "" do return run_error(fmt.tprintf("html-bundle: %s", bundle_err))
		content = string(bundle.zip)
		content_type, mime = HTML_BUNDLE_CONTENT_TYPE, HTML_BUNDLE_CONTENT_TYPE
	} else if has_flag(args, "--directory") {
		return run_error(fmt.tprintf("--directory only applies to %s artifacts (this one is %q)", HTML_BUNDLE_KIND, kind), 2)
	} else if path := option_value(args, "--file", ""); path != "" {
		data, err := os.read_entire_file(path, context.temp_allocator)
		if err != nil do return run_error(fmt.tprintf("cannot read --file %q", path))
		content = string(data)
	} else if has_flag(args, "--stdin") {
		data, err := os.read_entire_file("/dev/stdin", context.temp_allocator)
		if err != nil do return run_error("cannot read stdin")
		content = string(data)
	} else {
		content = option_value(args, "--content", "")
	}
	return artifact_write_version(endpoint, token, id, base, content, summary, content_type, mime, ext, keyring)
}

// artifact_rollback_run: `artifact rollback <id> --to-version N --base-version M --summary S`.
artifact_rollback_run :: proc(endpoint, token: string, tokens, args: []string) -> Artifact_Run_Result {
	context.allocator = context.temp_allocator
	raw_id := artifact_id_from_args(tokens, args)
	if raw_id == "" do return run_error("usage: ham-ctl artifact rollback <id> --to-version N --base-version M --summary '...'", 2)
	id, _, ref_err := artifact_ref_parse(raw_id)
	if ref_err != "" do return run_error(ref_err, 2)
	target, target_err := base_version_flag(args, "--to-version")
	if target_err != "" do return run_error(target_err, 2)
	base, base_err := base_version_flag(args)
	if base_err != "" do return run_error(base_err, 2)
	summary, sum_err := summary_flag(args)
	if sum_err != "" do return run_error(sum_err, 2)
	keyring, key_ok := ctl_read_vault_keyring(args, context.temp_allocator)
	if !key_ok do return run_error("vault keyring unavailable; refusing to send plaintext (approve or unseal the bridge and retry)")
	sealed, ok := ctl_vault_seal(summary, keyring, context.temp_allocator)
	if !ok do return run_error("vault encryption failed; refusing to send plaintext")
	params := json_object(json_kv("artifact_id", id), json_kv_raw("target_version", fmt.tprintf("%d", target)), json_kv_raw("base_version", fmt.tprintf("%d", base)), json_kv("change_summary", sealed))
	response, call_ok := artifact_call(endpoint, token, "agent.artifact.rollback", params)
	if !call_ok do return artifact_hub_failure(response, id, base)
	return artifact_version_success(response, id, base, -1)
}

// artifact_versions_run: `artifact versions <id> [--limit N] [--before N]`,
// change summaries decrypted locally.
artifact_versions_run :: proc(endpoint, token: string, tokens, args: []string) -> Artifact_Run_Result {
	context.allocator = context.temp_allocator
	raw_id := artifact_id_from_args(tokens, args)
	if raw_id == "" do return run_error("usage: ham-ctl artifact versions <id> [--limit N] [--before N]", 2)
	id, _, ref_err := artifact_ref_parse(raw_id)
	if ref_err != "" do return run_error(ref_err, 2)
	fields := make([dynamic]string, context.temp_allocator)
	append(&fields, json_kv("artifact_id", id))
	if l := option_value(args, "--limit", ""); l != "" {
		n, ok := artifact_version_arg(l)
		if !ok do return run_error("--limit must be a positive integer", 2)
		append(&fields, json_kv_raw("limit", fmt.tprintf("%d", n)))
	}
	if b := option_value(args, "--before", ""); b != "" {
		n, ok := artifact_version_arg(b)
		if !ok do return run_error("--before must be a version number", 2)
		append(&fields, json_kv_raw("before", fmt.tprintf("%d", n)))
	}
	response, ok := artifact_call(endpoint, token, "agent.artifact.versions", json_object_from_slice(fields[:]))
	if !ok do return artifact_hub_failure(response, id, 0)
	keyring, key_ok := ctl_read_vault_keyring(args, context.temp_allocator)
	return Artifact_Run_Result{out = ctl_decrypt_json_string(response, keyring, key_ok, context.temp_allocator), code = 0}
}

@(private = "file")
artifact_ref_from_args :: proc(tokens, args: []string) -> (id: string, version: int, res: Artifact_Run_Result) {
	raw_id := artifact_id_from_args(tokens, args)
	if raw_id == "" do return "", 0, run_error("an artifact id is required (art_… or artifact://art_…@vN)", 2)
	err: string
	id, version, err = artifact_ref_with_version(raw_id, option_value(args, "--version", ""))
	if err != "" do return "", 0, run_error(err, 2)
	return id, version, {}
}

// artifact_outline_run: `artifact outline <id> [--version N]`.
artifact_outline_run :: proc(endpoint, token: string, tokens, args: []string) -> Artifact_Run_Result {
	context.allocator = context.temp_allocator
	id, version, ref_res := artifact_ref_from_args(tokens, args)
	if ref_res.code != 0 do return ref_res
	keyring, key_ok := ctl_read_vault_keyring(args, context.temp_allocator)
	f, fetch_res := artifact_fetch(endpoint, token, id, version, keyring, key_ok)
	if fetch_res.code != 0 do return fetch_res
	header := fmt.tprintf("%s@v%d", id, f.version_no)
	if f.current_version > 0 && f.current_version != f.version_no do header = fmt.tprintf("%s (current v%d)", header, f.current_version)
	out, err := artifact_outline(header, artifact_format(f.kind, f.content_type, f.content), f.content)
	if err != "" do return run_error(err)
	return Artifact_Run_Result{out = strings.trim_right(out, "\n"), code = 0}
}

// artifact_read_scoped: reports whether `content|read` needs the version-aware,
// scoped path (else the plain head read is kept as it was).
artifact_read_scoped :: proc(tokens, args: []string) -> bool {
	if strings.contains(pos(tokens, 1), "@") || strings.has_prefix(pos(tokens, 1), "artifact://") do return true
	for f in ([]string{"--version", "--lines", "--section", "--file"}) do if has_flag(args, f) do return true
	return false
}

// artifact_read_run: `artifact read|content <id> [--version N] [--lines A-B]
// [--section <heading>] [--file <member>]`: prints only the requested slice.
artifact_read_run :: proc(endpoint, token: string, tokens, args: []string) -> Artifact_Run_Result {
	context.allocator = context.temp_allocator
	id, version, ref_res := artifact_ref_from_args(tokens, args)
	if ref_res.code != 0 do return ref_res
	keyring, key_ok := ctl_read_vault_keyring(args, context.temp_allocator)
	f, fetch_res := artifact_fetch(endpoint, token, id, version, keyring, key_ok)
	if fetch_res.code != 0 do return fetch_res
	scope := Artifact_Read_Scope{lines = option_value(args, "--lines", ""), section = option_value(args, "--section", ""), member = option_value(args, "--file", "")}
	slice_text, err := artifact_read_slice(artifact_format(f.kind, f.content_type, f.content), f.content, scope)
	if err != "" do return run_error(err)
	return Artifact_Run_Result{out = slice_text, code = 0}
}

// artifact_patch_run: `artifact patch <id> --base-version N --summary S
// (--ops-file <json> | --replace … | --lines … | --section … | --element-id …)
// [--with <text> | --with-file <path>] [--file <member>] [--dry-run]`.
artifact_patch_run :: proc(endpoint, token: string, tokens, args: []string) -> Artifact_Run_Result {
	context.allocator = context.temp_allocator
	raw_id := artifact_id_from_args(tokens, args)
	if raw_id == "" do return run_error("usage: ham-ctl artifact patch <id> --base-version N --summary '...' (--ops-file <json> | --replace <old> --with <new> | ...)", 2)
	id, pinned, ref_err := artifact_ref_parse(raw_id)
	if ref_err != "" do return run_error(ref_err, 2)
	base, base_err := base_version_flag(args)
	if base_err != "" do return run_error(base_err, 2)
	if pinned != 0 && pinned != base do return run_error(fmt.tprintf("%q pins v%d but --base-version is %d", raw_id, pinned, base), 2)
	dry_run := has_flag(args, "--dry-run")
	summary, sum_err := summary_flag(args)
	if sum_err != "" && !dry_run do return run_error(sum_err, 2)

	ops: []Artifact_Patch_Op
	if ops_file := option_value(args, "--ops-file", ""); ops_file != "" {
		for f in ([]string{"--replace", "--lines", "--section", "--element-id"}) do if has_flag(args, f) do return run_error(fmt.tprintf("use --ops-file or %s, not both", f), 2)
		data, read_err := os.read_entire_file(ops_file, context.temp_allocator)
		if read_err != nil do return run_error(fmt.tprintf("cannot read --ops-file %q", ops_file))
		parsed, parse_err := artifact_patch_ops_parse(string(data))
		if parse_err != "" do return run_error(parse_err, 2)
		ops = parsed
	} else {
		parsed, flag_err := artifact_patch_ops_from_flags(args)
		if flag_err != "" do return run_error(flag_err, 2)
		ops = parsed
	}

	keyring, key_ok := ctl_read_vault_keyring(args, context.temp_allocator)
	if !key_ok do return run_error("vault keyring unavailable: patches decrypt and re-seal locally (see `ham-ctl vault status`)")
	f, fetch_res := artifact_fetch(endpoint, token, id, base, keyring, key_ok)
	if fetch_res.code != 0 do return fetch_res
	if f.current_version > 0 && f.current_version != base {
		// Fail early with the same answer the Hub would give on upload.
		return artifact_hub_failure(json_object(json_kv_raw("ok", "false"), json_kv("error", "version_conflict"), json_kv_raw("current_version", fmt.tprintf("%d", f.current_version))), id, base)
	}
	format := artifact_format(f.kind, f.content_type, f.content)
	next, apply_err := artifact_patch_apply(format, f.content, ops)
	if apply_err != "" do return run_error(fmt.tprintf("patch aborted, nothing was uploaded: %s", apply_err), 1, json_kv("artifact_id", id), json_kv_raw("base_version", fmt.tprintf("%d", base)))
	if next == f.content do return run_error("patch changes nothing; no version was created", 1, json_kv("artifact_id", id))
	if size_err := ctl_artifact_content_size_error(len(next)); size_err != "" do return run_error(size_err)
	if dry_run {
		return Artifact_Run_Result{out = json_object(json_kv_raw("ok", "true"), json_kv_raw("dry_run", "true"), json_kv("artifact_id", id), json_kv_raw("base_version", fmt.tprintf("%d", base)), json_kv_raw("ops", fmt.tprintf("%d", len(ops))), json_kv_raw("size_bytes_before", fmt.tprintf("%d", len(f.content))), json_kv_raw("size_bytes", fmt.tprintf("%d", len(next)))), code = 0}
	}
	return artifact_write_version(endpoint, token, id, base, next, summary, f.content_type, f.mime, f.ext, keyring)
}

// artifact_run_exit prints a run result and exits with its code (non-zero on
// any failure, REQ-JSONX-3).
artifact_run_exit :: proc(r: Artifact_Run_Result, raw := false) {
	if raw && r.code == 0 {
		fmt.print(r.out) // a slice is printed verbatim, like `artifact content`
	} else if r.out != "" {
		fmt.println(r.out)
	}
	if r.code != 0 do os.exit(r.code)
}
