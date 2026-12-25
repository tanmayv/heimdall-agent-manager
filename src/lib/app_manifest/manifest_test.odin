package app_manifest

import "core:fmt"
import "core:strings"
import "core:testing"

// Every test here runs under the test runner's tracking allocator, so a leak in either the
// success or the failure path is reported.

@(private = "file")
FRONTEND := `{"version":1,"name":"Recipe Box","processes":{
	"web":{"run":"npm start","build":"npm ci && npm run build","role":"web","port":"http","expose":true,"health":{"http":"/healthz"}}}}`

@(private = "file")
THREE_TIER := `{"version":1,"name":"Photo search","volumes":{"cache":{},"db":{"shared":false}},"processes":{
	"web":{"run":"npm start","role":"web","port":"http","needs":["api"],"expose":true},
	"api":{"run":"./server","role":"gpu","port":"tcp","needs":["db"],"secrets":["OPENAI_KEY","DB_PASSWORD"],
	       "volumes":{"cache":"CACHE_DIR"},"migrate":"./server migrate","restart":"on-failure"},
	"db":{"run":"./run-postgres","role":"data","port":"tcp","volumes":{"db":"DB_DIR"},"secrets":["DB_PASSWORD"],
	      "snapshot":"./dump","restart":"always"}}}`

@(private = "file")
SCRIPT := `{"version":1,"name":"Photo Resize","scripts":{"resize":{"run":"./resize","build":"make","role":"worker","timeout":600,"inputs":[
	{"name":"photos","type":"file","label":"Photos","help":"JPG or PNG.","required":true,"accept":[".jpg",".png"],"maxFiles":10,"maxSizeMb":20},
	{"name":"width","type":"number","label":"Width","required":true,"default":1200,"min":100,"max":6000,"step":10,"unit":"px"},
	{"name":"format","type":"choice","label":"Format","default":"webp","options":["webp","jpg","png"]},
	{"name":"keep_metadata","type":"toggle","label":"Keep metadata","default":true},
	{"name":"prefix","type":"text","label":"Name prefix","default":"web-","maxLength":24,"pattern":"[a-zA-Z0-9_-]*","patternHint":"Letters only."},
	{"name":"notes","type":"longtext","label":"Notes","maxLength":400},
	{"name":"sections","type":"multi-choice","label":"Sections","options":["Summary","Tasks"],"default":["Summary"]},
	{"name":"from","type":"date","label":"From","min":"2026-01-01","max":"2026-12-31","default":"2026-11-23"},
	{"name":"upload_token","type":"secret","label":"Upload token"}]}}}`

@(private = "file")
MIXED := `{"version":1,"name":"Photos","volumes":{"db":{},"uploads":{"shared":true},"reports":{}},
	"processes":{"web":{"run":"npm start","role":"web","port":"http","needs":["api"],"expose":true},
		"api":{"run":"./server","role":"gpu","port":"tcp","volumes":{"db":"DB_DIR","uploads":"UPLOADS"},"secrets":["KEY"]}},
	"scripts":{"resize":{"run":"./resize","role":"gpu","needs":["api"],"volumes":{"uploads":"DIR"},"secrets":["KEY"],"inputs":[{"name":"width","type":"number","label":"Width"}]},
		"compact":{"run":"./compact","role":"gpu","volumes":{"uploads":"UPLOADS","db":"DB_DIR"},"timeout":86400},
		"report":{"run":"./report","role":"data","needs":["web"],"volumes":{"reports":"OUT"}}}}`

@(private = "file")
Rejection :: struct {
	text, path, message: string, // message is a required fragment
}

// expect_rejected requires the exact path and part of the message.
@(private = "file")
expect_rejected :: proc(t: ^testing.T, c: Rejection, loc := #caller_location) {
	m, err, ok := parse(c.text)
	defer error_destroy(err)
	defer manifest_destroy(&m)
	if !testing.expectf(t, !ok, "accepted: %s", c.text, loc = loc) do return
	testing.expectf(t, err.path == c.path, "path %q, wanted %q (%s) for %s", err.path, c.path, err.message, c.text, loc = loc)
	testing.expectf(t, strings.contains(err.message, c.message), "message %q, wanted %q", err.message, c.message, loc = loc)
}

@(private = "file")
app :: proc(processes: string) -> string {
	return strings.concatenate({`{"version":1,"name":"N","processes":{`, processes, `}}`}, context.temp_allocator)
}

@(private = "file")
web :: proc(fields: string) -> string {
	return app(strings.concatenate({`"web":{"run":"x","role":"web"`, fields, `}`}, context.temp_allocator))
}

@(private = "file")
script :: proc(inputs: string) -> string {
	return scripts(strings.concatenate({`"a":{"run":"x","role":"w","inputs":[`, inputs, `]}`}, context.temp_allocator))
}

@(private = "file")
scripts :: proc(entries: string) -> string {
	return strings.concatenate({`{"version":1,"name":"N","scripts":{`, entries, `}}`}, context.temp_allocator)
}

// mixed is a package whose process web uses the unshared volume db and the shared volume files.
@(private = "file")
mixed :: proc(entries: string) -> string {
	return strings.concatenate({`{"version":1,"name":"N","volumes":{"db":{},"files":{"shared":true},"own":{}},"processes":{"web":{"run":"x","role":"w","volumes":{"db":"DB","files":"FILES"}}},"scripts":{`, entries, `}}`}, context.temp_allocator)
}

