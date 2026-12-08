package main

import "core:encoding/base64"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:time"
import contracts "odin_test:contracts"

// `ham-ctl browser ...`: agent commands for shared-browser sessions, served
// by the local Bridge as agent.browser.* (src/bridge/browser_agent.odin).
// Reads always work; commands that act on the page are refused while a person
// holds control of the tab, with exit code 3.

CTL_BROWSER_EXIT_HUMAN_CONTROL :: 3
// Mirrors BROWSER_RECORD_MAX_SECONDS on the Bridge, which checks it again.
CTL_BROWSER_RECORD_MAX_SECONDS :: 600

ctl_browser_usage :: proc() {
	fmt.println("ham-ctl browser tabs [--json]                                  sessions you may use: yours and your owner's Browser tabs")
	fmt.println("ham-ctl browser open <url>                                     open a tab; prints its session id and a Browser-tab link")
	fmt.println("ham-ctl browser navigate <id> <url>                            load a URL and wait for the page")
	fmt.println("ham-ctl browser back|forward|reload <id>")
	fmt.println("ham-ctl browser close <id>                                     close the tab (a shared tab of yours is only unshared)")
	fmt.println("ham-ctl browser snapshot <id> [--format text|json]             accessibility tree with element refs (e123)")
	fmt.println("ham-ctl browser screenshot <id> [--full-page] [--out f.png] [--artifact [--name n]]")
	fmt.println("ham-ctl browser click|hover <id> (--ref e123 | --x <px> --y <px>)")
	fmt.println("ham-ctl browser type <id> --text <t> [--ref e123 | --x --y] [--clear] [--submit]")
	fmt.println("ham-ctl browser press <id> <key>                               Enter, Tab, Escape, ArrowDown, a, Control+a ...")
	fmt.println("ham-ctl browser scroll <id> --dy <px> [--dx <px>] [--ref e123 | --x --y]")
	fmt.println("ham-ctl browser record start <id> [--max-seconds N]               record the tab (default 120 s, at most 600)")
	fmt.println("ham-ctl browser record stop <id> [--out f.mp4] [--artifact [--name n]]  stop and save the MP4")
	fmt.println("<id> is a session id or a Browser tab link (https://.../#/streams/<id>, as Copy link gives it).")
	fmt.println("Coordinates are CSS pixels in the tab's viewport. Input and navigation exit 3 while a person has control: wait, then retry.")
}

// The params of every agent.browser.* call (Browser_Agent_Params on the Bridge).
Ctl_Browser_Params :: struct {
	session_id, url, format, ref, text, key: string,
	xy: bool,
	x, y, dx, dy: f64,
	full_page, submit, clear: bool,
	max_seconds: int,
}

Ctl_Browser_Request :: struct {
	verb: string,
	params: Ctl_Browser_Params,
	json_out, artifact: bool,
	out, name: string,
}

@(private = "file")
CTL_BROWSER_VALUE_FLAGS :: [?]string{"--ref", "--text", "--x", "--y", "--dx", "--dy", "--format", "--out", "--name", "--max-seconds",
	"--bridge-endpoint", "--agent-token", "--task", "--chain", "--description"}
@(private = "file")
CTL_BROWSER_BOOL_FLAGS :: [?]string{"--json", "--full-page", "--artifact", "--submit", "--clear", "--agent-mode"}

CTL_BROWSER_LINK_MARKER :: "#/streams/"

// The session id in a command's <id> argument: the bare id, or a Browser tab
// link as the Copy link button and `ham-ctl browser open` give it
// (<any origin>/#/streams/<id>, or just #/streams/<id>). ok is false unless
// the id is 32 lowercase hex characters.
ctl_browser_session_arg :: proc(arg: string) -> (id: string, ok: bool) {
	id = strings.trim_space(arg)
	if at := strings.index(id, CTL_BROWSER_LINK_MARKER); at >= 0 {
		id = id[at + len(CTL_BROWSER_LINK_MARKER):]
		// A link may carry a trailing slash or a query after the id.
		if end := strings.index_any(id, "/?&#"); end >= 0 do id = id[:end]
	}
	if !contracts.browser_session_id_valid(id) do return "", false
	return id, true
}

