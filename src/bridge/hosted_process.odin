package main

// Hosted processes (docs/hosted-processes.md): ONE restart-safe lifecycle for every long-running
// process the bridge keeps under ham-pty-host. A kind (apps, agents, the shared browser)
// plugs in through a Hosted_Adapter and gets, from this file:
//
//   ledger     an on-disk record per process, written BEFORE its spawn and updated on adopt and
//              exit, so a bridge that restarts knows what it had launched and on which daemon;
//   spawn      hosted_spawn, the only way a kind starts a process: it closes whatever the daemon
//              still holds under the key, tags the spawn with its generation, and is idempotent for
//              a live entry of the same generation;
//   reconcile  hosted_reconcile_pass: from a COMPLETE roster, the daemon's identity, the ledger and
//              the adapter's Hub intents it decides Adopt / Report exited / Close tombstone / Orphan
//              for every key, at boot, on every Hub reconnect and when the daemon is replaced;
//   gate       hosted_gate: starts are refused with the retriable bridge_reconciling until the first
//              pass completed, and with pty_host_unreachable once the daemon stayed unreachable;
//   health     three states, Alive / Dead / Unknown; Unknown is re-checked with backoff and only a
//              process still Unknown after its adapter's grace period is due a forced restart.
//
// The keys stay what the kinds already use (an app's session id, an agent's instance id): the
// generation rides in the spawn's meta, not in the key, so streaming and the Hub keep addressing a
// process by the id they know.
//
// Everything that reaches the daemon goes through Hosted_Daemon, so the conformance kit
// (hosted_process_conformance_test.odin) runs the same core against an in-memory daemon and a real
// ham-pty-host. Strings handed out by this file are temp unless a proc says otherwise; callers on a
// long-lived thread free_all(context.temp_allocator) per iteration (the sweep thread does).

import "core:encoding/hex"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import "base:runtime"
import contracts "odin_test:contracts"

HOSTED_GATE_TIMEOUT :: 20 * time.Second // then a start that still finds no daemon gets pty_host_unreachable
HOSTED_HEALTH_BACKOFF_MIN :: 1 * time.Second
HOSTED_HEALTH_BACKOFF_MAX :: 30 * time.Second
HOSTED_KEY_MAX :: 256

// ── Daemon ──────────────────────────────────────────────────────────────────

// Hosted_Roster_Entry is one row of the daemon's roster, with the spawn meta this core wrote decoded.
// has_meta is false for an entry spawned without it (another kind, or an older bridge).
Hosted_Roster_Entry :: struct {
	key:           string,
	pid:           i32,
	alive:         bool,
	exit_code:     i32,
	has_exit_code: bool,
	kind:          string,
	generation:    int,
	has_meta:      bool,
}

// Hosted_Daemon is the core's whole view of the process host.
//   identity: reachable=false when no daemon answers; daemon_id "" when it is too old to say who it is.
//   list:     the COMPLETE roster, or ok=false. Nothing is decided without one. It includes pipe
//             children (mode .Pipe): the daemon lists every child it holds.
//   spawn:    the daemon's Spawn (a PTY child, or a piped one by req.mode). pipe_generation: temp, "" when
//             the daemon's reply does not carry one.
//   spawn_pipe: optional; the pipe protocol's Spawn, which binds the child's pipe generation (an ACP
//             child's journal needs it). Used only for a spawn that asks for the generation
//             (Hosted_Spawn.pipe_generation); nil: spawn.
Hosted_Daemon :: struct {
	data:       rawptr,
	identity:   proc(data: rawptr) -> (daemon_id: string, reachable: bool),
	list:       proc(data: rawptr) -> (roster: []Hosted_Roster_Entry, ok: bool),
	spawn:      proc(data: rawptr, req: Pty_Host_Spawn_Request) -> (pid: i32, pipe_generation: string, ok: bool),
	close:      proc(data: rawptr, key: string) -> bool,
	spawn_pipe: proc(data: rawptr, req: Pty_Host_Spawn_Request) -> (pid: i32, pipe_generation: string, ok: bool),
}

// hosted_pty_host_daemon is the production daemon: this bridge's ham-pty-host.
hosted_pty_host_daemon :: proc() -> Hosted_Daemon {
	identity :: proc(_: rawptr) -> (string, bool) {
		socket, up := bridge_pty_host_ensure_daemon()
		if !up do return "", false
		reported, known := pty_host_query_identity(socket)
		if !known do return "", true // a daemon from before REQ-HP-6
		defer pty_host_identity_delete(reported)
		return strings.clone(reported.daemon_id, context.temp_allocator), true
	}
	list :: proc(_: rawptr) -> ([]Hosted_Roster_Entry, bool) {
		socket, up := bridge_pty_host_ensure_daemon()
		if !up do return nil, false
		reply, listed := bridge_pty_host_list(socket)
		if !listed do return nil, false
		defer pty_host_reply_delete(reply)
		return hosted_roster_from_agents(reply.agents), true
	}
	spawn :: proc(_: rawptr, req: Pty_Host_Spawn_Request) -> (i32, string, bool) {
		socket, up := bridge_pty_host_ensure_daemon()
		if !up do return 0, "", false
		pid, spawned := bridge_pty_host_spawn(socket, req)
		return pid, "", spawned
	}
	close :: proc(_: rawptr, key: string) -> bool {
		socket, up := bridge_pty_host_ensure_daemon()
		return up && bridge_pty_host_close(socket, key)
	}
	spawn_pipe :: proc(_: rawptr, req: Pty_Host_Spawn_Request) -> (i32, string, bool) {
		socket, up := bridge_pty_host_ensure_daemon()
		if !up do return 0, "", false
		reply, spawned := pty_host_spawn_pipe(socket, req)
		defer pty_host_reply_delete(reply)
		if !spawned || reply.kind != .Spawned || reply.generation == "" do return 0, "", false
		return reply.pid, strings.clone(reply.generation, context.temp_allocator), true
	}
	return {nil, identity, list, spawn, close, spawn_pipe}
}

