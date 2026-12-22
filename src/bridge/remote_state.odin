// Remote bridge state blob (C3.1, plan docs/plans/c3-remote-bridge-runtime-increments.md
// rev 3 §3.2). A remote bridge's disk is not kept between starts, so the files that
// make it the same bridge (credential pair and its rotation journal, identity key,
// epoch floor, provider profiles, local agent tokens, config) are saved to the
// Worker's state store (deploy/cloudflare, C2 rev 3 §2.3) and restored before anything
// reads config.
//
// Format: a small versioned archive (HRBS v1), not tar: regular files only, no links,
// devices, owners or long-name extensions to get wrong. Every entry is a path relative
// to one root ($HOME in the container) and must sit under an allowlisted prefix and
// outside the excluded classes, both when packed and when unpacked.
//
//   "HRBS" u8 version=1 | u32 count | count x ( u16 path_len, path, u32 size, bytes )
//   all integers little-endian
//
// Saves are serialised by one saver (§3.2): a trigger marks the state dirty; the saver
// snapshots at the start of each PUT, so concurrent triggers give increasing
// generations. PUT rules: a lost response resends the SAME bytes to the same
// generation (the Worker answers 200 repeated); 409 {current} adopts current+1 and
// retries once with a fresh snapshot; 5xx/transport errors get 3 attempts with backoff
// and then the state stays dirty and the saver retries on its own timer; 413 prunes
// the prunable classes and retries once.
package main

import "base:runtime"
import "core:encoding/endian"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:time"

REMOTE_STATE_MAGIC :: "HRBS"
REMOTE_STATE_VERSION :: u8(1)
REMOTE_STATE_WARN_BYTES :: 6 * 1024 * 1024
REMOTE_STATE_MAX_BYTES :: 8 * 1024 * 1024
REMOTE_STATE_MAX_FILE_BYTES :: 4 * 1024 * 1024
REMOTE_STATE_MAX_FILES :: 4096

// Allowlisted prefixes under the root. Everything the bridge persists lives in the
// heimdall config dir (config.toml, bridges/<scope>/ with the credential pair, its
// journal files, identity key and epoch floor) and the bridge data dir (provider
// profiles and secrets, local-tokens.jsonl, retry-journal-v1.json).
@(rodata)
REMOTE_STATE_PREFIXES := [?]string{".config/heimdall/", ".local/share/heimdall/bridge/"}

// Excluded classes (C0 change 10), by explicit location: ACP runtimes, extension
// bundles, usage caches, worktrees and probe outputs in the bridge data dir; and by
// suffix logs, temporaries, locks, sockets, pids and the hub-traffic pause marker (a
// drained process must not come back paused). Only these locations are excluded, so a
// file or namespace that merely has such a name elsewhere is still saved.
@(rodata)
REMOTE_STATE_EXCLUDED_PREFIXES := [?]string{
	".local/share/heimdall/bridge/acp/", ".local/share/heimdall/bridge/acp-runtimes/",
	".local/share/heimdall/bridge/usage/", ".local/share/heimdall/bridge/extensions/",
	".local/share/heimdall/bridge/worktrees/", ".local/share/heimdall/bridge/provider_models.json.probe-",
	".local/share/heimdall/bridge/recall-citations.db",
}
// Directories excluded wherever they are (as a directory, never a file name): logs,
// and the recall embedding cache and embedding model, which sit beside identity_key in
// .config/heimdall/bridges/<scope>/ and grow to tens of thousands of files
// (recall_embedding_cache.odin). Both are rebuilt on demand.
@(rodata)
REMOTE_STATE_EXCLUDED_DIR_NAMES := [?]string{"logs", "recall-embeddings", "embedding"}
// Runtime files excluded by name in any directory under .config/heimdall/ (the
// unscoped config dir and bridges/<scope>/ alike): a stale copy must not be restored.
@(rodata)
REMOTE_STATE_EXCLUDED_CONFIG_FILES := [?]string{"runtime-status.json", "ports.json"}
REMOTE_STATE_CONFIG_PREFIX :: ".config/heimdall/"
@(rodata)
REMOTE_STATE_EXCLUDED_SUFFIXES := [?]string{".log", ".tmp", ".lock", ".sock", ".pid", ".hub-paused-v1"}
// Prunable classes, dropped only when the blob is over the cap, and only in the bridge
// data dir: the retry journal (pending retry receipts) and the provider catalogue
// (rediscovered at connect). Nothing under .config/heimdall/ is ever pruned: the
// credential pair, identity key, epoch floor and their .previous copies stay.
REMOTE_STATE_PRUNE_PREFIX :: ".local/share/heimdall/bridge/"
@(rodata)
REMOTE_STATE_PRUNABLE_SUFFIXES := [?]string{"retry-journal-v1.json", "retry-journal-v1.json.initialized", "provider_models.json", "provider_catalog.json"}