@(private = "file")
field :: proc(type, rest: string) -> string {
	return script(strings.concatenate({`{"name":"f","label":"F","type":"`, type, `"`, rest, `}`}, context.temp_allocator))
}

@(test)
test_frontend_only :: proc(t: ^testing.T) {
	m, err, ok := parse(FRONTEND)
	defer manifest_destroy(&m)
	if !testing.expectf(t, ok, "%s: %s", err.path, err.message) do return
	testing.expect_value(t, m.version, 1)
	testing.expect_value(t, m.name, "Recipe Box")
	testing.expect_value(t, len(m.scripts), 0)
	testing.expect_value(t, len(m.processes), 1)
	web := find_process(&m, "web")
	testing.expect(t, web != nil && web.expose && web.port == .HTTP)
	testing.expect_value(t, web.build, "npm ci && npm run build")
	testing.expect_value(t, web.health, "/healthz")
	testing.expect_value(t, web.restart, Restart.On_Failure)
}

@(test)
test_frontend_backend_database :: proc(t: ^testing.T) {
	m, err, ok := parse(THREE_TIER)
	defer manifest_destroy(&m)
	if !testing.expectf(t, ok, "%s: %s", err.path, err.message) do return
	testing.expect_value(t, len(m.processes), 3)
	testing.expect_value(t, m.processes[0].name, "web")
	testing.expect_value(t, m.processes[0].needs[0], "api")
	api := find_process(&m, "api")
	testing.expect_value(t, api.role, "gpu")
	testing.expect_value(t, api.port, Port.TCP)
	testing.expect_value(t, api.volumes[0], Volume{"cache", "CACHE_DIR"})
	testing.expect_value(t, api.secrets[1], "DB_PASSWORD")
	testing.expect_value(t, api.migrate, "./server migrate")
	db := find_process(&m, "db")
	testing.expect_value(t, db.snapshot, "./dump")
	testing.expect_value(t, db.restart, Restart.Always)
	testing.expect(t, find_process(&m, "none") == nil)
}

@(test)
test_script_with_every_input_type :: proc(t: ^testing.T) {
	m, err, ok := parse(SCRIPT)
	defer manifest_destroy(&m)
	if !testing.expectf(t, ok, "%s: %s", err.path, err.message) do return
	testing.expect_value(t, len(m.processes), 0)
	resize := find_script(&m, "resize")
	if !testing.expect(t, resize != nil) do return
	testing.expect(t, resize.run == "./resize" && resize.build == "make" && resize.role == "worker" && resize.timeout_seconds == 600 && resize.restart == .Never)
	inputs := resize.inputs
	seen: bit_set[Input_Type]
	for input in inputs do seen += {input.type}
	testing.expect_value(t, seen, ~bit_set[Input_Type]{})
	photos, width, format, keep, prefix := inputs[0], inputs[1], inputs[2], inputs[3], inputs[4]
	testing.expect(t, photos.required && photos.accept[1] == ".png" && photos.max_files == 10 && photos.max_size_mb == 20)
	testing.expect(t, width.default_text == "1200" && width.min == 100 && width.max == 6000 && width.step == 10 && width.unit == "px")
	testing.expect(t, format.default_text == "webp" && len(format.options) == 3)
	testing.expect(t, keep.has_default && keep.default_flag)
	testing.expect(t, prefix.max_length == 24 && prefix.pattern_hint == "Letters only.")
	testing.expect(t, inputs[6].default_list[0] == "Summary" && inputs[7].min_date == "2026-01-01")
	testing.expect(t, !inputs[8].has_default)
}

@(test)
test_manifest_owns_its_text :: proc(t: ^testing.T) {
	text := strings.clone(FRONTEND)
	m, _, ok := parse(text)
	defer manifest_destroy(&m)
	bytes := transmute([]byte)text
	for &b in bytes do b = 'x'
	delete(text)
	testing.expect(t, ok && m.name == "Recipe Box" && m.processes[0].run == "npm start")
}