// hosted_daemon_provider is where every production path gets its daemon. The conformance kit swaps
// it (under bridge_test_config_mutex) for its in-memory daemon; nothing else may.
hosted_daemon_provider: proc() -> Hosted_Daemon = hosted_pty_host_daemon

// Hosted_Meta is what every hosted spawn carries in the daemon's opaque meta (REQ-HP-6), so a roster
// row says which kind and which generation it is even after the bridge forgot.
Hosted_Meta :: struct {
	hosted_kind: string,
	generation:  int,
	spec_digest: string,
}

hosted_meta_json :: proc(kind: string, generation: int, digest: string, allocator := context.allocator) -> string {
	bytes, err := json.marshal(Hosted_Meta{kind, generation, digest}, allocator = context.temp_allocator)
	if err != nil do return ""
	return strings.clone(string(bytes), allocator)
}

// hosted_meta_merge adds the core's fields to a kind's own meta object (an ACP child keeps its
// launch_epoch and state_path beside them). A kind meta that is not a JSON object is replaced.
hosted_meta_merge :: proc(kind: string, generation: int, digest, own: string, allocator := context.allocator) -> string {
	core := hosted_meta_json(kind, generation, digest, context.temp_allocator)
	if core == "" do return ""
	inner := strings.trim_space(own)
	value, err := json.parse_string(inner, allocator = context.temp_allocator)
	if _, is_object := value.(json.Object); err != nil || !is_object do return strings.clone(core, allocator)
	inner = strings.trim_space(inner[1:len(inner) - 1])
	if inner == "" do return strings.clone(core, allocator)
	return strings.concatenate({core[:len(core) - 1], ",", inner, "}"}, allocator)
}

// hosted_roster_from_agents decodes a pty-host roster. Temp.
hosted_roster_from_agents :: proc(agents: []Pty_Host_Agent_Info) -> []Hosted_Roster_Entry {
	out := make([]Hosted_Roster_Entry, len(agents), context.temp_allocator)
	for a, i in agents {
		e := Hosted_Roster_Entry {
			key = strings.clone(a.instance_id, context.temp_allocator), pid = a.pid, alive = a.alive,
			exit_code = a.exit_code, has_exit_code = a.has_exit_code,
		}
		if a.has_meta {
			meta: Hosted_Meta
			if json.unmarshal_string(a.meta_json, &meta, allocator = context.temp_allocator) == nil && meta.hosted_kind != "" {
				e.kind, e.generation, e.has_meta = meta.hosted_kind, meta.generation, true
			}
		}
		out[i] = e
	}
	return out
}

// ── Ledger ──────────────────────────────────────────────────────────────────

Hosted_State :: enum {
	Spawning, // written before the spawn; the spawn may not have happened
	Running,  // the spawn returned a pid, or reconcile adopted one
}

// Hosted_Record is one ledger entry. A record exists from just before a spawn until the process's
// exit was handed to the adapter; an exited process has no record.
Hosted_Record :: struct {
	kind, key:   string,
	generation:  int,
	spec_digest: string,
	identity:    Bridge_Agent_Process_Identity, // pid + OS start time (+ boot on Linux); pid only when unreadable
	daemon_id:   string, // the daemon that runs it; "" when that daemon could not say
	state:       Hosted_State,
	launch:      string, // the kind's own launch record (a JSON text the core never reads); kept on adopt
}

@(private = "file")
Hosted_Record_Wire :: struct {
	kind, key:   string,
	generation:  int,
	spec_digest: string,
	pid:         i32,
	start, boot: i64,
	daemon_id:   string,
	state:       string,
	launch:      string,
}

// hosted_key_valid: a key is the daemon's instance id. It is hex-encoded in the file name, so any
// printable text works; the bound keeps the name under every file system's limit.
hosted_key_valid :: proc(key: string) -> bool {
	if len(key) == 0 || len(key) > HOSTED_KEY_MAX do return false
	for i in 0 ..< len(key) do if key[i] < 0x21 || key[i] > 0x7e do return false
	return true
}

hosted_ledger_dir :: proc(data_dir, kind: string) -> string {
	return strings.concatenate({strings.trim_right(data_dir, "/"), "/hosted/", kind}, context.temp_allocator)
}

@(private = "file")
hosted_ledger_path :: proc(data_dir, kind, key: string) -> string {
	name, _ := hex.encode(transmute([]byte)key, context.temp_allocator)
	return strings.concatenate({hosted_ledger_dir(data_dir, kind), "/", string(name), ".json"}, context.temp_allocator)
}