Remote_State_Entry :: struct {
	path:  string,
	bytes: []byte,
}

// remote_state_path_allowed: a clean relative path under an allowlisted prefix and
// outside every excluded class. Used for packing AND unpacking (a blob is never trusted
// to name a path the packer would not have).
remote_state_path_allowed :: proc(rel: string) -> bool {
	if rel == "" || len(rel) > 1024 || strings.has_prefix(rel, "/") || strings.contains(rel, "\\") || strings.contains_rune(rel, 0) do return false
	under := false
	for p in REMOTE_STATE_PREFIXES do if strings.has_prefix(rel, p) && len(rel) > len(p) do under = true
	if !under do return false
	parts := strings.split(rel, "/", context.temp_allocator)
	for part, i in parts {
		if part == "" || part == "." || part == ".." do return false
		if i < len(parts) - 1 do for d in REMOTE_STATE_EXCLUDED_DIR_NAMES do if part == d do return false
	}
	if strings.has_prefix(rel, REMOTE_STATE_CONFIG_PREFIX) do for f in REMOTE_STATE_EXCLUDED_CONFIG_FILES do if parts[len(parts) - 1] == f do return false
	for p in REMOTE_STATE_EXCLUDED_PREFIXES do if strings.has_prefix(rel, p) do return false
	for s in REMOTE_STATE_EXCLUDED_SUFFIXES do if strings.has_suffix(rel, s) do return false
	return true
}

@(private = "file")
remote_state_prunable :: proc(rel: string) -> bool {
	if !strings.has_prefix(rel, REMOTE_STATE_PRUNE_PREFIX) do return false
	for s in REMOTE_STATE_PRUNABLE_SUFFIXES do if strings.has_suffix(rel, s) do return true
	return false
}

Remote_State_Pack_Info :: struct {
	files:   int,
	bytes:   int,
	pruned:  int,
	dropped: int, // bulk files left out to stay inside the caps (never essential ones)
	warned:  bool,
}

// Essential files: the identity and credential material directly in the config dir and
// in .config/heimdall/bridges/<scope>/ (credential pair, rotation journals, identity_key,
// epoch_floor and their .previous copies, config.toml). They are taken first, and a
// snapshot fails only if THEY do not fit; anything else is dropped (logged) instead.
REMOTE_STATE_ESSENTIAL_MAX_DEPTH :: 5 // slashes in .config/heimdall/bridges/<scope>/<file> = 4

remote_state_essential :: proc(rel: string) -> bool {
	return strings.has_prefix(rel, REMOTE_STATE_CONFIG_PREFIX) && strings.count(rel, "/") < REMOTE_STATE_ESSENTIAL_MAX_DEPTH
}

// The walk lists at most this many candidate files (bounds memory on a huge tree);
// beyond it only essential files are still listed.
REMOTE_STATE_WALK_MAX :: 4 * REMOTE_STATE_MAX_FILES

@(private = "file")
Remote_State_Candidate :: struct {
	rel, full: string,
	size:      int,
	essential: bool,
}

