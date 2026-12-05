package main

import "base:runtime"
import "core:os"
import "core:strings"
import "core:sync"
import "core:time"

// Which ham-embedding binary the bridge runs, and what it can do.
//
// The worker bundled next to the running ham-bridge comes first, so it is
// replaced with every bridge update. A worker built into the profile's
// embedding/ directory still works when no usable bundled worker exists
// (REQ-EMB-5). Each binary is asked `--version` once per file identity, and
// the bridge only uses the modes that answer lists. A binary that does not
// answer (built before the handshake existed) is not used.

BRIDGE_EMBEDDING_WORKER_NAME :: "ham-embedding"
BRIDGE_EMBEDDING_WORKER_PROTOCOL :: 1
BRIDGE_EMBEDDING_VERSION_TIMEOUT :: 3 * time.Second
BRIDGE_EMBEDDING_VERSION_MAX :: 256

Bridge_Embedding_Worker_Mode :: enum { Single, Batch, Serve }
Bridge_Embedding_Worker_Modes :: bit_set[Bridge_Embedding_Worker_Mode]

Bridge_Embedding_Worker_Source :: enum { None, Bundle, Profile }

Bridge_Embedding_Worker_Info :: struct {
	path: string, // heap owned in the cache
	identity: Bridge_Embedding_Query_Backend,
	version: string, // the handshake line, heap owned in the cache
	protocol: int,
	modes: Bridge_Embedding_Worker_Modes,
	ok: bool, // answered the handshake with a supported protocol
}

// Shared by every thread for the life of the process, so entries use the
// heap allocator rather than whichever allocator the caller has.
Bridge_Embedding_Worker_Cache :: struct {
	mu: sync.Mutex,
	entries: [4]Bridge_Embedding_Worker_Info,
	next: int,
}

bridge_embedding_workers: Bridge_Embedding_Worker_Cache

// Answered: exit 0 with output. Refused: the binary ran and gave no usable
// answer (older worker, crash, hang). Unavailable: it could not be started
// now (process slots busy), which says nothing about the binary.
Bridge_Embedding_Version_Status :: enum { Answered, Refused, Unavailable }

Bridge_Embedding_Version_Probe :: #type proc(path: string) -> (output: string, status: Bridge_Embedding_Version_Status)

// Runs `<worker> --version` with no input and a short bound. No prompt text,
// key or vector is involved, only the public binary.
bridge_embedding_run_version :: proc(path: string) -> (string, Bridge_Embedding_Version_Status) {
	cwd, cwd_err := os.get_working_directory(context.temp_allocator)
	if cwd_err != nil do return "", .Unavailable
	result := bridge_app_exec({path, "--version"}, {
		cwd = cwd, env = {"LANG=C"}, output_limit = BRIDGE_EMBEDDING_VERSION_MAX, timeout = BRIDGE_EMBEDDING_VERSION_TIMEOUT,
	})
	switch result.end {
	case .Busy, .Not_Started: return "", .Unavailable
	case .Exited: if result.exit_code == 0 do return result.output, .Answered
	case .Timed_Out, .Output_Limit:
	}
	return "", .Refused
}

// Parses `ham-embedding protocol=1 modes=single,--batch-v1,--serve-v1`.
// Unknown keys and modes are ignored so a newer worker stays usable.
bridge_embedding_parse_version :: proc(output: string) -> (protocol: int, modes: Bridge_Embedding_Worker_Modes, ok: bool) {
	line := strings.trim_space(output)
	if newline := strings.index_byte(line, '\n'); newline >= 0 do line = strings.trim_space(line[:newline])
	fields := strings.fields(line, context.temp_allocator)
	if len(fields) < 2 || fields[0] != BRIDGE_EMBEDDING_WORKER_NAME do return 0, {}, false
	seen_protocol := false
	for field in fields[1:] {
		eq := strings.index_byte(field, '=')
		if eq <= 0 do continue
		key, value := field[:eq], field[eq+1:]
		switch key {
		case "protocol":
			if len(value) == 0 || len(value) > 4 do return 0, {}, false
			n := 0
			for ch in transmute([]byte)value {
				if ch < '0' || ch > '9' do return 0, {}, false
				n = n*10 + int(ch - '0')
			}
			protocol, seen_protocol = n, true
		case "modes":
			for mode in strings.split(value, ",", context.temp_allocator) {
				switch mode {
				case "single": modes += {.Single}
				case "--batch-v1": modes += {.Batch}
				case "--serve-v1": modes += {.Serve}
				}
			}
		}
	}
	return protocol, modes, seen_protocol
}