@(test)
test_rejects_bad_json :: proc(t: ^testing.T) {
	cases := []Rejection{
		{"", ROOT_PATH, "ends early"},
		{"[]", ROOT_PATH, "must be a JSON object"},
		{"{", ROOT_PATH, "quoted field name"},
		{`{"version":1`, ROOT_PATH, "',' or '}'"},
		{`{"version":1,}`, ROOT_PATH, "quoted field name"},
		{`{version:1}`, ROOT_PATH, "quoted field name"},
		{`{"version" 1}`, "version", "':'"},
		{`{"version":01}`, "version", "not a valid JSON number"},
		{`{"version":+1}`, "version", "a value"},
		{`{"version":1} x`, ROOT_PATH, "text after the end"},
		{`{"version":1}{}`, ROOT_PATH, "text after the end"},
		{"{\"version\":1}\x00", ROOT_PATH, "NUL"},
		{"{\"version\":1,\"name\":\"\xff\"}", ROOT_PATH, "UTF-8"},
		{"\xef\xbb\xbf{}", ROOT_PATH, "a value"},
		{"{\"name\":\"a\nb\"}", "name", "raw control character"},
		{`{"name":"a\u0000b"}`, "name", "NUL"},
		{`{"name":"a\qb"}`, "name", "invalid escape"},
		{`{"name":"\ud800"}`, "name", "invalid \\u escape"},
		{`{"name":"\ud800A"}`, "name", "invalid \\u escape"},
		{`{"name":"\udc00"}`, "name", "invalid \\u escape"},
		{`{"name":"\u12"}`, "name", "invalid \\u escape"},
		{`{"name":"abc\"}`, "name", "not closed"},
		{`{"name":tru}`, "name", "a value"},
		{`{"a":1 "b":2}`, ROOT_PATH, "',' or '}'"},
		{`{"a":[1 2]}`, "a", "',' or ']'"},
		{`{"a":[1,]}`, "a[1]", "a value"},
		{`{"a":1,"a":2}`, "a", "declared twice"},
		{`{"a":1,"a":2}`, "a", "declared twice"},
		{`{"a":[{"b":1,"b":1}]}`, "a[0].b", "declared twice"},
		{`{"a":111111111111111111111111111111111}`, "a", "more than 32 characters"},
		{"{\"a\\nb\":1,\"a\\nb\":2}", "<invalid name>", "declared twice"},
	}
	for c in cases do expect_rejected(t, c)
}

// Every truncation is refused, and no single changed byte can crash or leak.
@(test)
test_damaged_documents :: proc(t: ^testing.T) {
	for text in ([]string{THREE_TIER, SCRIPT, MIXED}) {
		for end in 0 ..< len(text) {
			m, err, ok := parse(text[:end])
			testing.expectf(t, !ok && err.path != "" && err.message != "", "accepted the first %d bytes", end)
			manifest_destroy(&m)
			error_destroy(err)
		}
		damaged := transmute([]byte)strings.clone(text)
		defer delete(damaged)
		for i in 0 ..< len(damaged) {
			original := damaged[i]
			for replacement in ([]byte{0, '"', '\\', '{', '}', '[', ']', ',', '9', '-', 0x80, 0xff}) {
				damaged[i] = replacement
				m, err, ok := parse(string(damaged))
				testing.expect(t, ok || err.message != "")
				manifest_destroy(&m)
				error_destroy(err)
			}
			damaged[i] = original
		}
	}
}

@(test)
test_decodes_escapes :: proc(t: ^testing.T) {
	m, err, ok := parse(`{"version":1,"name":"\u00e9\ud83d\ude00\/\"\\","processes":{"web":{"run":"a\\b","role":"w"}}}`)
	defer manifest_destroy(&m)
	if !testing.expectf(t, ok, "%s: %s", err.path, err.message) do return
	testing.expect_value(t, m.name, "é😀/\"\\")
	testing.expect_value(t, m.processes[0].run, "a\\b")
}

@(test)
test_limits :: proc(t: ^testing.T) {
	repeat :: proc(part, separator: string, count: int) -> string {
		b := strings.builder_make(context.temp_allocator)
		for i in 0 ..< count {
			if i > 0 do strings.write_string(&b, separator)
			strings.write_string(&b, part)
		}
		return strings.to_string(b)
	}
	join :: proc(parts: ..string) -> string {return strings.concatenate(parts, context.temp_allocator)}

	expect_rejected(t, {join(FRONTEND, repeat(" ", "", MANIFEST_MAX_BYTES)), ROOT_PATH, "larger than"})
	expect_rejected(t, {repeat("[", "", 60000), "[0][0][0][0][0][0][0][0]", "levels deep"})
	expect_rejected(t, {join(`[`, repeat("1", ",", JSON_MAX_VALUES), `]`), "[4095]", "more than 4096 values"})

	processes := strings.builder_make(context.temp_allocator)
	for i in 0 ..= MAX_PROCESSES do fmt.sbprintf(&processes, `%s"p%d":{{"run":"x","role":"w"}}`, "," if i > 0 else "", i)
	expect_rejected(t, {app(strings.to_string(processes)), "processes", "more than 16"})

	inputs := strings.builder_make(context.temp_allocator)
	for i in 0 ..= MAX_INPUTS do fmt.sbprintf(&inputs, `%s{{"name":"i%d","label":"L","type":"toggle"}}`, "," if i > 0 else "", i)
	expect_rejected(t, {script(strings.to_string(inputs)), "scripts.a.inputs", "more than 32"})

	secrets := strings.builder_make(context.temp_allocator)
	for i in 0 ..= MAX_SECRETS do fmt.sbprintf(&secrets, `%s"S%d"`, "," if i > 0 else "", i)
	expect_rejected(t, {web(join(`,"secrets":[`, strings.to_string(secrets), `]`)), "processes.web.secrets", "more than 32"})

	volumes := strings.builder_make(context.temp_allocator)
	for i in 0 ..= MAX_VOLUMES do fmt.sbprintf(&volumes, `%s"v%d":"V%d"`, "," if i > 0 else "", i, i)
	expect_rejected(t, {web(join(`,"volumes":{`, strings.to_string(volumes), `}`)), "processes.web.volumes", "more than 8"})

	options := strings.builder_make(context.temp_allocator)
	for i in 0 ..= MAX_OPTIONS do fmt.sbprintf(&options, `%s"o%d"`, "," if i > 0 else "", i)
	expect_rejected(t, {field("choice", join(`,"options":[`, strings.to_string(options), `]`)), "scripts.a.inputs[0].options", "more than 64"})

	expect_rejected(t, {web(join(`,"build":"`, repeat("x", "", COMMAND_MAX_BYTES + 1), `"`)), "processes.web.build", "longer than"})
	expect_rejected(t, {web(join(`,"needs":[`, repeat(`"web"`, ",", MAX_NEEDS + 1), `]`)), "processes.web.needs", "more than 16"})
	expect_rejected(t, {web(join(`,"health":{"http":"/`, repeat("x", "", URL_PATH_MAX_BYTES), `"},"port":"http"`)), "processes.web.health.http", "too long"})
	// A key is never echoed at full length.
	expect_rejected(t, {join(`{"version":1,"`, repeat("k", "", 5000), `":1}`), "<invalid name>", "not a known field"})
}