// remote_state_collect walks the allowlisted prefixes under root and returns the
// regular files to save (temp-allocated paths and contents), sorted by path. Symlinks
// are skipped. It lists first and reads after choosing, so:
//   - a file or directory that disappears during the walk (an inbox message, a rotation
//     journal removed after its publish) is skipped, never a failure;
//   - essential files are chosen first; bulk files are dropped (counted in
//     info.dropped) once the file or byte cap would be passed;
//   - ok=false only for an unreadable tree or essential files over the caps.
remote_state_collect :: proc(root: string, prune: bool) -> (entries: [dynamic]Remote_State_Entry, info: Remote_State_Pack_Info, ok: bool) {
	entries = make([dynamic]Remote_State_Entry, context.temp_allocator)
	cands := make([dynamic]Remote_State_Candidate, context.temp_allocator)
	for p in REMOTE_STATE_PREFIXES {
		dir, _ := filepath.join({root, p}, context.temp_allocator)
		if !os.exists(dir) do continue
		if !remote_state_walk(root, dir, &cands, &info, prune) do return entries, info, false
	}
	slice.sort_by(cands[:], proc(a, b: Remote_State_Candidate) -> bool {
		if a.essential != b.essential do return a.essential
		return a.rel < b.rel
	})
	total := 9 // header
	for c in cands {
		cost := 2 + len(c.rel) + 4 + c.size
		if len(entries) + 1 > REMOTE_STATE_MAX_FILES || total + cost > REMOTE_STATE_MAX_BYTES {
			if c.essential {
				fmt.eprintfln("bridge remote state: identity and credential files alone pass the caps at %s; not saved", c.rel)
				return entries, info, false
			}
			info.dropped += 1
			continue
		}
		bytes, rerr := os.read_entire_file(c.full, context.temp_allocator)
		if rerr != nil {
			if rerr == .Not_Exist do continue // removed since the listing
			return entries, info, false
		}
		append(&entries, Remote_State_Entry{path = c.rel, bytes = bytes})
		total += 2 + len(c.rel) + 4 + len(bytes)
		info.files += 1
	}
	if info.dropped > 0 do fmt.eprintfln("bridge remote state: %d bulk files left out to stay inside the caps (identity and credentials kept)", info.dropped)
	slice.sort_by(entries[:], proc(a, b: Remote_State_Entry) -> bool { return a.path < b.path })
	return entries, info, true
}

// Test seam: runs after each directory is listed, before its entries are examined
// (a test removes files there to race the walk). nil in production.
remote_state_walk_listed: proc(dir: string)

@(private = "file")
remote_state_walk :: proc(root, dir: string, out: ^[dynamic]Remote_State_Candidate, info: ^Remote_State_Pack_Info, prune: bool) -> bool {
	infos, err := os.read_all_directory_by_path(dir, context.temp_allocator)
	if err != nil do return err == .Not_Exist // a directory removed during the walk
	if remote_state_walk_listed != nil do remote_state_walk_listed(dir)
	for fi in infos {
		rel := strings.trim_prefix(fi.fullpath, root)
		rel = strings.trim_prefix(rel, "/")
		lst, lerr := os.lstat(fi.fullpath, context.temp_allocator)
		if lerr != nil {
			if lerr == .Not_Exist do continue // removed between the listing and lstat
			return false
		}
		#partial switch lst.type {
		case .Directory:
			// Excluded directories are skipped whole.
			if !remote_state_path_allowed(strings.concatenate({rel, "/x"}, context.temp_allocator)) do continue
			if !remote_state_walk(root, fi.fullpath, out, info, prune) do return false
		case .Regular:
			if !remote_state_path_allowed(rel) do continue
			if prune && remote_state_prunable(rel) {info.pruned += 1; continue}
			if lst.size > REMOTE_STATE_MAX_FILE_BYTES {
				fmt.eprintfln("bridge remote state: %s is larger than %d bytes; not saved", rel, REMOTE_STATE_MAX_FILE_BYTES)
				continue
			}
			essential := remote_state_essential(rel)
			if len(out^) >= REMOTE_STATE_WALK_MAX && !essential {info.dropped += 1; continue}
			append(out, Remote_State_Candidate{rel = rel, full = fi.fullpath, size = int(lst.size), essential = essential})
		}
	}
	return true
}