// Parses argv (the whole command line). err is a usage problem.
ctl_browser_parse :: proc(argv: []string) -> (req: Ctl_Browser_Request, err: string) {
	start := -1
	for arg, i in argv {
		if arg == "browser" { start = i + 1; break }
	}
	if start < 0 do return {}, "missing browser command"
	positional := make([dynamic]string, context.temp_allocator)
	values := make(map[string]string, context.temp_allocator)
	flags := make(map[string]bool, context.temp_allocator)
	outer: for i := start; i < len(argv); i += 1 {
		arg := argv[i]
		if !strings.has_prefix(arg, "--") {
			append(&positional, arg)
			continue
		}
		for f in CTL_BROWSER_VALUE_FLAGS {
			if arg != f do continue
			if i + 1 >= len(argv) do return {}, fmt.tprintf("%s needs a value", arg)
			values[arg] = argv[i + 1]
			i += 1
			continue outer
		}
		for f in CTL_BROWSER_BOOL_FLAGS {
			if arg == f { flags[arg] = true; continue outer }
		}
		return {}, fmt.tprintf("unknown flag %s", arg)
	}
	if len(positional) == 0 do return {}, "missing browser command"
	req.verb = positional[0]
	args := positional[1:]
	p := &req.params
	req.json_out, req.artifact = flags["--json"], flags["--artifact"]
	req.out, req.name = values["--out"], values["--name"]
	want :: proc(args: []string, n: int, shape: string) -> string {
		return "" if len(args) == n else fmt.tprintf("usage: ham-ctl browser %s", shape)
	}
	switch req.verb {
	case "tabs":
		err = want(args, 0, "tabs [--json]")
	case "open":
		err = want(args, 1, "open <url>")
		if err == "" do p.url = args[0]
	case "navigate":
		err = want(args, 2, "navigate <id> <url>")
		if err == "" do p.url = args[1]
	case "back", "forward", "reload", "close", "snapshot", "screenshot", "click", "hover", "type", "scroll":
		err = want(args, 1, fmt.tprintf("%s <id> ...", req.verb))
	case "press":
		err = want(args, 2, "press <id> <key>")
		if err == "" do p.key = args[1]
	case "record":
		// `record start|stop <id>` is agent.browser.record_start|record_stop.
		err = want(args, 2, "record start|stop <id>")
		if err == "" && args[0] != "start" && args[0] != "stop" do err = "usage: ham-ctl browser record start|stop <id>"
		if err == "" {
			req.verb = strings.concatenate({"record_", args[0]}, context.temp_allocator)
			args = args[1:]
		}
	case:
		return {}, fmt.tprintf("unknown browser command %q", req.verb)
	}
	if err != "" do return {}, err
	if req.verb != "tabs" && req.verb != "open" {
		id, id_ok := ctl_browser_session_arg(args[0])
		if !id_ok do return {}, "give a session id (32 lowercase hex characters) or a Browser tab link ending in #/streams/<id> (see `ham-ctl browser tabs`)"
		p.session_id = id
	}
	p.ref, p.text, p.format = values["--ref"], values["--text"], values["--format"]
	p.full_page, p.submit, p.clear = flags["--full-page"], flags["--submit"], flags["--clear"]
	number :: proc(values: map[string]string, flag: string) -> (f64, bool, string) {
		raw, has := values[flag]
		if !has do return 0, false, ""
		v, ok := strconv.parse_f64(raw)
		if !ok do return 0, false, fmt.tprintf("%s takes a number", flag)
		return v, true, ""
	}
	has_x, has_y, has_dx, has_dy: bool
	if p.x, has_x, err = number(values, "--x"); err != "" do return {}, err
	if p.y, has_y, err = number(values, "--y"); err != "" do return {}, err
	if p.dx, has_dx, err = number(values, "--dx"); err != "" do return {}, err
	if p.dy, has_dy, err = number(values, "--dy"); err != "" do return {}, err
	if has_x != has_y do return {}, "give both --x and --y"
	p.xy = has_x
	if p.xy && p.ref != "" do return {}, "give either --ref or --x/--y"
	pointing := p.xy || p.ref != ""
	switch req.verb {
	case "click", "hover":
		if !pointing do return {}, fmt.tprintf("usage: ham-ctl browser %s <id> (--ref e123 | --x <px> --y <px>)", req.verb)
	case "type":
		if _, has := values["--text"]; !has && !p.submit && !p.clear do return {}, "usage: ham-ctl browser type <id> --text <t> [--ref e123 | --x --y] [--clear] [--submit]"
	case "scroll":
		if !has_dx && !has_dy do return {}, "usage: ham-ctl browser scroll <id> --dy <px> [--dx <px>] [--ref e123 | --x --y]"
	case "snapshot":
		if p.format != "" && p.format != "text" && p.format != "json" do return {}, "--format is text or json"
	}
	// Flags that do nothing for a command are mistakes worth reporting.
	if (pointing || values["--text"] != "") && req.verb != "click" && req.verb != "hover" && req.verb != "type" && req.verb != "scroll" {
		return {}, fmt.tprintf("%s takes no --ref, --x/--y or --text", req.verb)
	}
	if p.full_page && req.verb != "screenshot" do return {}, "--full-page is for screenshot"
	if (req.artifact || req.out != "") && req.verb != "screenshot" && req.verb != "record_stop" do return {}, "--out and --artifact are for screenshot and record stop"
	if raw, has := values["--max-seconds"]; has {
		if req.verb != "record_start" do return {}, "--max-seconds is for record start"
		seconds, ok := strconv.parse_int(raw, 10)
		if !ok || seconds < 1 || seconds > CTL_BROWSER_RECORD_MAX_SECONDS do return {}, fmt.tprintf("--max-seconds is 1 to %d", CTL_BROWSER_RECORD_MAX_SECONDS)
		p.max_seconds = seconds
	}
	if _, has := values["--format"]; has && req.verb != "snapshot" do return {}, "--format is for snapshot"
	return req, ""
}