@(test)
test_rejects_bad_root :: proc(t: ^testing.T) {
	ok_process :: `"processes":{"web":{"run":"x","role":"w"}}`
	cases := []Rejection{
		{`{"name":"N"}`, "version", "required"},
		{`{"version":2,"future":1}`, "version", "only supported version"},
		{`{"version":"1"}`, "version", "only supported version"},
		{`{"version":1.0}`, "version", "only supported version"},
		{`{"version":1e0}`, "version", "only supported version"},
		{`{"version":18446744073709551617}`, "version", "only supported version"},
		{`{"version":null}`, "version", "only supported version"},
		{`{"version":1,` + ok_process + `}`, "name", "required"},
		{`{"version":1,"name":" ",` + ok_process + `}`, "name", "must not be empty"},
		{`{"version":1,"name":" N",` + ok_process + `}`, "name", "spaces"},
		{`{"version":1,"name":"a\u202eb",` + ok_process + `}`, "name", "control characters"},
		{`{"version":1,"name":"a\u007fb",` + ok_process + `}`, "name", "control characters"},
		{`{"version":1,"name":7,` + ok_process + `}`, "name", "must be text"},
		{`{"version":1,"name":"N","kind":"app",` + ok_process + `}`, "kind", "not a known field"},
		{`{"version":1,"name":"N"}`, ROOT_PATH, "processes, scripts or both"},
		{`{"version":1,"name":"N","volumes":{}}`, ROOT_PATH, "processes, scripts or both"},
		{`{"version":1,"name":"N","processes":[]}`, "processes", "must be an object"},
		{`{"version":1,"name":"N","processes":{}}`, "processes", "at least one"},
		{`{"version":1,"name":"N","inputs":[],` + ok_process + `}`, "inputs", "not a known field"},
		{`{"version":1,"name":"N","scripts":{},` + ok_process + `}`, "scripts", "at least one"},
		{`{"version":1,"name":"N","processes":{},"scripts":{"a":{"run":"x","role":"w"}}}`, "processes", "at least one"},
		{`{"version":1,"name":"N","color":"red",` + ok_process + `}`, "color", "not a known field"},
		{`{"version":1,"name":"N","share":{},` + ok_process + `}`, "share", "sharing is not declared"},
		{`{"version":1,"name":"N","sharing":"public",` + ok_process + `}`, "sharing", "sharing is not declared"},
		{`{"version":1,"name":"N","machines":[],` + ok_process + `}`, "machines", "roles, never machines"},
	}
	for c in cases do expect_rejected(t, c)
}