// remote_state_encode serialises entries (allocator: the result).
remote_state_encode :: proc(entries: []Remote_State_Entry, allocator := context.allocator) -> []byte {
	b := strings.builder_make(allocator)
	strings.write_string(&b, REMOTE_STATE_MAGIC)
	strings.write_byte(&b, REMOTE_STATE_VERSION)
	buf: [4]byte
	endian.put_u32(buf[:], .Little, u32(len(entries)))
	strings.write_bytes(&b, buf[:])
	for e in entries {
		endian.put_u16(buf[:2], .Little, u16(len(e.path)))
		strings.write_bytes(&b, buf[:2])
		strings.write_string(&b, e.path)
		endian.put_u32(buf[:], .Little, u32(len(e.bytes)))
		strings.write_bytes(&b, buf[:])
		strings.write_bytes(&b, e.bytes)
	}
	return b.buf[:]
}

// remote_state_decode parses and validates a blob (temp-allocated entries that slice
// into data). Any malformed, duplicate or disallowed entry rejects the whole blob.
remote_state_decode :: proc(data: []byte) -> (entries: []Remote_State_Entry, err: string) {
	if len(data) < 9 || string(data[:4]) != REMOTE_STATE_MAGIC do return nil, "not a remote state blob"
	if data[4] != REMOTE_STATE_VERSION do return nil, fmt.tprintf("unsupported remote state version %d", data[4])
	count, _ := endian.get_u32(data[5:9], .Little)
	if count > REMOTE_STATE_MAX_FILES do return nil, "too many entries"
	out := make([dynamic]Remote_State_Entry, 0, int(count), context.temp_allocator)
	seen := make(map[string]bool, int(count), context.temp_allocator)
	at := 9
	for _ in 0 ..< count {
		if at + 2 > len(data) do return nil, "truncated"
		plen, _ := endian.get_u16(data[at:at + 2], .Little)
		at += 2
		if at + int(plen) + 4 > len(data) do return nil, "truncated"
		path := string(data[at:at + int(plen)])
		at += int(plen)
		size, _ := endian.get_u32(data[at:at + 4], .Little)
		at += 4
		if size > REMOTE_STATE_MAX_FILE_BYTES || at + int(size) > len(data) do return nil, "truncated or oversized entry"
		if !remote_state_path_allowed(path) do return nil, fmt.tprintf("disallowed path in blob: %q", path)
		if path in seen do return nil, "duplicate path in blob"
		seen[path] = true
		append(&out, Remote_State_Entry{path = path, bytes = data[at:at + int(size)]})
		at += int(size)
	}
	if at != len(data) do return nil, "trailing bytes"
	return out[:], ""
}

// remote_state_unpack writes every entry under root (dirs 0700, files 0600, atomic).
remote_state_unpack :: proc(root: string, data: []byte) -> (files: int, err: string) {
	entries, derr := remote_state_decode(data)
	if derr != "" do return 0, derr
	for e in entries {
		path, _ := filepath.join({root, e.path}, context.temp_allocator)
		if !bridge_retry_atomic_write(path, e.bytes) do return files, fmt.tprintf("could not write %s", e.path)
		files += 1
	}
	return files, ""
}