ctl_browser :: proc(endpoint, token: string, argv: []string) {
	result := ctl_browser_exec(endpoint, token, argv)
	fmt.print(result.stdout)
	fmt.eprint(result.stderr)
	if result.exit_code == 2 do ctl_browser_usage()
	if result.exit_code != 0 do os.exit(result.exit_code)
	if result.upload_path == "" do return
	// --artifact: upload the written PNG through the ordinary artifact path.
	artifact_args := make([dynamic]string, context.temp_allocator)
	append(&artifact_args, "--name", result.upload_name, "--kind", result.upload_kind, "--file", result.upload_path, "--content-type", result.upload_type)
	for flag in ([?]string{"--task", "--chain", "--description"}) {
		if v := option_value(argv, flag, ""); v != "" do append(&artifact_args, flag, v)
	}
	ctl_agent_call_exit(endpoint, token, "agent.artifact.create", ctl_agentmode_artifact_create_params(artifact_args[:]))
}

Ctl_Browser_Result :: struct {
	stdout, stderr: string,
	exit_code: int,
	upload_path, upload_name: string, // A screenshot or recording to upload with --artifact.
	upload_kind, upload_type: string, // Its artifact kind and content type.
}

// Runs one browser command against the local Bridge without printing or
// exiting: exit_code is 0, 1 (failed), 2 (usage) or 3 (a person has control).
ctl_browser_exec :: proc(endpoint, token: string, argv: []string) -> (result: Ctl_Browser_Result) {
	req, usage := ctl_browser_parse(argv)
	if usage != "" {
		result.stderr, result.exit_code = fmt.tprintf("ham-ctl browser: %s\n", usage), 2
		return
	}
	params, marshal_err := json.marshal(req.params, allocator = context.temp_allocator)
	if marshal_err != nil {
		result.stderr, result.exit_code = "ham-ctl browser: could not encode the request\n", 1
		return
	}
	raw, ok := ctl_agent_local_call(endpoint, token, strings.concatenate({"agent.browser.", req.verb}, context.temp_allocator), string(params))
	if !ok {
		result.stderr, result.exit_code = "ham-ctl browser: local Bridge is not reachable\n", 1
		return
	}
	reply: struct {ok: bool, error: struct {code, message: string}}
	if json.unmarshal_string(raw, &reply, allocator = context.temp_allocator) != nil {
		result.stderr, result.exit_code = strings.concatenate({raw, "\n"}, context.temp_allocator), 1
		return
	}
	if !reply.ok {
		if req.json_out do result.stdout = strings.concatenate({raw, "\n"}, context.temp_allocator)
		message := reply.error.message if reply.error.message != "" else "the Bridge refused the command"
		result.stderr = fmt.tprintf("ham-ctl browser %s: %s (%s)\n", ctl_browser_verb_label(req.verb), message, reply.error.code)
		if reply.error.code == "not_found" && req.params.session_id != "" {
			// A well-formed id this Bridge does not know: links work across
			// bridges, sessions do not.
			result.stderr = fmt.tprintf("%sham-ctl browser: tab %s is not on this bridge: it may be open on another bridge (machine), or it was closed\n",
				result.stderr, req.params.session_id)
		}
		result.exit_code = CTL_BROWSER_EXIT_HUMAN_CONTROL if reply.error.code == "human_control" else 1
		return
	}
	data := ctl_browser_data(raw)
	switch {
	case req.verb == "screenshot": return ctl_browser_screenshot(req, data)
	case req.verb == "record_stop": return ctl_browser_recording(req, data)
	case req.json_out: result.stdout = strings.concatenate({data, "\n"}, context.temp_allocator)
	case: result.stdout = ctl_browser_text(req, data)
	}
	return
}