bridge_embedding_worker_identity :: proc(path: string) -> (Bridge_Embedding_Query_Backend, bool) {
	if path == "" do return {}, false
	info, err := os.stat(path, context.temp_allocator)
	if err != nil || info.type != .Regular do return {}, false
	return {info.inode, info.size, info.modification_time}, true
}

@(private="file")
bridge_embedding_worker_entry_clear :: proc(entry: ^Bridge_Embedding_Worker_Info) {
	delete(entry.path, runtime.heap_allocator())
	delete(entry.version, runtime.heap_allocator())
	entry^ = {}
}

// The handshake result for this exact file. A probe runs only when the file
// is new or changed and probe is allowed; a hint query never spawns one. The
// returned strings are temp allocated copies.
bridge_embedding_worker_info :: proc(path: string, probe: bool = true,
	workers: ^Bridge_Embedding_Worker_Cache = nil,
	run_version: Bridge_Embedding_Version_Probe = bridge_embedding_run_version) -> (Bridge_Embedding_Worker_Info, bool) {
	cache := workers if workers != nil else &bridge_embedding_workers
	identity, exists := bridge_embedding_worker_identity(path)
	if !exists do return {}, false
	sync.mutex_lock(&cache.mu)
	defer sync.mutex_unlock(&cache.mu)
	slot := -1
	for &entry, i in cache.entries {
		if entry.path != path do continue
		if entry.identity == identity do return bridge_embedding_worker_copy(entry), true
		// Same path, different file: an update replaced it. Probe again.
		bridge_embedding_worker_entry_clear(&entry)
		slot = i
	}
	if !probe do return {}, false
	output, status := run_version(path)
	// A failed spawn is not a verdict on the binary: report it unknown and
	// ask again next time.
	if status == .Unavailable do return {}, false
	info := Bridge_Embedding_Worker_Info{path = path, identity = identity}
	if status == .Answered {
		info.protocol, info.modes, info.ok = bridge_embedding_parse_version(output)
		info.ok = info.ok && info.protocol == BRIDGE_EMBEDDING_WORKER_PROTOCOL && info.modes != {}
		info.version = strings.trim_space(output)
	}
	if slot < 0 {
		slot = cache.next
		cache.next = (cache.next + 1) % len(cache.entries)
	}
	bridge_embedding_worker_entry_clear(&cache.entries[slot])
	cache.entries[slot] = {
		path = strings.clone(path, runtime.heap_allocator()), identity = identity,
		version = strings.clone(info.version, runtime.heap_allocator()),
		protocol = info.protocol, modes = info.modes, ok = info.ok,
	}
	return bridge_embedding_worker_copy(cache.entries[slot]), true
}

bridge_embedding_worker_cache_destroy :: proc(cache: ^Bridge_Embedding_Worker_Cache) {
	sync.mutex_lock(&cache.mu)
	defer sync.mutex_unlock(&cache.mu)
	for &entry in cache.entries do bridge_embedding_worker_entry_clear(&entry)
}

@(private="file")
bridge_embedding_worker_copy :: proc(entry: Bridge_Embedding_Worker_Info) -> Bridge_Embedding_Worker_Info {
	out := entry
	out.path = strings.clone(entry.path, context.temp_allocator)
	out.version = strings.clone(entry.version, context.temp_allocator)
	return out
}

