// Package app_manifest parses and validates `.ninjy/apps/<slug>.json`, the manifest of a
// package: an app, its scripts or both. It also checks the values submitted to a script's inputs.
//
// It is a pure library: no I/O and no knowledge of the Hub, a bridge or the CLI. Parsing fails
// closed: an unknown field, version or type is an error, never ignored. A manifest says what
// to run and which role runs it; machines, sharing and secret values are never part of it.
package app_manifest

import "base:runtime"
import "core:strings"

MANIFEST_VERSION :: 1

MANIFEST_MAX_BYTES :: 64 * 1024
JSON_MAX_DEPTH :: 8
JSON_MAX_VALUES :: 4096
NUMBER_MAX_BYTES :: 32
NUMBER_MAX :: 1e15 // below 2^53, so integers stay exact

@(private)
ARENA_BLOCK_BYTES :: 16 * 1024

APP_NAME_MAX_BYTES :: 120
NAME_MAX_BYTES :: 63
COMMAND_MAX_BYTES :: 4096
URL_PATH_MAX_BYTES :: 256
MAX_PROCESSES :: 16
MAX_SCRIPTS :: 32
MAX_PACKAGE_VOLUMES :: 32
MAX_NEEDS :: 16
MAX_VOLUMES :: 8   // per process or script
MAX_SECRETS :: 32  // per process or script
MAX_TIMEOUT_SECONDS :: 24 * 60 * 60

MAX_INPUTS :: 32
LABEL_MAX_BYTES :: 120
HELP_MAX_BYTES :: 500
UNIT_MAX_BYTES :: 16
MAX_OPTIONS :: 64
OPTION_MAX_BYTES :: 200
MAX_ACCEPT :: 32
EXTENSION_MAX_BYTES :: 16
PATTERN_MAX_BYTES :: 256
PATTERN_MAX_ITEMS :: 64
PATTERN_MAX_REPEAT :: 1000

// Submitted values become environment variables, so each stays well under the OS limit.
VALUE_MAX_BYTES :: 32 * 1024
FILE_NAME_MAX_BYTES :: 255
MAX_FILES :: 100
MAX_FILE_MB :: 1024

ROOT_PATH :: "manifest"

Port :: enum {None, HTTP, TCP}
Restart :: enum {Never, On_Failure, Always}
Input_Type :: enum {Text, Long_Text, Number, Choice, Multi_Choice, Toggle, Date, File, Secret}

// Manifest owns all of its text and lists; release it with manifest_destroy.
Manifest :: struct {
	version:   int,
	name:      string,
	volumes:   []Package_Volume,
	processes: []Process, // the app, in declaration order; may be empty
	scripts:   []Script,  // in declaration order; may be empty
	memory:    runtime.Arena,
}

Process :: struct {
	name:      string,
	run:       string,
	build:     string,
	role:      string, // bound to a machine in the Hub, never here
	port:      Port,
	needs:     []string, // names of other processes; acyclic
	expose:    bool,
	health:    string, // URL path, "" when there is no HTTP check
	volumes:   []Volume,
	secrets:   []string, // env names; values live in the Hub's vault
	migrate:   string,
	snapshot:  string,
	restart:   Restart, // defaults to On_Failure
}

// Script is a one-off command. It shares one namespace with the processes and is never a service:
// port, expose, health, migrate, snapshot and restart are not fields of a script, and stay unset.
Script :: struct {
	using command:   Process, // its needs are processes
	inputs:          []Input,
	inputs_text:     string, // the list as written, for parse_inputs_text; "" without inputs
	timeout_seconds: int, // 0 when the manifest sets none
}

// Package_Volume is data of the whole package. A volume that is not shared is never used by a
// process and a script at the same time (script_needs_app_stopped).
Package_Volume :: struct {
	name:   string,
	shared: bool,
}

// Volume gives a process or script the directory of a named volume through one environment variable.
Volume :: struct {
	name: string,
	env:  string,
}

// Input is one field of a script's Run form. Only the members of its own type are ever set.
Input :: struct {
	name:         string,
	type:         Input_Type,
	label:        string,
	help:         string,
	required:     bool,
	has_default:  bool,
	default_text: string,   // text, long text, choice, date; a number's lexeme
	default_list: []string, // multi-choice
	default_flag: bool,     // toggle
	min_length:   Maybe(int), // in UTF-16 units, as the browser counts
	max_length:   Maybe(int),
	pattern:      string, // see pattern.odin; matches the whole value
	pattern_hint: string,
	min:          Maybe(f64),
	max:          Maybe(f64),
	step:         Maybe(f64),
	unit:         string,
	options:      []string,
	min_date:     string,
	max_date:     string,
	accept:       []string, // lower-case suffixes such as ".png"
	max_files:    Maybe(int),
	max_size_mb:  Maybe(int),
}

// Error says what is wrong and where, for example `processes.web.needs[0]`. It never repeats a
// value from the document.
Error :: struct {
	path:    string,
	message: string,
}

error_destroy :: proc(err: Error, allocator := context.allocator) {
	delete(err.path, allocator)
	delete(err.message, allocator)
}

manifest_destroy :: proc(m: ^Manifest) {
	runtime.arena_destroy(&m.memory)
	m^ = {}
}