// The raw JSON of the reply's data member.
ctl_browser_data :: proc(raw: string) -> string {
	value, err := json.parse_string(raw, allocator = context.temp_allocator)
	if err != nil do return "{}"
	object, _ := value.(json.Object)
	encoded, marshal_err := json.marshal(object["data"], allocator = context.temp_allocator)
	if marshal_err != nil do return "{}"
	return string(encoded)
}

// Human-readable output for every command but screenshot.
ctl_browser_text :: proc(req: Ctl_Browser_Request, data: string) -> string {
	b := strings.builder_make(context.temp_allocator)
	switch req.verb {
	case "tabs":
		tabs: struct {tabs: []struct {id, url, title, controller, backing, opened_by: string, loading: bool}}
		_ = json.unmarshal_string(data, &tabs, allocator = context.temp_allocator)
		if len(tabs.tabs) == 0 {
			strings.write_string(&b, "no browser tabs; open one with `ham-ctl browser open <url>`\n")
		}
		for tab in tabs.tabs {
			title := tab.title if tab.title != "" else "(untitled)"
			fmt.sbprintf(&b, "%s  control=%s  opened_by=%s  backing=%s  %s  %s\n", tab.id, tab.controller, tab.opened_by, tab.backing, title, tab.url)
		}
	case "open":
		opened: struct {session_id, link: string}
		_ = json.unmarshal_string(data, &opened, allocator = context.temp_allocator)
		fmt.sbprintf(&b, "%s\n", opened.session_id)
		if opened.link != "" do fmt.sbprintf(&b, "%s\n", opened.link)
	case "navigate", "back", "forward", "reload":
		page: struct {url, title: string, loading: bool}
		_ = json.unmarshal_string(data, &page, allocator = context.temp_allocator)
		fmt.sbprintf(&b, "%s  %s%s\n", page.url, page.title, "  (still loading)" if page.loading else "")
	case "snapshot":
		if req.params.format == "json" {
			fmt.sbprintf(&b, "%s\n", data)
			break
		}
		snap: struct {url, title, text: string, count: int, truncated: bool}
		_ = json.unmarshal_string(data, &snap, allocator = context.temp_allocator)
		fmt.sbprintf(&b, "url: %s\ntitle: %s\n%s", snap.url, snap.title, snap.text)
		if snap.truncated do fmt.sbprintf(&b, "(truncated after %d nodes)\n", snap.count)
	case "close":
		strings.write_string(&b, "closed\n")
	case "record_start":
		started: struct {max_seconds: int}
		_ = json.unmarshal_string(data, &started, allocator = context.temp_allocator)
		fmt.sbprintf(&b, "recording; it stops capturing after %d s. Save it with `ham-ctl browser record stop %s`\n", started.max_seconds, req.params.session_id)
	case:
		done: struct {done: string, x, y: f64}
		_ = json.unmarshal_string(data, &done, allocator = context.temp_allocator)
		if strings.contains(data, `"x":`) {
			fmt.sbprintf(&b, "%s at %.1f,%.1f\n", req.verb, done.x, done.y)
		} else {
			fmt.sbprintf(&b, "%s\n", req.verb)
		}
	}
	return strings.to_string(b)
}