// remote_state_pack builds the blob for root: warn over 6 MiB; over 8 MiB prune the
// prunable classes and try again; still over: refuse (ok=false, logged).
remote_state_pack :: proc(root: string, allocator := context.allocator, prune_first := false) -> (blob: []byte, info: Remote_State_Pack_Info, ok: bool) {
	if root == "" do return nil, {}, false
	for prune in ([]bool{false, true}) {
		if prune_first && !prune do continue
		entries, i, collected := remote_state_collect(root, prune)
		if !collected do return nil, i, false
		encoded := remote_state_encode(entries[:], context.temp_allocator)
		i.bytes = len(encoded)
		if len(encoded) > REMOTE_STATE_MAX_BYTES {
			fmt.eprintfln("bridge remote state: %d bytes is over the %d cap%s", len(encoded), REMOTE_STATE_MAX_BYTES, " (pruned)" if prune else "; pruning")
			if !prune do continue
			return nil, i, false
		}
		if len(encoded) > REMOTE_STATE_WARN_BYTES {
			i.warned = true
			fmt.eprintfln("bridge remote state: %d bytes is over %d (warning)", len(encoded), REMOTE_STATE_WARN_BYTES)
		}
		return slice.clone(encoded, allocator), i, true
	}
	return nil, {}, false
}

// ---- Restore decision (§3.2) -------------------------------------------------------

Remote_Restore_Action :: enum u8 {
	Unpack,         // 200: unpack the blob
	First_Boot,     // 404 no_state with the pairing values: enrol (C3.2)
	Report_Missing, // 404 without the pairing values: state that should exist is gone
	Report_Lost,    // 410 state_lost
	Retry,          // 5xx / transport: try again
	Fail,           // anything else (401 bad token, malformed)
}

remote_restore_action :: proc(status: int, has_pair_code: bool) -> Remote_Restore_Action {
	switch {
	case status == 200:
		return .Unpack
	case status == 404:
		return .First_Boot if has_pair_code else .Report_Missing
	case status == 410:
		return .Report_Lost
	case status == 0 || status >= 500:
		return .Retry
	}
	return .Fail
}

// remote_restore_is_fallback: the store served an older generation than the newest
// (X-Heimdall-Generation < Next-Generation - 1): the restored refresh token may be
// spent already (C2 rev 3 §2.3).
remote_restore_is_fallback :: proc(served, next: i64) -> bool {
	return served < next - 1
}

// ---- Saver (§3.2) ------------------------------------------------------------------

// Remote_State_Put performs one PUT /v1/c/<owner>/state/<gen> with body. Tests script
// it; production uses httpc (remote_mode.odin).
Remote_State_Put :: proc(ctx: rawptr, generation: i64, body: []byte, timeout_ms: int, cancel: ^bool) -> (status: int, resp: string, may_have_sent: bool, transport_ok: bool)
// Remote_State_Snapshot builds the blob to save (heap bytes owned by the saver).
Remote_State_Snapshot :: proc(ctx: rawptr, prune: bool) -> ([]byte, bool)
Remote_State_Sleep :: proc(ctx: rawptr, ms: int)

REMOTE_SAVE_ATTEMPT_BACKOFF_MS :: [3]int{500, 1000, 2000}
REMOTE_SAVE_RETRY_BACKOFF_MS :: [5]int{2_000, 4_000, 8_000, 16_000, 30_000}

Remote_State_Saver :: struct {
	save_mu:      sync.Mutex, // serialises saves (one PUT sequence at a time)
	mu:           sync.Mutex, // guards the fields below
	dirty_seq:    u64,        // bumped by every trigger
	saved_seq:    u64,        // the dirty_seq of the last snapshot that landed
	next_gen:     i64,        // the generation the next PUT uses
	put:          Remote_State_Put,
	put_ctx:      rawptr,
	snapshot:     Remote_State_Snapshot,
	snapshot_ctx: rawptr,
	sleep:        Remote_State_Sleep,
	sleep_ctx:    rawptr,
	wake:         sync.Sema, // posted by triggers and stop
	stopping:     bool,
	failures:     int,       // consecutive failed save rounds (timed-retry backoff index)
	cancel:       bool,      // atomic: abort the in-flight PUT sequence (drain takeover)
	now_ms:       proc() -> i64, // clock for deadlines (tests); nil = monotonic
	saves:        int,       // PUT sequences that landed (tests)
}