// hosted_ledger_save writes one record atomically. false when the kind or key is unusable or the
// write failed; a spawn refuses then, since a process without a record could not be recovered.
hosted_ledger_save :: proc(data_dir: string, r: Hosted_Record) -> bool {
	if !bridge_app_id_valid(r.kind) || !hosted_key_valid(r.key) do return false
	_ = bridge_make_directory_all(hosted_ledger_dir(data_dir, r.kind), {.Read_User, .Write_User, .Execute_User})
	wire := Hosted_Record_Wire {
		r.kind, r.key, r.generation, r.spec_digest, r.identity.pid, r.identity.start, r.identity.boot, r.daemon_id,
		"spawning" if r.state == .Spawning else "running", r.launch,
	}
	bytes, err := json.marshal(wire, allocator = context.temp_allocator)
	if err != nil do return false
	return bridge_retry_atomic_write(hosted_ledger_path(data_dir, r.kind, r.key), bytes)
}

@(private = "file")
hosted_record_parse :: proc(raw: []byte, kind: string) -> (r: Hosted_Record, ok: bool) {
	wire: Hosted_Record_Wire
	if json.unmarshal(raw, &wire, allocator = context.temp_allocator) != nil do return
	if wire.kind != kind || !hosted_key_valid(wire.key) do return
	state: Hosted_State
	switch wire.state {
	case "spawning": state = .Spawning
	case "running":  state = .Running
	case:            return
	}
	return {wire.kind, wire.key, wire.generation, wire.spec_digest, {wire.pid, wire.start, wire.boot}, wire.daemon_id, state, wire.launch}, true
}

// hosted_ledger_get reads the record of one key. Temp.
hosted_ledger_get :: proc(data_dir, kind, key: string) -> (r: Hosted_Record, ok: bool) {
	if !bridge_app_id_valid(kind) || !hosted_key_valid(key) do return
	raw, err := os.read_entire_file(hosted_ledger_path(data_dir, kind, key), context.temp_allocator)
	if err != nil do return
	r, ok = hosted_record_parse(raw, kind)
	return r, ok && r.key == key
}

// hosted_ledger_load reads every record of a kind. An unreadable file is skipped and left alone.
// Temp.
hosted_ledger_load :: proc(data_dir, kind: string) -> []Hosted_Record {
	if !bridge_app_id_valid(kind) do return nil
	dir := hosted_ledger_dir(data_dir, kind)
	infos, err := os.read_directory_by_path(dir, -1, context.temp_allocator)
	if err != nil do return nil
	out := make([dynamic]Hosted_Record, context.temp_allocator)
	for info in infos {
		if !strings.has_suffix(info.name, ".json") do continue
		raw, read_err := os.read_entire_file(strings.concatenate({dir, "/", info.name}, context.temp_allocator), context.temp_allocator)
		if read_err != nil do continue
		r, ok := hosted_record_parse(raw, kind)
		if !ok {
			fmt.eprintln("hosted: unreadable ledger record skipped:", kind, info.name)
			continue
		}
		append(&out, r)
	}
	return out[:]
}

hosted_ledger_delete :: proc(data_dir, kind, key: string) {
	if !bridge_app_id_valid(kind) || !hosted_key_valid(key) do return
	_ = os.remove(hosted_ledger_path(data_dir, kind, key))
}

// hosted_identity_of reads a process's OS identity. pid only when it cannot be read.
hosted_identity_of :: proc(pid: i32) -> Bridge_Agent_Process_Identity {
	view := bridge_agent_process_os_read(pid)
	return view.identity if view.state == .Alive else {pid = pid}
}

Hosted_Identity_Probe :: #type proc(identity: Bridge_Agent_Process_Identity) -> Bridge_Agent_Process_State

// hosted_identity_probe: Gone only on proof (no such pid, a zombie, or another process under the pid);
// Unknown when it cannot be told.
hosted_identity_probe :: proc(identity: Bridge_Agent_Process_Identity) -> Bridge_Agent_Process_State {
	if identity.pid <= 0 do return .Unknown
	view := bridge_agent_process_os_read(identity.pid)
	if identity.start <= 0 do return .Gone if view.state == .Gone else .Unknown
	return bridge_agent_process_match(identity, view)
}

// ── Adapter ─────────────────────────────────────────────────────────────────

// Hosted_Intent is a process the Hub believes runs here, as the kind knows it (an app's session spec).
Hosted_Intent :: struct {
	key:        string,
	generation: int,
	pid:        i32, // the last pid the kind recorded, or 0
	identity:   Bridge_Agent_Process_Identity, // the full OS identity when the kind recorded one (wins over pid)
}

// Hosted_Exit is how a process ended. lost: nobody observed it (it died while the bridge or the daemon
// was away); code_set is false then.
Hosted_Exit :: struct {
	code:     int,
	code_set: bool,
	lost:     bool,
}

Hosted_Health :: enum {
	Unknown, // could not tell: a probe timed out. Never treated as Dead on its own.
	Alive,
	Dead,
}