// "record_stop" is typed as `record stop`.
ctl_browser_verb_label :: proc(verb: string) -> string {
	if strings.has_prefix(verb, "record_") do return strings.concatenate({"record ", verb[len("record_"):]}, context.temp_allocator)
	return verb
}

// Where a screenshot or recording goes without --out: the temp directory,
// never the agent's working tree.
ctl_browser_default_path :: proc(session_id, extension: string) -> string {
	dir := os.get_env("TMPDIR", context.temp_allocator)
	if dir == "" do dir = "/tmp"
	stamp := time.now()._nsec / 1_000_000
	return fmt.tprintf("%s/ham-browser-%s-%d.%s", strings.trim_right(dir, "/"), session_id[:8], stamp, extension)
}

ctl_browser_screenshot :: proc(req: Ctl_Browser_Request, data: string) -> (result: Ctl_Browser_Result) {
	shot: struct {url, title, data: string, width, height: int}
	if json.unmarshal_string(data, &shot, allocator = context.temp_allocator) != nil || shot.data == "" {
		result.stderr, result.exit_code = "ham-ctl browser screenshot: the Bridge returned no image\n", 1
		return
	}
	png, decode_err := base64.decode(shot.data, allocator = context.temp_allocator)
	if decode_err != nil {
		result.stderr, result.exit_code = "ham-ctl browser screenshot: the image is not valid base64\n", 1
		return
	}
	path := req.out if req.out != "" else ctl_browser_default_path(req.params.session_id, "png")
	if write_err := os.write_entire_file(path, png); write_err != nil {
		result.stderr, result.exit_code = fmt.tprintf("ham-ctl browser screenshot: cannot write %s: %v\n", path, write_err), 1
		return
	}
	if req.json_out {
		encoded, _ := json.marshal(struct {path, url, title: string, width, height, bytes: int}{path, shot.url, shot.title, shot.width, shot.height, len(png)}, allocator = context.temp_allocator)
		result.stdout = strings.concatenate({string(encoded), "\n"}, context.temp_allocator)
	} else {
		result.stdout = fmt.tprintf("%s  (%dx%d, %d bytes)\n", path, shot.width, shot.height, len(png))
	}
	if req.artifact {
		result.upload_path = path
		result.upload_kind, result.upload_type = "image", "image/png"
		result.upload_name = req.name
		if result.upload_name == "" {
			result.upload_name = strings.concatenate({"Screenshot: ", shot.title}, context.temp_allocator) if shot.title != "" else "Browser screenshot"
		}
	}
	return
}