@(test)
test_rejects_bad_processes :: proc(t: ^testing.T) {
	cases := []Rejection{
		{app(`"Web":{"run":"x","role":"w"}`), "processes.Web", "invalid name"},
		{app(`"a_b":{"run":"x","role":"w"}`), "processes.a_b", "invalid name"},
		{app(`"-a":{"run":"x","role":"w"}`), "processes.-a", "invalid name"},
		{app(`"../a":{"run":"x","role":"w"}`), "processes.<invalid name>", "invalid name"},
		{app(`"":{"run":"x","role":"w"}`), "processes.<invalid name>", "invalid name"},
		{app(`"web":7`), "processes.web", "must be an object"},
		{app(`"web":{"role":"w"}`), "processes.web.run", "required"},
		{app(`"web":{"run":"x"}`), "processes.web.role", "required"},
		{app(`"web":{"run":"","role":"w"}`), "processes.web.run", "must not be empty"},
		{app(`"web":{"run":"a\nb","role":"w"}`), "processes.web.run", "control characters"},
		{app(`"web":{"run":"x","role":"brg_18e075210b32fc69"}`), "processes.web.role", "not a valid role"},
		{app(`"web":{"run":"x","role":"riverwood.local"}`), "processes.web.role", "not a valid role"},
		{web(`,"machine":"riverwood"`), "processes.web.machine", "roles, never machines"},
		{web(`,"host":"riverwood"`), "processes.web.host", "roles, never machines"},
		{web(`,"bridge":"b"`), "processes.web.bridge", "roles, never machines"},
		{web(`,"public":true`), "processes.web.public", "sharing is not declared"},
		{web(`,"cwd":"x"`), "processes.web.cwd", "not a known field"},
		{web(`,"port":8080`), "processes.web.port", "must be text"},
		{web(`,"port":"udp"`), "processes.web.port", "must be \"http\" or \"tcp\""},
		{web(`,"expose":"yes"`), "processes.web.expose", "true or false"},
		{web(`,"expose":true`), "processes.web.expose", "needs port"},
		{web(`,"expose":true,"port":"tcp"`), "processes.web.expose", "needs port"},
		{web(`,"restart":"sometimes"`), "processes.web.restart", "must be \"never\""},
		{web(`,"health":"/x","port":"http"`), "processes.web.health", "must be an object"},
		{web(`,"health":{},"port":"http"`), "processes.web.health.http", "required"},
		{web(`,"health":{"tcp":true},"port":"http"`), "processes.web.health.tcp", "not a known field"},
		{web(`,"health":{"http":"/x"}`), "processes.web.health", "needs port"},
		{web(`,"health":{"http":"x"},"port":"http"`), "processes.web.health.http", "starts with '/'"},
		{web(`,"health":{"http":"//evil"},"port":"http"`), "processes.web.health.http", "single '/'"},
		{web(`,"health":{"http":"/a/../b"},"port":"http"`), "processes.web.health.http", "'..'"},
		{web(`,"health":{"http":"/%2e%2e"},"port":"http"`), "processes.web.health.http", "may only use"},
		{web(`,"health":{"http":"/a\r\nb"},"port":"http"`), "processes.web.health.http", "control characters"},
		{web(`,"health":{"http":"http://x"},"port":"http"`), "processes.web.health.http", "starts with '/'"},
		{web(`,"needs":"api"`), "processes.web.needs", "must be a list"},
		{web(`,"needs":[7]`), "processes.web.needs[0]", "name of a process"},
		{web(`,"needs":["api"]`), "processes.web.needs[0]", "is not a process"},
		{web(`,"needs":["web"]`), "processes.web.needs", "web -> web"},
		{app(`"a":{"run":"x","role":"w","needs":["b","b"]},"b":{"run":"x","role":"w"}`), "processes.a.needs[1]", "listed twice"},
		{app(`"top":{"run":"x","role":"w","needs":["a"]},"a":{"run":"x","role":"w","needs":["ok","b"]},"b":{"run":"x","role":"w","needs":["c"]},"c":{"run":"x","role":"w","needs":["a"]},"ok":{"run":"x","role":"w"}`), "processes.a.needs", "a -> b -> c -> a"},
	}
	for c in cases do expect_rejected(t, c)
	m, err, ok := parse(app(`"a":{"run":"x","role":"w","needs":["b","c"]},"b":{"run":"x","role":"w","needs":["d"]},"c":{"run":"x","role":"w","needs":["d"]},"d":{"run":"x","role":"w"}`))
	defer manifest_destroy(&m)
	testing.expectf(t, ok, "a diamond is not a cycle: %s %s", err.path, err.message)
}

@(test)
test_rejects_bad_volumes_and_secrets :: proc(t: ^testing.T) {
	cases := []Rejection{
		{web(`,"volumes":["db"]`), "processes.web.volumes", "must be an object"},
		{web(`,"volumes":{"/data":"D"}`), "processes.web.volumes.<invalid name>", "absolute path"},
		{web(`,"volumes":{"C:x":"D"}`), "processes.web.volumes.<invalid name>", "absolute path"},
		{web(`,"volumes":{"..":"D"}`), "processes.web.volumes.<invalid name>", "'..'"},
		{web(`,"volumes":{"a/../b":"D"}`), "processes.web.volumes.<invalid name>", "'..'"},
		{web(`,"volumes":{"a/b":"D"}`), "processes.web.volumes.<invalid name>", "path separators"},
		{web(`,"volumes":{"a\\b":"D"}`), "processes.web.volumes.<invalid name>", "path separators"},
		{web(`,"volumes":{"a\u0001":"D"}`), "processes.web.volumes.<invalid name>", "control characters"},
		{web(`,"volumes":{"":"D"}`), "processes.web.volumes.<invalid name>", "must not be empty"},
		{web(`,"volumes":{"DB":"D"}`), "processes.web.volumes.DB", "invalid name"},
		{web(`,"volumes":{"db":7}`), "processes.web.volumes.db", "name of an environment variable"},
		{web(`,"volumes":{"db":"/var/db"}`), "processes.web.volumes.db", "not a valid environment variable"},
		{web(`,"volumes":{"db":"db_dir"}`), "processes.web.volumes.db", "not a valid environment variable"},
		{web(`,"volumes":{"db":"A=B"}`), "processes.web.volumes.db", "not a valid environment variable"},
		{web(`,"volumes":{"db":"PATH"}`), "processes.web.volumes.db", "reserves"},
		{web(`,"volumes":{"a":"D","b":"D"}`), "processes.web.volumes.b", "another volume"},
		{web(`,"volumes":{"db":"D"}`), "processes.web.volumes.db", "not declared"},
		{`{"version":1,"name":"N","volumes":{"db":{"shared":true}},"processes":{"a":{"run":"x","role":"w","volumes":{"db":"D"}},"b":{"run":"x","role":"w","volumes":{"db":"D"}}}}`, "processes.b.volumes.db", "already belongs to process a"},
		{`{"version":1,"name":"N","volumes":["db"],"processes":{"a":{"run":"x","role":"w"}}}`, "volumes", "must be an object"},
		{`{"version":1,"name":"N","volumes":{"db":true},"processes":{"a":{"run":"x","role":"w"}}}`, "volumes.db", "must be an object"},
		{`{"version":1,"name":"N","volumes":{"db":{"shared":1}},"processes":{"a":{"run":"x","role":"w"}}}`, "volumes.db.shared", "true or false"},
		{`{"version":1,"name":"N","volumes":{"db":{"path":"/x"}},"processes":{"a":{"run":"x","role":"w"}}}`, "volumes.db.path", "not a known field"},
		{`{"version":1,"name":"N","volumes":{"a/b":{}},"processes":{"a":{"run":"x","role":"w"}}}`, "volumes.<invalid name>", "path separators"},
		{`{"version":1,"name":"N","volumes":{"DB":{}},"processes":{"a":{"run":"x","role":"w"}}}`, "volumes.DB", "invalid name"},
		{web(`,"secrets":{"KEY":"value"}`), "processes.web.secrets", "must be a list"},
		{web(`,"secrets":["1KEY"]`), "processes.web.secrets[0]", "not a valid environment variable"},
		{web(`,"secrets":["K\n"]`), "processes.web.secrets[0]", "not a valid environment variable"},
		{web(`,"secrets":["K","K"]`), "processes.web.secrets[1]", "listed twice"},
		{web(`,"secrets":["PORT"]`), "processes.web.secrets[0]", "reserves"},
		{web(`,"secrets":["NINJY_SVC_API_URL"]`), "processes.web.secrets[0]", "reserves"},
		{web(`,"secrets":["LD_PRELOAD"]`), "processes.web.secrets[0]", "reserves"},
		{web(`,"volumes":{"db":"D"},"secrets":["D"]`), "processes.web.secrets[0]", "of a volume"},
	}
	for c in cases do expect_rejected(t, c)

	// A pasted secret value must not come back in the error.
	_, err, ok := parse(web(`,"secrets":["sk-live-hunter2"]`))
	defer error_destroy(err)
	testing.expect(t, !ok && !strings.contains(err.message, "hunter2") && !strings.contains(err.path, "hunter2"))
}