// Hosted_Adapter is what a kind implements (docs/hosted-processes.md).
//   hub_intents: what the Hub wants running. Temp. `roster` is the complete roster the pass decides
//                from, for a kind whose intents are only meaningful next to it.
//   on_adopt:    rebuild the kind's runtime state for a live process found after a restart.
//                Idempotent: a periodic pass adopts what is already adopted. false: the kind cannot
//                own it (it is reported as an orphan and left running).
//   on_exited:   report an exit to the Hub, once. generation -1 means "the run the kind has now"
//                (an exit event carries no generation). Returns whether it reported, and for which run.
//   health:      the kind's own readiness probe for a live process.
//   claim:       optional. Taken by a pass before it acts on a key, released after; false means the
//                key is busy (a start or stop of it is in flight) and is decided next pass. It must
//                never block: the pass holds the kind's lock, and a start holds the kind's own lock
//                before it takes the kind lock.
//   strict_exit: an exit nobody observed is reported only on proof that the process is gone. A
//                record on a replaced daemon and an unreadable identity are kept and asked again.
//   defer_exit:  optional. true: this exit belongs to another owner inside the kind (an ACP child's
//                recovery): the pass neither reports it nor closes the daemon entry, and keeps the
//                record. That owner reports it and drops the record (hosted_forget_run).
Hosted_Adapter :: struct {
	kind:          string,
	data:          rawptr,
	hub_intents:   proc(a: ^Hosted_Adapter, roster: []Hosted_Roster_Entry) -> []Hosted_Intent,
	on_adopt:      proc(a: ^Hosted_Adapter, key: string, generation: int, pid: i32) -> bool,
	on_exited:     proc(a: ^Hosted_Adapter, key: string, generation: int, exit: Hosted_Exit) -> (reported: bool, generation_reported: int),
	health:        proc(a: ^Hosted_Adapter, key: string) -> Hosted_Health,
	claim:         proc(a: ^Hosted_Adapter, key: string) -> (handle: rawptr, ok: bool),
	release:       proc(a: ^Hosted_Adapter, handle: rawptr),
	defer_exit:    proc(a: ^Hosted_Adapter, key: string, generation: int) -> bool,
	unknown_grace: time.Duration, // how long Unknown is tolerated before a forced restart
	strict_exit:   bool,
}

// Hosted_Env is where the core runs: the data directory of the ledger and the daemon.
Hosted_Env :: struct {
	data_dir: string,
	daemon:   Hosted_Daemon,
}

// ── Spawn ───────────────────────────────────────────────────────────────────

// Hosted_Spawn is one start. `ready` runs after any old entry under the key was closed and before the
// ledger is written: what must hold for the new process (a port the old one let go of). A code from it
// refuses the start.
Hosted_Spawn :: struct {
	key:         string,
	generation:  int,
	spec_digest: string,
	request:     ^Pty_Host_Spawn_Request, // meta is set here (merged into the kind's own meta object)
	ready:       proc(data: rawptr) -> string,
	ready_data:  rawptr,
	launch:      string, // the kind's launch record, stored with the ledger record
	// replace_live: a live entry of the same generation is closed and replaced instead of answered.
	// For a kind whose start has already rotated what the old process runs with (an agent's token).
	replace_live:    bool,
	// optional out: the daemon's generation of a pipe child (heap clone). Set only by a kind that needs
	// it (ACP): the spawn then goes through Hosted_Daemon.spawn_pipe.
	pipe_generation: ^string,
}

// hosted_spawn is the single spawn path. reused: the daemon already ran this very generation, so
// nothing was started and its pid is returned (a start the Hub sent again).
//
// An older daemon without a roster gets the blind close every start used to make; the start still
// goes ahead, as before this core.
//
// It runs in two sections under the kind's lock (hosted_kind_lock), so a reconcile pass never acts on
// a roster read before a spawn: (1) roster read and close of the old entry, (2) ledger write, spawn,
// ledger update. `ready` runs between them, unlocked: it may wait seconds for a port, and a pass in
// that gap sees the key closed and the previous run's record, which it decides correctly (the old run
// is gone, or still dying and left alone).
hosted_spawn :: proc(env: ^Hosted_Env, a: ^Hosted_Adapter, spec: Hosted_Spawn) -> (pid: i32, reused: bool, code: string) {
	if !hosted_key_valid(spec.key) || spec.request == nil do return 0, false, "invalid_payload"
	lock := hosted_kind_lock(a.kind)
	{
		sync.mutex_guard(lock)
		daemon_id, reachable := env.daemon.identity(env.daemon.data)
		if !reachable do return 0, false, "pty_host_unreachable"
		roster, listed := env.daemon.list(env.daemon.data)
		held := !listed // unknown: close blindly
		for e in roster {
			if e.key != spec.key do continue
			if e.alive && e.has_meta && e.kind == a.kind && e.generation == spec.generation && !spec.replace_live {
				record := Hosted_Record{a.kind, spec.key, spec.generation, spec.spec_digest, hosted_identity_of(e.pid), daemon_id, .Running, spec.launch}
				if previous, had := hosted_ledger_get(env.data_dir, a.kind, spec.key); had && spec.launch == "" do record.launch = previous.launch
				_ = hosted_ledger_save(env.data_dir, record)
				return e.pid, true, ""
			}
			held = true // an exited tombstone, an older generation, or an entry spawned without meta
			break
		}
		// A surviving daemon keeps an exited entry for an hour, and one without REQ-VOICE-2 refuses to
		// spawn over it; a live one is the run this start replaces. Its exit reaches the kind through the
		// daemon's ChildExited or the next pass, under ITS generation.
		if held do _ = env.daemon.close(env.daemon.data, spec.key)
	}
	if spec.ready != nil {
		if refused := spec.ready(spec.ready_data); refused != "" do return 0, false, refused
	}
	sync.mutex_guard(lock)
	daemon_id, reachable := env.daemon.identity(env.daemon.data) // the daemon may have been replaced meanwhile
	if !reachable do return 0, false, "pty_host_unreachable"
	previous, had_previous := hosted_ledger_get(env.data_dir, a.kind, spec.key) // temp; given back on a collision
	record := Hosted_Record{a.kind, spec.key, spec.generation, spec.spec_digest, {}, daemon_id, .Spawning, spec.launch}
	if !hosted_ledger_save(env.data_dir, record) do return 0, false, "storage_failed"
	meta := hosted_meta_merge(a.kind, spec.generation, spec.spec_digest, spec.request.meta_json if spec.request.has_meta else "")
	defer delete(meta)
	previous_meta, previous_has := spec.request.meta_json, spec.request.has_meta
	spec.request.meta_json, spec.request.has_meta = meta, meta != ""
	defer spec.request.meta_json, spec.request.has_meta = previous_meta, previous_has
	spawned: bool
	pipe_generation: string
	daemon_spawn := env.daemon.spawn_pipe if spec.pipe_generation != nil && env.daemon.spawn_pipe != nil else env.daemon.spawn
	pid, pipe_generation, spawned = daemon_spawn(env.daemon.data, spec.request^)
	if !spawned {
		// The daemon refuses ("already exists") while a child under the key still runs: a duplicate
		// start that raced this one through `ready`, or a survivor no pass has adopted yet. That started
		// nothing and ends by itself, so it is spawn_collision, which the Hub waits out without spending
		// a restart (REQ-HP-7). The roster says so, not the daemon's wording. The record this spawn
		// overwrote is the live process's, so it is given back.
		if hosted_key_live(env, spec.key) {
			if had_previous {
				_ = hosted_ledger_save(env.data_dir, previous)
			} else {
				hosted_ledger_delete(env.data_dir, a.kind, spec.key)
			}
			return 0, false, contracts.bridge_log_code_name(.spawn_collision)
		}
		hosted_ledger_delete(env.data_dir, a.kind, spec.key)
		return 0, false, "spawn_failed"
	}
	if spec.pipe_generation != nil do spec.pipe_generation^ = strings.clone(pipe_generation)
	record.state, record.identity = .Running, hosted_identity_of(pid)
	_ = hosted_ledger_save(env.data_dir, record)
	return pid, false, ""
}