remote_state_saver_mark_dirty :: proc(s: ^Remote_State_Saver) {
	sync.mutex_lock(&s.mu)
	s.dirty_seq += 1
	sync.mutex_unlock(&s.mu)
	sync.sema_post(&s.wake)
}

remote_state_saver_dirty :: proc(s: ^Remote_State_Saver) -> bool {
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)
	return s.dirty_seq != s.saved_seq
}

Remote_Save_Result :: enum u8 {
	Saved,
	Clean,       // nothing to save
	Failed,      // still dirty (transport/5xx after the attempts, or refused)
	Snapshot_Failed,
}

@(private = "file")
remote_put_generation :: proc(resp: string, key: string) -> (i64, bool) {
	v, err := json.parse_string(resp, allocator = context.temp_allocator)
	if err != nil do return 0, false
	obj, ok := v.(json.Object)
	if !ok do return 0, false
	#partial switch g in obj[key] {
	case json.Integer:
		return i64(g), true
	case json.Float:
		return i64(g), f64(i64(g)) == f64(g)
	}
	return 0, false
}

REMOTE_SAVE_ATTEMPT_TIMEOUT_MS :: 20_000
REMOTE_SAVE_SLEEP_STEP_MS :: 50

@(private = "file")
saver_now :: proc(s: ^Remote_State_Saver) -> i64 {
	if s.now_ms != nil do return s.now_ms()
	return i64(time.duration_milliseconds(time.tick_diff({}, time.tick_now())))
}

// remote_state_save runs one save sequence (serialised). force saves even when clean
// (drain). budget_ms > 0 bounds the whole sequence: each PUT's timeout is the time
// left, no backoff runs past it, and it returns .Failed when the budget is spent.
// takeover (drain) aborts an in-flight sequence of the saver thread first.
remote_state_save :: proc(s: ^Remote_State_Saver, force := false, budget_ms := 0, takeover := false) -> Remote_Save_Result {
	// A final credential rejection (remote mode): nothing more is saved, ever.
	if sync.atomic_load(&bridge_remote_no_save) do return .Clean
	// The budget counts from here, so a takeover's wait for save_mu is inside it.
	started := saver_now(s)
	if takeover do sync.atomic_store(&s.cancel, true)
	sync.mutex_lock(&s.save_mu)
	defer sync.mutex_unlock(&s.save_mu)
	if takeover do sync.atomic_store(&s.cancel, false)
	if sync.atomic_load(&bridge_remote_no_save) do return .Clean
	left :: proc(s: ^Remote_State_Saver, started: i64, budget_ms: int) -> int {
		if budget_ms <= 0 do return REMOTE_SAVE_ATTEMPT_TIMEOUT_MS
		return budget_ms - int(saver_now(s) - started)
	}
	sync.mutex_lock(&s.mu)
	seq := s.dirty_seq
	clean := seq == s.saved_seq
	gen := s.next_gen
	sync.mutex_unlock(&s.mu)
	if clean && !force do return .Clean

	prune := false
	body, snap_ok := s.snapshot(s.snapshot_ctx, prune)
	if !snap_ok do return .Snapshot_Failed
	defer delete(body, runtime.heap_allocator())
	conflict_retried, prune_retried := false, false
	attempt := 0
	for {
		if sync.atomic_load(&s.cancel) do return .Failed
		remaining := left(s, started, budget_ms)
		if remaining < 200 do return .Failed
		status, resp, _, transport_ok := s.put(s.put_ctx, gen, body, min(remaining, REMOTE_SAVE_ATTEMPT_TIMEOUT_MS), &s.cancel)
		switch {
		case transport_ok && status == 200:
			landed, has := remote_put_generation(resp, "generation")
			if !has do landed = gen
			sync.mutex_lock(&s.mu)
			s.next_gen = landed + 1
			if s.saved_seq < seq do s.saved_seq = seq
			s.failures = 0
			s.saves += 1
			sync.mutex_unlock(&s.mu)
			return .Saved
		case transport_ok && status == 409 && !conflict_retried:
			// Another write landed at this generation (or ours did with other bytes):
			// adopt current+1 and save a fresh snapshot once.
			current, has := remote_put_generation(resp, "current")
			if !has do return .Failed
			conflict_retried = true
			gen = current + 1
			sync.mutex_lock(&s.mu)
			s.next_gen = gen
			seq = s.dirty_seq
			sync.mutex_unlock(&s.mu)
			delete(body, runtime.heap_allocator())
			body, snap_ok = s.snapshot(s.snapshot_ctx, prune)
			if !snap_ok {body = nil; return .Snapshot_Failed}
			attempt = 0
			continue
		case transport_ok && status == 413 && !prune_retried:
			prune_retried, prune = true, true
			delete(body, runtime.heap_allocator())
			body, snap_ok = s.snapshot(s.snapshot_ctx, prune)
			if !snap_ok {body = nil; return .Snapshot_Failed}
			continue
		case !transport_ok || status >= 500 || status == 0:
			// Lost response or server error: resend the SAME bytes to the same
			// generation; the Worker repeats a write it already has (200 repeated).
			if attempt < len(REMOTE_SAVE_ATTEMPT_BACKOFF_MS) && !sync.atomic_load(&s.cancel) {
				backoff := REMOTE_SAVE_ATTEMPT_BACKOFF_MS
				wait := backoff[attempt]
				if budget_ms > 0 {
					rem := left(s, started, budget_ms)
					if rem <= 200 do return .Failed
					wait = min(wait, rem / 4)
				}
				// In short steps, so a drain's takeover never waits out a whole backoff.
				for waited := 0; waited < wait && !sync.atomic_load(&s.cancel); waited += REMOTE_SAVE_SLEEP_STEP_MS {
					s.sleep(s.sleep_ctx, min(REMOTE_SAVE_SLEEP_STEP_MS, wait - waited))
				}
				attempt += 1
				continue
			}
			fmt.eprintfln("bridge remote state: save of generation %d failed after %d attempts (status %d); retrying on a timer", gen, attempt + 1, status)
			return .Failed
		case:
			fmt.eprintfln("bridge remote state: save of generation %d refused (status %d)", gen, status)
			return .Failed
		}
	}
}