bridge_embedding_worker_supports :: proc(path: string, mode: Bridge_Embedding_Worker_Mode, probe: bool = true) -> bool {
	info, known := bridge_embedding_worker_info(path, probe)
	return known && info.ok && mode in info.modes
}

bridge_embedding_bundle_dir :: proc() -> string {
	exe, err := os.get_executable_path(context.temp_allocator)
	if err != nil || exe == "" do return ""
	slash := strings.last_index_any(exe, "/\\")
	return exe[:slash] if slash > 0 else ""
}

// Bundled first, then the profile directory. Duplicates collapse when the
// bridge runs from its profile directory.
bridge_embedding_worker_candidates :: proc(profile_dir, bundle_dir: string) -> (paths: [2]string, sources: [2]Bridge_Embedding_Worker_Source, count: int) {
	add :: proc(paths: ^[2]string, sources: ^[2]Bridge_Embedding_Worker_Source, count: ^int, dir: string, source: Bridge_Embedding_Worker_Source) {
		if dir == "" do return
		path := bridge_app_join(dir, "/", BRIDGE_EMBEDDING_WORKER_NAME)
		for existing in paths[:count^] do if existing == path do return
		paths[count^], sources[count^] = path, source
		count^ += 1
	}
	add(&paths, &sources, &count, bundle_dir, .Bundle)
	add(&paths, &sources, &count, profile_dir, .Profile)
	return
}

Bridge_Embedding_Worker_Choice :: struct {
	path: string, // temp allocated; empty when no usable worker
	source: Bridge_Embedding_Worker_Source,
	info: Bridge_Embedding_Worker_Info,
	reason: string, // why no worker is usable; static text, never plaintext
}

BRIDGE_EMBEDDING_NO_WORKER :: "No embedding worker was found next to ham-bridge or in the profile embedding directory."
BRIDGE_EMBEDDING_OLD_WORKER :: "The embedding worker did not report a supported version. Update the bridge or rebuild the worker."

// The first candidate that exists and answers the handshake with the
// required modes. With probe=false only cached answers count.
bridge_embedding_choose_worker :: proc(profile_dir, bundle_dir: string, required: Bridge_Embedding_Worker_Modes = {.Single, .Batch},
	probe: bool = true, workers: ^Bridge_Embedding_Worker_Cache = nil,
	run_version: Bridge_Embedding_Version_Probe = bridge_embedding_run_version) -> Bridge_Embedding_Worker_Choice {
	paths, sources, count := bridge_embedding_worker_candidates(profile_dir, bundle_dir)
	choice := Bridge_Embedding_Worker_Choice{reason = BRIDGE_EMBEDDING_NO_WORKER}
	for path, i in paths[:count] {
		info, known := bridge_embedding_worker_info(path, probe, workers, run_version)
		if !known do continue
		if !info.ok || required & info.modes != required {
			choice.reason = BRIDGE_EMBEDDING_OLD_WORKER
			continue
		}
		return {path = info.path, source = sources[i], info = info}
	}
	return choice
}

// The worker path for this profile, or "" when none is usable. Background
// work and status may probe. A hint query passes probe=false.
bridge_embedding_backend_path :: proc(dir: string, probe: bool = true) -> string {
	if bridge_embedding_platform_unsupported() != "" do return ""
	return bridge_embedding_choose_worker(dir, bridge_embedding_bundle_dir(), probe = probe).path
}

// Windows and Termux/Android stay keyword-only for v1 (REQ-EMB-7).
bridge_embedding_platform_unsupported :: proc() -> string {
	when ODIN_OS == .Windows {
		return "Semantic search is not available on Windows yet. Keyword search still works."
	} else when ODIN_OS == .Linux {
		if keystore_android_selected() do return "Semantic search is not available on Android (Termux) yet. Keyword search still works."
		return ""
	} else when ODIN_OS == .Darwin {
		return ""
	} else {
		return "Semantic search is not available on this operating system. Keyword search still works."
	}
}