@(test)
test_script_rules :: proc(t: ^testing.T) {
	cases := []Rejection{
		{scripts(`"A":{"run":"x","role":"w"}`), "scripts.A", "invalid name"},
		{scripts(`"a":7`), "scripts.a", "must be an object"},
		{scripts(`"a":{"role":"w"}`), "scripts.a.run", "required"},
		{scripts(`"a":{"run":"x"}`), "scripts.a.role", "required"},
		{scripts(`"a":{"run":"x","role":"w","expose":true}`), "scripts.a.expose", "never exposed"},
		{scripts(`"a":{"run":"x","role":"w","expose":false}`), "scripts.a.expose", "never exposed"},
		{scripts(`"a":{"run":"x","role":"w","port":"http"}`), "scripts.a.port", "not a known field"},
		{scripts(`"a":{"run":"x","role":"w","health":{"http":"/"}}`), "scripts.a.health", "not a known field"},
		{scripts(`"a":{"run":"x","role":"w","restart":"never"}`), "scripts.a.restart", "not a known field"},
		{scripts(`"a":{"run":"x","role":"w","share":true}`), "scripts.a.share", "sharing is not declared"},
		{scripts(`"a":{"run":"x","role":"w","machine":"m"}`), "scripts.a.machine", "roles, never machines"},
		{scripts(`"a":{"run":"x","role":"w","timeout":0}`), "scripts.a.timeout", "whole number"},
		{scripts(`"a":{"run":"x","role":"w","timeout":86401}`), "scripts.a.timeout", "whole number"},
		{scripts(`"a":{"run":"x","role":"w","timeout":"60"}`), "scripts.a.timeout", "whole number"},
		{scripts(`"a":{"run":"x","role":"w","inputs":{}}`), "scripts.a.inputs", "must be a list"},
		{scripts(`"a":{"run":"x","role":"w","volumes":{"own":"D"}}`), "scripts.a.volumes.own", "not declared"},
		{scripts(`"a":{"run":"x","role":"w","needs":["web"]}`), "scripts.a.needs[0]", "is not a process"},
		{mixed(`"web":{"run":"x","role":"w"}`), "scripts.web", "name of a process"},
		{mixed(`"a":{"run":"x","role":"w","needs":["none"]}`), "scripts.a.needs[0]", "is not a process"},
		{mixed(`"a":{"run":"x","role":"w","needs":["a"]}`), "scripts.a.needs[0]", "is not a process"},
		{mixed(`"a":{"run":"x","role":"w","needs":["b"]},"b":{"run":"x","role":"w"}`), "scripts.a.needs[0]", "is not a process"},
		{mixed(`"a":{"run":"x","role":"w","needs":["web","web"]}`), "scripts.a.needs[1]", "listed twice"},
		{mixed(`"a":{"run":"x","role":"w","needs":["web"],"volumes":{"db":"D"}}`), "scripts.a.needs", "not shared"},
		// Nothing needs a script, and a cycle among processes is still one.
		{`{"version":1,"name":"N","processes":{"web":{"run":"x","role":"w","needs":["a"]}},"scripts":{"a":{"run":"x","role":"w"}}}`, "processes.web.needs[0]", "is not a process"},
		{`{"version":1,"name":"N","processes":{"a":{"run":"x","role":"w","needs":["b"]},"b":{"run":"x","role":"w","needs":["a"]}},"scripts":{"s":{"run":"x","role":"w","needs":["a"]}}}`, "processes.a.needs", "a -> b -> a"},
	}
	for c in cases do expect_rejected(t, c)

	many := strings.builder_make(context.temp_allocator)
	for i in 0 ..= MAX_SCRIPTS do fmt.sbprintf(&many, `%s"s%d":{{"run":"x","role":"w"}}`, "," if i > 0 else "", i)
	expect_rejected(t, {scripts(strings.to_string(many)), "scripts", "more than 32"})
}