// remote_state_saver_step is one iteration of the saver thread: save if dirty; after a
// failure wait the timed-retry backoff (2, 4, 8, 16, then every 30 s) and try again
// without waiting for a new trigger. Returns the wait before the next step (0 = wait
// for a trigger).
remote_state_saver_step :: proc(s: ^Remote_State_Saver) -> (result: Remote_Save_Result, wait_ms: int) {
	result = remote_state_save(s)
	if result == .Saved || result == .Clean do return result, 0
	sync.mutex_lock(&s.mu)
	backoff := REMOTE_SAVE_RETRY_BACKOFF_MS
	wait_ms = backoff[min(s.failures, len(backoff) - 1)]
	s.failures += 1
	sync.mutex_unlock(&s.mu)
	return result, wait_ms
}

// remote_state_saver_loop: the saver thread body (until stop).
remote_state_saver_loop :: proc(s: ^Remote_State_Saver) {
	for {
		sync.mutex_lock(&s.mu)
		stopping := s.stopping
		sync.mutex_unlock(&s.mu)
		if stopping do return
		_, wait_ms := remote_state_saver_step(s)
		if wait_ms > 0 {
			_ = sync.sema_wait_with_timeout(&s.wake, auto_cast (wait_ms * 1_000_000))
		} else {
			sync.sema_wait(&s.wake)
		}
		free_all(context.temp_allocator)
	}
}

remote_state_saver_stop :: proc(s: ^Remote_State_Saver) {
	sync.mutex_lock(&s.mu)
	s.stopping = true
	sync.mutex_unlock(&s.mu)
	sync.sema_post(&s.wake)
}