// `record stop`: writes the MP4 and, with --artifact, uploads it as a video
// artifact unless it is over the artifact limit, in which case the file stays
// where it was written and the command says so (exit 1).
ctl_browser_recording :: proc(req: Ctl_Browser_Request, data: string) -> (result: Ctl_Browser_Result) {
	// data: the base64 MP4; or, for a video too large for the reply, path:
	// where the Bridge (on this machine) kept it.
	video: struct {data, path, stopped_early, url, title: string, bytes, frames, width, height: int, duration_ms: i64}
	if json.unmarshal_string(data, &video, allocator = context.temp_allocator) != nil || (video.data == "" && video.path == "") {
		result.stderr, result.exit_code = "ham-ctl browser record stop: the Bridge returned no video\n", 1
		return
	}
	mp4: []byte
	path := req.out if req.out != "" else ctl_browser_default_path(req.params.session_id, "mp4")
	if video.data != "" {
		decode_err: base64.Error
		mp4, decode_err = base64.decode(video.data, allocator = context.temp_allocator)
		if decode_err != nil {
			result.stderr, result.exit_code = "ham-ctl browser record stop: the video is not valid base64\n", 1
			return
		}
	} else if req.out == "" {
		path = video.path
	} else {
		read_err: os.Error
		if mp4, read_err = os.read_entire_file(video.path, context.temp_allocator); read_err != nil {
			result.stderr, result.exit_code = fmt.tprintf("ham-ctl browser record stop: cannot read the kept video %s: %v\n", video.path, read_err), 1
			return
		}
	}
	if mp4 != nil {
		if write_err := os.write_entire_file(path, mp4); write_err != nil {
			result.stderr, result.exit_code = fmt.tprintf("ham-ctl browser record stop: cannot write %s: %v\n", path, write_err), 1
			return
		}
		if video.data == "" do _ = os.remove(video.path)
	}
	size := len(mp4) if video.data != "" else video.bytes
	seconds := f64(video.duration_ms) / 1000
	if req.json_out {
		encoded, _ := json.marshal(struct {path, url, title, stopped_early: string, width, height, frames, bytes: int, duration_seconds: f64}{
			path, video.url, video.title, video.stopped_early, video.width, video.height, video.frames, size, seconds}, allocator = context.temp_allocator)
		result.stdout = strings.concatenate({string(encoded), "\n"}, context.temp_allocator)
	} else {
		result.stdout = fmt.tprintf("%s  (%dx%d, %.1f s, %d frames, %d bytes)\n", path, video.width, video.height, seconds, video.frames, size)
	}
	if mp4 == nil {
		// Copy it with --out to keep it: the Bridge removes kept videos when it restarts.
		result.stderr = fmt.tprintf("ham-ctl browser record stop: the video is %.1f MiB, too large to pass back, so the Bridge kept it at %s until it restarts; copy it somewhere to keep it\n", f64(size) / (1024 * 1024), path)
	}
	early := ""
	switch video.stopped_early {
	case "max_seconds": early = "ham-ctl browser record stop: the recording reached its --max-seconds limit before stop\n"
	case "disk": early = "ham-ctl browser record stop: the recording reached the Bridge's disk limit before stop\n"
	case "write_failed": early = "ham-ctl browser record stop: the Bridge could not write more frames; the video ends there\n"
	}
	result.stderr = strings.concatenate({early, result.stderr}, context.temp_allocator)
	if !req.artifact do return
	if size_err := ctl_artifact_content_size_error(size); size_err != "" {
		result.stderr = fmt.tprintf("%sham-ctl browser record stop: not uploaded: the video is %.1f MiB, over the %s artifact limit. It stays at %s; record a shorter stretch to upload it.\n",
			result.stderr, f64(size) / (1024 * 1024), contracts.ARTIFACT_MAX_CONTENT_LABEL, path)
		result.exit_code = 1
		return
	}
	result.upload_path = path
	result.upload_kind, result.upload_type = "video", "video/mp4"
	result.upload_name = req.name
	if result.upload_name == "" {
		result.upload_name = strings.concatenate({"Recording: ", video.title, ".mp4"}, context.temp_allocator) if video.title != "" else "Browser recording.mp4"
	}
	return
}