@(test)
test_mixed_package :: proc(t: ^testing.T) {
	m, err, ok := parse(MIXED)
	defer manifest_destroy(&m)
	if !testing.expectf(t, ok, "%s: %s", err.path, err.message) do return
	testing.expect(t, len(m.processes) == 2 && len(m.scripts) == 3 && len(m.volumes) == 3)
	testing.expect_value(t, m.volumes[1], Package_Volume{"uploads", true})
	testing.expect(t, find_process(&m, "resize") == nil && find_script(&m, "web") == nil)
	resize, compact := find_script(&m, "resize"), find_script(&m, "compact")
	if !testing.expect(t, resize != nil && compact != nil) do return
	testing.expect(t, resize.needs[0] == "api" && resize.secrets[0] == "KEY" && resize.volumes[0] == Volume{"uploads", "DIR"})
	testing.expect(t, resize.inputs[0].name == "width" && resize.timeout_seconds == 0 && compact.timeout_seconds == 86400)
	testing.expect(t, !resize.expose && resize.port == .None)
}

@(test)
test_shared_volume_rule :: proc(t: ^testing.T) {
	cases := []struct {entry: string, stopped: bool} {
		{`"a":{"run":"x","role":"w"}`, false},
		{`"a":{"run":"x","role":"w","volumes":{"own":"D"}}`, false}, // no process uses it
		{`"a":{"run":"x","role":"w","volumes":{"files":"D"}}`, false},
		{`"a":{"run":"x","role":"w","needs":["web"],"volumes":{"files":"D","own":"O"}}`, false},
		{`"a":{"run":"x","role":"w","volumes":{"db":"D"}}`, true},
		{`"a":{"run":"x","role":"w","volumes":{"files":"F","db":"D"}}`, true},
	}
	for c in cases {
		m, err, ok := parse(mixed(c.entry))
		defer manifest_destroy(&m)
		if !testing.expectf(t, ok, "%s: %s %s", c.entry, err.path, err.message) do continue
		testing.expectf(t, script_needs_app_stopped(&m, &m.scripts[0]) == c.stopped, "%s", c.entry)
	}
}