// hosted_key_live reports whether the daemon's roster holds a running child under key. An unreadable
// roster is not proof of one: the refusal stays a genuine spawn failure.
@(private = "file")
hosted_key_live :: proc(env: ^Hosted_Env, key: string) -> bool {
	roster, listed := env.daemon.list(env.daemon.data)
	if !listed do return false
	for e in roster do if e.key == key do return e.alive
	return false
}

// ── Reconcile ───────────────────────────────────────────────────────────────

Hosted_Action :: enum {
	Keep,            // nothing can be decided now; asked again next pass
	Adopt,           // alive: the kind takes it back
	Report_Exited,   // gone: the kind reports it (and the daemon's tombstone is closed when `close`)
	Close_Tombstone, // an exited entry of this kind nobody owns
	Orphan,          // alive, but no record or intent owns it, or it lives outside the daemon: left alone, logged
	Forget,          // a record of a spawn that never happened
}

Hosted_Decision :: struct {
	action:     Hosted_Action,
	key:        string,
	generation: int,
	pid:        i32,
	exit:       Hosted_Exit,
	close:      bool,
}

@(private = "file")
hosted_roster_find :: proc(roster: []Hosted_Roster_Entry, key, kind: string) -> (Hosted_Roster_Entry, bool) {
	for e in roster {
		if e.key != key do continue
		if e.has_meta && e.kind != kind do return {}, false // another kind's process under the same id
		return e, true
	}
	return {}, false
}

// hosted_decide is the reconcile table. It is pure: the caller supplies a complete roster, the current
// daemon id ("" when unknown), the kind's ledger and Hub intents, and an identity probe.
//
//   roster alive                                   -> Adopt (the roster's generation wins: the daemon is the truth)
//   roster exited                                  -> Report_Exited with the daemon's code, then close the tombstone
//   absent, a Spawning record no intent confirms   -> Forget: that spawn never happened
//   absent, the record names another daemon        -> Report_Exited (lost): that daemon and its children are gone
//   absent, same or unknown daemon:
//       OS identity Gone (or never recorded)      -> Report_Exited (lost)
//       OS identity Alive                          -> Orphan: alive outside the daemon; never reported
//       OS identity unreadable                     -> Keep
//   no record or intent, roster row of this kind   -> Close_Tombstone (exited) or Orphan (alive)
//
// A key known only from an intent (a session from before the ledger) is decided like a Running record
// with no daemon and the intent's identity (or pid).
//
// strict (Hosted_Adapter.strict_exit) narrows the two "absent" rows to proof: a record on another
// daemon is probed like any other, and an identity that cannot be read is Keep even without a start
// time. Only Gone reports.
hosted_decide :: proc(kind, daemon_id: string, roster: []Hosted_Roster_Entry, records: []Hosted_Record, intents: []Hosted_Intent, probe: Hosted_Identity_Probe = hosted_identity_probe, strict := false) -> []Hosted_Decision {
	out := make([dynamic]Hosted_Decision, context.temp_allocator)
	seen := make(map[string]bool, allocator = context.temp_allocator)
	intended :: proc(intents: []Hosted_Intent, key: string) -> bool {
		for i in intents do if i.key == key do return true
		return false
	}
	for r in records {
		seen[r.key] = true
		e, found := hosted_roster_find(roster, r.key, kind)
		append(&out, hosted_decide_one(daemon_id, r, intended(intents, r.key), e, found, probe, strict))
	}
	for i in intents {
		if seen[i.key] do continue
		seen[i.key] = true
		identity := i.identity if i.identity.pid > 0 else Bridge_Agent_Process_Identity{pid = i.pid}
		r := Hosted_Record{kind = kind, key = i.key, generation = i.generation, identity = identity, state = .Running}
		e, found := hosted_roster_find(roster, i.key, kind)
		append(&out, hosted_decide_one(daemon_id, r, true, e, found, probe, strict))
	}
	for e in roster {
		if seen[e.key] || !e.has_meta || e.kind != kind do continue
		seen[e.key] = true
		append(&out, Hosted_Decision{action = .Orphan if e.alive else .Close_Tombstone, key = e.key, generation = e.generation, pid = e.pid})
	}
	return out[:]
}