// parse reads and validates a manifest. On success the caller owns `m` (manifest_destroy); on
// failure it owns `err` (error_destroy). `text` may be released as soon as parse returns.
parse :: proc(text: string, allocator := context.allocator) -> (m: Manifest, err: Error, ok: bool) {
	// runtime.Arena, not mem.Dynamic_Arena: the latter allocates while it is destroyed and hands
	// out invalid pointers after a failed block.
	arena := runtime.Arena{backing_allocator = allocator, minimum_block_size = ARENA_BLOCK_BYTES}
	p := Parser{arena = runtime.arena_allocator(&arena), text = text}
	if parse_root(&p, &m) {
		m.memory = arena
		return m, {}, true
	}
	err = {strings.clone(p.err.path, allocator), strings.clone(p.err.message, allocator)}
	runtime.arena_destroy(&arena)
	return {}, err, false
}

// find_process returns the named process, or nil. A script is not a process.
find_process :: proc(m: ^Manifest, name: string) -> ^Process {
	for &process in m.processes do if process.name == name do return &process
	return nil
}

// find_script returns the named script, or nil.
find_script :: proc(m: ^Manifest, name: string) -> ^Script {
	for &script in m.scripts do if script.name == name do return &script
	return nil
}

// script_needs_app_stopped reports that the script uses a volume of a process that is not shared,
// so it may run only while the app is stopped.
script_needs_app_stopped :: proc(m: ^Manifest, script: ^Script) -> bool {
	for volume in script.volumes {
		if volume_owner(m, volume.name) == nil do continue
		declared := find_volume(m, volume.name)
		if declared == nil || !declared.shared do return true
	}
	return false
}

@(private)
parse_root :: proc(p: ^Parser, m: ^Manifest) -> bool {
	root := json_document(p) or_return
	if root.kind != .Object do return fail(p, "", "must be a JSON object")

	// The version decides what every other field means, so it is checked first, as exact text:
	// 1.0, 1e0 and an overflowing integer are not version 1.
	version := json_member(&root, "version")
	if version == nil do return fail(p, "version", "is required")
	if version.kind != .Number || version.text != "1" do return fail(p, "version", "must be the number 1, the only supported version")
	m.version = MANIFEST_VERSION
	only_fields(p, "", &root, "version", "name", "volumes", "processes", "scripts") or_return

	m.name = text_field(p, "", &root, "name", APP_NAME_MAX_BYTES, required = true) or_return
	processes, scripts := json_member(&root, "processes"), json_member(&root, "scripts")
	if processes == nil && scripts == nil do return fail(p, "", "must have processes, scripts or both")
	if volumes := json_member(&root, "volumes"); volumes != nil do parse_package_volumes(p, m, volumes) or_return
	if processes != nil do parse_processes(p, m, processes) or_return
	if scripts != nil do parse_scripts(p, m, scripts) or_return
	check_volumes(p, m) or_return
	return check_needs(p, m)
}

// ── Field access ────────────────────────────────────────────────────────────

@(private)
only_fields :: proc(p: ^Parser, path: string, object: ^Json_Value, allowed: ..string) -> bool {
	next: for member in object.members {
		for name in allowed do if member.key == name do continue next
		at := path_key(p, path, member.key)
		switch member.key {
		case "machine", "machines", "host", "hostname", "bridge", "bridge_id", "node", "server":
			return fail(p, at, "is not allowed: a manifest names roles, never machines")
		case "share", "sharing", "shares", "public", "links", "access":
			return fail(p, at, "is not allowed: sharing is not declared in a manifest")
		}
		return fail(p, at, "is not a known field here")
	}
	return true
}

@(private)
object_value :: proc(p: ^Parser, path: string, value: ^Json_Value) -> bool {
	if value.kind != .Object do return fail(p, path, "must be an object")
	return true
}

@(private)
list_value :: proc(p: ^Parser, path: string, value: ^Json_Value, limit: int) -> bool {
	if value.kind != .Array do return fail(p, path, "must be a list")
	if len(value.items) > limit do return fail(p, path, "has more than %d entries", limit)
	return true
}

@(private)
string_value :: proc(p: ^Parser, path: string, value: ^Json_Value, limit: int, lines := false) -> (text: string, ok: bool) {
	if value.kind != .String do return "", fail(p, path, "must be text")
	if len(value.text) > limit do return "", fail(p, path, "is longer than %d bytes", limit)
	if has_control(value.text, lines) do return "", fail(p, path, "must not contain control characters")
	return value.text, true
}

// text_field reads display text or a command: never blank when present.
@(private)
text_field :: proc(p: ^Parser, path: string, object: ^Json_Value, key: string, limit: int, required := false) -> (text: string, ok: bool) {
	at := path_key(p, path, key)
	value := json_member(object, key)
	if value == nil {
		if required do return "", fail(p, at, "is required")
		return "", true
	}
	text = string_value(p, at, value, limit) or_return
	if strings.trim_space(text) == "" do return "", fail(p, at, "must not be empty")
	if strings.trim_space(text) != text do return "", fail(p, at, "must not start or end with spaces")
	return text, true
}

@(private)
bool_field :: proc(p: ^Parser, path: string, object: ^Json_Value, key: string) -> (flag: bool, ok: bool) {
	value := json_member(object, key)
	if value == nil do return false, true
	if value.kind != .Bool do return false, fail(p, path_key(p, path, key), "must be true or false")
	return value.boolean, true
}