@(test)
test_rejects_bad_inputs :: proc(t: ^testing.T) {
	cases := []Rejection{
		{script(`7`), "scripts.a.inputs[0]", "must be an object"},
		{script(`{"type":"text","label":"L"}`), "scripts.a.inputs[0].name", "required"},
		{script(`{"name":"A","type":"text","label":"L"}`), "scripts.a.inputs[0].name", "not a valid input name"},
		{script(`{"name":"../a","type":"text","label":"L"}`), "scripts.a.inputs[0].name", "not a valid input name"},
		{script(`{"name":"a","type":"text","label":"L"},{"name":"a","type":"date","label":"L"}`), "scripts.a.inputs[1].name", "another input"},
		{script(`{"name":"a","label":"L"}`), "scripts.a.inputs[0].type", "required"},
		{script(`{"name":"a","type":"text"}`), "scripts.a.inputs[0].label", "required"},
		{field("password", ""), "scripts.a.inputs[0].type", "must be text"},
		{field("text", `,"required":"yes"`), "scripts.a.inputs[0].required", "true or false"},
		{field("text", `,"options":["a"]`), "scripts.a.inputs[0].options", "not a known field"},
		{field("text", `,"minLength":-1`), "scripts.a.inputs[0].minLength", "whole number"},
		{field("text", `,"minLength":"1"`), "scripts.a.inputs[0].minLength", "whole number"},
		{field("text", `,"maxLength":1.5`), "scripts.a.inputs[0].maxLength", "whole number"},
		{field("text", `,"maxLength":18446744073709551617`), "scripts.a.inputs[0].maxLength", "whole number"},
		{field("text", `,"minLength":5,"maxLength":4`), "scripts.a.inputs[0].minLength", "larger than maxLength"},
		{field("text", `,"pattern":"(a|b)"`), "scripts.a.inputs[0].pattern", "not a supported pattern"},
		{field("text", `,"patternHint":"h"`), "scripts.a.inputs[0].patternHint", "needs a pattern"},
		{field("text", `,"default":7`), "scripts.a.inputs[0].default", "must be text"},
		{field("text", `,"default":"abc","maxLength":2`), "scripts.a.inputs[0].default", "at most 2"},
		{field("text", `,"default":"a\nb"`), "scripts.a.inputs[0].default", "not allowed"},
		{field("number", `,"min":"1"`), "scripts.a.inputs[0].min", "must be a number"},
		{field("number", `,"min":1e16`), "scripts.a.inputs[0].min", "must be a number"},
		{field("number", `,"max":1e999`), "scripts.a.inputs[0].max", "must be a number"},
		{field("number", `,"min":2,"max":1`), "scripts.a.inputs[0].min", "larger than max"},
		{field("number", `,"step":0`), "scripts.a.inputs[0].step", "larger than 0"},
		{field("number", `,"default":"5"`), "scripts.a.inputs[0].default", "must be a number"},
		{field("number", `,"default":5,"min":6,"unit":"px"`), "scripts.a.inputs[0].default", "at least 6 px"},
		{field("choice", ``), "scripts.a.inputs[0].options", "required"},
		{field("choice", `,"options":[]`), "scripts.a.inputs[0].options", "must not be empty"},
		{field("choice", `,"options":["a","a"]`), "scripts.a.inputs[0].options[1]", "listed twice"},
		{field("choice", `,"options":[" "]`), "scripts.a.inputs[0].options[0]", "must not be empty"},
		{field("choice", `,"options":["a"],"default":"b"`), "scripts.a.inputs[0].default", "from the options"},
		{field("multi-choice", `,"options":["a"],"default":"a"`), "scripts.a.inputs[0].default", "must be a list"},
		{field("multi-choice", `,"options":["a"],"default":[1]`), "scripts.a.inputs[0].default[0]", "must be text"},
		{field("multi-choice", `,"options":["a","b"],"default":["a","a"]`), "scripts.a.inputs[0].default", "chosen twice"},
		{field("toggle", `,"default":"true"`), "scripts.a.inputs[0].default", "true or false"},
		{field("date", `,"min":"2026-02-29"`), "scripts.a.inputs[0].min", "real date"},
		{field("date", `,"min":"2026-02-02","max":"2026-02-01"`), "scripts.a.inputs[0].min", "later than max"},
		{field("date", `,"default":"soon"`), "scripts.a.inputs[0].default", "real date"},
		{field("file", `,"default":"x"`), "scripts.a.inputs[0].default", "not a known field"},
		{field("file", `,"accept":["png"]`), "scripts.a.inputs[0].accept[0]", "file ending"},
		{field("file", `,"accept":["./../x"]`), "scripts.a.inputs[0].accept[0]", "file ending"},
		{field("file", `,"accept":[]`), "scripts.a.inputs[0].accept", "must not be empty"},
		{field("file", `,"maxFiles":0`), "scripts.a.inputs[0].maxFiles", "whole number"},
		{field("file", `,"maxSizeMb":5000`), "scripts.a.inputs[0].maxSizeMb", "whole number"},
		{field("secret", `,"default":"hunter2"`), "scripts.a.inputs[0].default", "cannot have a default"},
		{field("secret", `,"default":null`), "scripts.a.inputs[0].default", "cannot have a default"},
		{field("secret", `,"maxLength":5`), "scripts.a.inputs[0].maxLength", "not a known field"},
	}
	for c in cases {
		expect_rejected(t, c)
		_, err, _ := parse(c.text)
		defer error_destroy(err)
		testing.expect(t, !strings.contains(err.message, "hunter2"))
	}
}

// The repository's own package manifests (.ninjy/apps) must parse: a broken one only
// shows up when someone runs `ham-ctl app create` or the Hub checks a new version.
@(test)
test_repository_manifests_parse :: proc(t: ^testing.T) {
	Repo_Manifest :: struct {
		path: string,
		text: string,
	}
	manifests := [?]Repo_Manifest{
		{"board.json", #load("../../../.ninjy/apps/board.json", string)},
		{"cloud-bridge.json", #load("../../../.ninjy/apps/cloud-bridge.json", string)},
		{"local-dev.json", #load("../../../.ninjy/apps/local-dev.json", string)},
		{"speech-mlx.json", #load("../../../.ninjy/apps/speech-mlx.json", string)},
	}
	for rm in manifests {
		m, err, ok := parse(rm.text)
		testing.expectf(t, ok, "%s: %s: %s", rm.path, err.path, err.message)
		manifest_destroy(&m)
		error_destroy(err)
	}
	m, err, ok := parse(#load("../../../.ninjy/apps/cloud-bridge.json", string))
	defer manifest_destroy(&m)
	defer error_destroy(err)
	testing.expect(t, ok)
	s := find_script(&m, "update-image")
	testing.expect(t, s != nil, "cloud-bridge.json declares update-image")
}

// The unsupported-pattern message names "{n,m}" literally (it once went through fmt as
// a format string and came out as "%!(MISSING ARGUMENT)").
@(test)
test_unsupported_pattern_message_is_literal :: proc(t: ^testing.T) {
	m, err, ok := parse(`{"version":1,"name":"P","scripts":{"a":{"run":"./a","role":"r","inputs":[{"name":"x","type":"text","label":"X","pattern":"(a|b)"}]}}}`)
	defer manifest_destroy(&m)
	defer error_destroy(err)
	testing.expect(t, !ok)
	testing.expectf(t, strings.contains(err.message, "{n,m}") && !strings.contains(err.message, "%!"), "message: %s", err.message)
}