@(private = "file")
hosted_decide_one :: proc(daemon_id: string, r: Hosted_Record, has_intent: bool, e: Hosted_Roster_Entry, found: bool, probe: Hosted_Identity_Probe, strict: bool) -> (d: Hosted_Decision) {
	d = {key = r.key, generation = r.generation, pid = r.identity.pid}
	if found && e.alive {
		d.action, d.pid = .Adopt, e.pid
		if e.has_meta do d.generation = e.generation
		return
	}
	unspawned := r.state == .Spawning && !has_intent
	if found {
		if unspawned {
			d.action, d.close = .Forget, true
			return
		}
		d.action, d.close = .Report_Exited, true
		d.exit = {code = int(e.exit_code), code_set = e.has_exit_code}
		if e.has_meta do d.generation = e.generation
		return
	}
	if unspawned {
		d.action = .Forget
		return
	}
	other_daemon := r.daemon_id != "" && daemon_id != "" && r.daemon_id != daemon_id
	if !other_daemon || strict {
		switch probe(r.identity) {
		case .Alive:
			d.action = .Orphan
			return
		case .Unknown:
			if strict || (r.identity.pid > 0 && r.identity.start > 0) {
				d.action = .Keep
				return
			}
		case .Gone:
		}
	}
	d.action, d.exit = .Report_Exited, {lost = true}
	return
}

Hosted_Pass :: struct {
	adopted, exited, closed, orphans, forgotten, kept: int,
}

// hosted_reconcile_pass runs the table for one kind and acts on it. ok=false when the daemon or its
// roster could not be read: then nothing was touched, because without a complete roster a live
// process and a dead one look the same.
//
// The whole pass, roster read to last action, holds the kind's lock: a spawn landing between the read
// and an action would otherwise be judged by a roster that predates it, and a restart over a tombstone
// would be closed as the tombstone (hosted_spawn).
hosted_reconcile_pass :: proc(env: ^Hosted_Env, a: ^Hosted_Adapter, probe: Hosted_Identity_Probe = hosted_identity_probe) -> (pass: Hosted_Pass, ok: bool) {
	sync.mutex_guard(hosted_kind_lock(a.kind))
	daemon_id, reachable := env.daemon.identity(env.daemon.data)
	if !reachable do return {}, false
	roster, listed := env.daemon.list(env.daemon.data)
	if !listed do return {}, false
	records := hosted_ledger_load(env.data_dir, a.kind)
	intents := a.hub_intents(a, roster)
	for d in hosted_decide(a.kind, daemon_id, roster, records, intents, probe, a.strict_exit) {
		handle: rawptr
		if a.claim != nil && d.action != .Keep && d.action != .Orphan {
			claimed: bool
			if handle, claimed = a.claim(a, d.key); !claimed {
				pass.kept += 1 // a start or stop of it is in flight: next pass
				continue
			}
		}
		defer if handle != nil && a.release != nil do a.release(a, handle)
		switch d.action {
		case .Adopt:
			if !a.on_adopt(a, d.key, d.generation, d.pid) {
				fmt.println("hosted: orphan left running —", a.kind, d.key, "pid", d.pid, "has no owner here")
				pass.orphans += 1
				continue
			}
			record, had := hosted_ledger_get(env.data_dir, a.kind, d.key)
			if !had do record = {kind = a.kind, key = d.key}
			record.generation, record.state = d.generation, .Running
			if record.identity.pid != d.pid || record.identity.start <= 0 do record.identity = hosted_identity_of(d.pid)
			if daemon_id != "" do record.daemon_id = daemon_id
			_ = hosted_ledger_save(env.data_dir, record)
			pass.adopted += 1
		case .Report_Exited:
			if a.defer_exit != nil && a.defer_exit(a, d.key, d.generation) {
				pass.kept += 1 // its owner decides: no report, the entry and the record stay
				continue
			}
			if reported, _ := a.on_exited(a, d.key, d.generation, d.exit); reported {
				pass.exited += 1
				fmt.println("hosted: reported exit —", a.kind, d.key, "generation", d.generation, "lost" if d.exit.lost else "")
			}
			hosted_ledger_delete(env.data_dir, a.kind, d.key)
			hosted_health_forget(a.kind, d.key)
			if d.close && env.daemon.close(env.daemon.data, d.key) do pass.closed += 1
		case .Close_Tombstone:
			if env.daemon.close(env.daemon.data, d.key) do pass.closed += 1
		case .Orphan:
			fmt.println("hosted: orphan left running —", a.kind, d.key, "pid", d.pid)
			pass.orphans += 1
		case .Forget:
			hosted_ledger_delete(env.data_dir, a.kind, d.key)
			if d.close do _ = env.daemon.close(env.daemon.data, d.key)
			pass.forgotten += 1
		case .Keep:
			pass.kept += 1
		}
	}
	hosted_daemon_seen(daemon_id)
	return pass, true
}

// hosted_exited is the exit path outside a pass (the daemon's ChildExited, the sweep, a refused kill):
// the kind reports, and the record of that run is dropped. A record of a NEWER generation (a restart
// that already wrote its own) is kept. Under the kind's lock, so the record read and its removal cannot
// straddle a spawn's ledger write.
hosted_exited :: proc(data_dir: string, a: ^Hosted_Adapter, key: string, exit: Hosted_Exit) -> bool {
	sync.mutex_guard(hosted_kind_lock(a.kind))
	reported, generation := a.on_exited(a, key, -1, exit)
	if !reported do return false
	hosted_health_forget(a.kind, key)
	if r, found := hosted_ledger_get(data_dir, a.kind, key); found && r.generation <= generation {
		hosted_ledger_delete(data_dir, a.kind, key)
	}
	return true
}

// hosted_forget_run drops the record of a run whose exit the kind already reported on its own path
// (an agent's ChildExited, a confirmed stop). A record of a newer generation stays. Under the kind's
// lock, like hosted_exited; the caller may hold the kind's own per-key lock (taken before the kind lock).
hosted_forget_run :: proc(data_dir, kind, key: string, generation: int) {
	sync.mutex_guard(hosted_kind_lock(kind))
	hosted_health_forget(kind, key)
	if r, found := hosted_ledger_get(data_dir, kind, key); found && r.generation <= generation {
		hosted_ledger_delete(data_dir, kind, key)
	}
}

// ── Kind lock ───────────────────────────────────────────────────────────────

@(private = "file")
hosted_kind_locks_mu: sync.Mutex
@(private = "file")
hosted_kind_locks: map[string]^sync.Mutex // one per kind: bounded by the adapters compiled in

// hosted_kind_lock serialises everything that reads the daemon and then acts on one kind's processes:
// hosted_spawn's two sections, a whole hosted_reconcile_pass and hosted_exited. Not reentrant: an
// adapter callback must never call back into those. Lock order: kind lock, then the kind's own leaf
// locks (the session map, the exit queue). A kind's per-key lock that its start holds across
// hosted_spawn (an agent's lifecycle lock) comes BEFORE the kind lock; a pass reaches it only
// through Hosted_Adapter.claim, which must not block.
hosted_kind_lock :: proc(kind: string) -> ^sync.Mutex {
	sync.mutex_guard(&hosted_kind_locks_mu)
	heap := runtime.default_allocator()
	if hosted_kind_locks == nil do hosted_kind_locks = make(map[string]^sync.Mutex, allocator = heap)
	if lock, found := hosted_kind_locks[kind]; found do return lock
	lock := new(sync.Mutex, heap)
	hosted_kind_locks[strings.clone(kind, heap)] = lock
	return lock
}

// ── Daemon identity watch ───────────────────────────────────────────────────

@(private = "file")
hosted_daemon_mu: sync.Mutex
@(private = "file")
hosted_daemon_last: string // process heap; the daemon id the last complete pass saw

@(private = "file")
hosted_daemon_seen :: proc(daemon_id: string) {
	if daemon_id == "" do return
	sync.mutex_guard(&hosted_daemon_mu)
	if hosted_daemon_last == daemon_id do return
	delete(hosted_daemon_last, runtime.default_allocator())
	hosted_daemon_last = strings.clone(daemon_id, runtime.default_allocator())
}

// hosted_daemon_changed reports a daemon other than the one the last pass saw: every record on the old
// one must be re-decided. A daemon that cannot say who it is never counts as a change.
hosted_daemon_changed :: proc(daemon_id: string) -> bool {
	if daemon_id == "" do return false
	sync.mutex_guard(&hosted_daemon_mu)
	return hosted_daemon_last != "" && hosted_daemon_last != daemon_id
}

// ── Gate ────────────────────────────────────────────────────────────────────

@(private = "file")
hosted_gate_mu: sync.Mutex
@(private = "file")
hosted_gate_state: struct {
	reconciled:    bool,
	unreachable:   bool, // the last attempt found no daemon
	waiting:       bool,
	waiting_since: time.Tick,
}

// hosted_gate answers a start (or any command that must not act on an incomplete picture): "" once
// the first reconcile completed; otherwise it asks for one (`kick`, on a thread) and refuses with the
// retriable bridge_reconciling, or with pty_host_unreachable once the daemon stayed unreachable for
// `timeout`. It never blocks.
hosted_gate :: proc(kick: proc() = bridge_shell_session_reconcile_now, timeout := HOSTED_GATE_TIMEOUT) -> string {
	late: bool
	{
		sync.mutex_guard(&hosted_gate_mu)
		if hosted_gate_state.reconciled do return ""
		if !hosted_gate_state.waiting do hosted_gate_state.waiting, hosted_gate_state.waiting_since = true, time.tick_now()
		late = hosted_gate_state.unreachable && time.tick_since(hosted_gate_state.waiting_since) >= timeout
	}
	// One kick in flight at a time: a retry storm during a long reconcile starts one thread, not one per
	// refused request.
	if kick != nil {
		if _, won := sync.atomic_compare_exchange_strong(&hosted_gate_kicking, false, true); won {
			thread.run_with_data(transmute(rawptr)kick, proc(data: rawptr) {
				kick := transmute(proc())data
				kick()
				sync.atomic_store(&hosted_gate_kicking, false)
			})
		}
	}
	return "pty_host_unreachable" if late else "bridge_reconciling"
}

@(private = "file")
hosted_gate_kicking: bool

// hosted_gate_record is what a reconcile attempt tells the gate: completed opens it for good. Opening
// it releases the agent starts held while it was closed (agent_start_hold.odin).
hosted_gate_record :: proc(completed, unreachable: bool) {
	opened: bool
	{
		sync.mutex_guard(&hosted_gate_mu)
		opened = completed && !hosted_gate_state.reconciled
		if completed do hosted_gate_state.reconciled = true
		hosted_gate_state.unreachable = unreachable && !completed
	}
	if opened do agent_start_hold_release()
}

hosted_gate_open :: proc() -> bool {
	sync.mutex_guard(&hosted_gate_mu)
	return hosted_gate_state.reconciled
}

// hosted_gate_reset closes the gate as a fresh bridge process has it. Tests only.
hosted_gate_reset :: proc() {
	sync.mutex_guard(&hosted_gate_mu)
	hosted_gate_state = {}
	sync.mutex_guard(&hosted_daemon_mu)
	delete(hosted_daemon_last, runtime.default_allocator())
	hosted_daemon_last = ""
}

// ── Health ──────────────────────────────────────────────────────────────────

Hosted_Health_Verdict :: enum {
	Healthy,       // Alive
	Recheck,       // Unknown within grace: not Dead; asked again after a backoff
	Dead,          // Dead: the roster or the identity decides the exit, not health
	Force_Restart, // Unknown for longer than the grace period
}

Hosted_Health_Tracker :: struct {
	unknown:       bool,
	unknown_since: time.Tick,
	next_check:    time.Tick,
	backoff:       time.Duration,
	last:          Hosted_Health_Verdict,
	checked:       bool,
}

// hosted_health_due: whether a probe should run now. An Unknown process is probed again only after its
// backoff, so a stalled probe is not hammered.
hosted_health_due :: proc(tr: ^Hosted_Health_Tracker, now: time.Tick) -> bool {
	return !tr.checked || !tr.unknown || time.tick_diff(tr.next_check, now) >= 0
}

// hosted_health_step folds one observation into the tracker. grace <= 0: Unknown is never forced.
hosted_health_step :: proc(tr: ^Hosted_Health_Tracker, observed: Hosted_Health, now: time.Tick, grace: time.Duration) -> Hosted_Health_Verdict {
	tr.checked = true
	switch observed {
	case .Alive:
		tr.unknown, tr.backoff = false, 0
		tr.last = .Healthy
	case .Dead:
		tr.unknown, tr.backoff = false, 0
		tr.last = .Dead
	case .Unknown:
		if !tr.unknown do tr.unknown, tr.unknown_since, tr.backoff = true, now, 0
		tr.backoff = HOSTED_HEALTH_BACKOFF_MIN if tr.backoff == 0 else min(tr.backoff * 2, HOSTED_HEALTH_BACKOFF_MAX)
		tr.next_check = time.tick_add(now, tr.backoff)
		forced := grace > 0 && time.tick_diff(tr.unknown_since, now) >= grace
		tr.last = .Force_Restart if forced else .Recheck
	}
	return tr.last
}

@(private = "file")
hosted_health_mu: sync.Mutex
@(private = "file")
hosted_health_trackers: map[string]Hosted_Health_Tracker // "<kind>/<key>"; bounded by the live records

// hosted_health_check probes one process through its adapter, honouring the Unknown backoff: while it
// is not due, the previous verdict stands and the probe is not run.
hosted_health_check :: proc(a: ^Hosted_Adapter, key: string, now := time.Tick{}) -> Hosted_Health_Verdict {
	at := now if now != {} else time.tick_now()
	name := strings.concatenate({a.kind, "/", key}, context.temp_allocator)
	tracker: Hosted_Health_Tracker
	{
		sync.mutex_guard(&hosted_health_mu)
		tracker = hosted_health_trackers[name]
	}
	if !hosted_health_due(&tracker, at) do return tracker.last
	verdict := hosted_health_step(&tracker, a.health(a, key), at, a.unknown_grace)
	sync.mutex_guard(&hosted_health_mu)
	heap := runtime.default_allocator()
	if hosted_health_trackers == nil do hosted_health_trackers = make(map[string]Hosted_Health_Tracker, allocator = heap)
	if name in hosted_health_trackers {
		hosted_health_trackers[name] = tracker
	} else {
		hosted_health_trackers[strings.clone(name, heap)] = tracker
	}
	return verdict
}

// hosted_health_forget drops the tracker of a process that ended.
hosted_health_forget :: proc(kind, key: string) {
	name := strings.concatenate({kind, "/", key}, context.temp_allocator)
	sync.mutex_guard(&hosted_health_mu)
	if hosted_health_trackers == nil do return
	for stored in hosted_health_trackers {
		if stored != name do continue
		delete_key(&hosted_health_trackers, name)
		delete(stored, runtime.default_allocator())
		return
	}
}
