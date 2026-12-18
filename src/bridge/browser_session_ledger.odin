package main

// The browser session ledger (REQ-HP-5, docs/shared-browser.md "Bridge restart"): which tab of the
// shared browser each session has, who owns the session and who holds its control, kept on disk so a
// bridge that restarts takes its sessions back instead of leaving their tabs unowned (and, worse,
// drivable by agents through the CDP proxy, whose control gate knew only the live sessions).
//
//   record     every live session with a tab, except desktop sessions (their pages are the desktop
//              app's webviews, and the gate already refuses any desktop page it does not know). A new
//              tab is written as soon as it exists (the worker flushes after Target.createTarget);
//              holder changes and ends are written after the next hub drain.
//   restore    at start, before the CDP proxy serves (browser_ledger_init, main.odin), every recorded
//              tab becomes PENDING. browser_agent_command_check refuses gated agent input to a pending
//              tab, whatever its holder was: the gate fails closed until the tab is decided.
//   reconcile  on Hub connect (browser_ledger_reconcile): Target.getTargets on the session's browser.
//              A pending tab that still exists is re-adopted as a session attached to that tab, owner,
//              instance and holder restored; it stays pending until the session opened. One that cannot
//              be re-adopted (the bridge has another owner now, no free slot) is closed when it is a tab
//              Heimdall opened, and let go when it is an agent's own shared tab. One that is gone is
//              dropped. A browser that cannot be read (slow, foreign, or absent while its daemon entry
//              lives), or an enrolled owner that cannot be read, leaves its entries pending, and the
//              reconcile tries again: nothing is closed on partial evidence.
//
// A restored viewer holder means a person had the tab: it stays until a viewer attaches again (then
// the usual rule applies: the last viewer leaving hands control back) or, when nobody comes back, for
// BROWSER_RESTORED_VIEWER_GRACE.
//
// Lock order: browser_ledger_write_mu, then browser_mu. Every *_locked proc runs under browser_mu.

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import contracts "odin_test:contracts"
import httpc "odin_test:lib/httpc"

BROWSER_LEDGER_FILE :: "browser-sessions.json"
BROWSER_RESTORED_VIEWER_GRACE :: 2 * time.Minute
// The reconcile retries a browser it could not read with this backoff, for about ten minutes; a later
// Hub connect starts it again. Pending tabs stay refused in between.
BROWSER_LEDGER_RETRY_MIN :: 1 * time.Second
BROWSER_LEDGER_RETRY_MAX :: 30 * time.Second
BROWSER_LEDGER_RETRY_ATTEMPTS :: 30

// Browser_Ledger_Entry is one session as the ledger records it. Strings are heap-owned in
// browser_ledger_pending, temp in snapshots.
Browser_Ledger_Entry :: struct {
	session_id, target, owner, instance: string,
	run_count:                           int,
	holder_kind, holder_id:              string,
	adopted, agent_opened:               bool,
	profile:                             string, // "" = the bridge's own profile and port
	port:                                u16,
}

@(private = "file")
Browser_Ledger_File :: struct {
	version:  int,
	sessions: []Browser_Ledger_Entry,
}

// Under browser_mu.
@(private = "file")
browser_ledger_path: string // heap; "" = no ledger (tests that do not set one, or no data dir)
@(private = "file")
browser_ledger_pending: [dynamic]Browser_Ledger_Entry // tabs of a previous bridge process not yet decided
@(private = "file")
browser_ledger_dirty: bool

@(private = "file")
browser_ledger_write_mu: sync.Mutex
@(private = "file")
browser_ledger_reconciling: bool // atomic: one reconcile thread at a time

// ── Lifecycle ───────────────────────────────────────────────────────────────

// browser_ledger_init points the ledger at <data_dir>/hosted/browser-sessions.json and makes every
// tab it records pending. Runs at bridge start, before the CDP proxy serves agents. path "" disables
// the ledger (tests).
browser_ledger_init :: proc(path: string) {
	heap := runtime.heap_allocator()
	entries: []Browser_Ledger_Entry
	// A ledger that exists but cannot be read is set aside, not overwritten, and logged as an error:
	// the previous run's tabs are then unknown and pass the control gate as before the ledger
	// (docs/shared-browser.md "Bridge restart"). Refusing every tab instead would block agents' own
	// tabs with nothing that could ever tell them apart again.
	if path != "" && os.exists(path) {
		raw, read_err := os.read_entire_file(path, context.temp_allocator)
		file: Browser_Ledger_File
		parse_err: json.Unmarshal_Error
		if read_err == nil do parse_err = json.unmarshal(raw, &file, allocator = context.temp_allocator)
		if read_err == nil && parse_err == nil {
			entries = file.sessions
		} else {
			aside := fmt.tprintf("%s.unreadable-%d", path, time.time_to_unix(time.now()))
			moved := os.rename(path, aside) == nil
			fmt.eprintfln("bridge browser: ERROR: the session ledger %s is unreadable (%v %v); the previous run's session tabs are not protected from agents. %s",
				path, read_err, parse_err, fmt.tprintf("Kept as %s.", aside) if moved else "It could not be moved aside.")
		}
	}
	sync.mutex_guard(&browser_mu)
	browser_ledger_reset_locked()
	browser_ledger_path = strings.clone(path, heap) if path != "" else ""
	if browser_ledger_pending.allocator.procedure == nil do browser_ledger_pending = make([dynamic]Browser_Ledger_Entry, heap)
	for e in entries {
		if !contracts.browser_session_id_valid(e.session_id) || !stream_cdp_target_valid(e.target) do continue
		if browser_ledger_pending_find_locked(e.session_id) >= 0 do continue
		if len(browser_ledger_pending) >= contracts.BROWSER_MAX_SESSIONS_PER_BRIDGE do break
		append(&browser_ledger_pending, browser_ledger_entry_clone(e, heap))
	}
	if n := len(browser_ledger_pending); n > 0 {
		fmt.eprintfln("bridge browser: %d session tab(s) of the previous bridge process are refused to agents until they are taken back", n)
	}
}

// browser_ledger_init_default is browser_ledger_init on the bridge's data directory.
browser_ledger_init_default :: proc() {
	data_dir := bridge_shell_data_dir()
	defer delete(data_dir)
	browser_ledger_init(strings.concatenate({strings.trim_right(data_dir, "/"), "/hosted/", BROWSER_LEDGER_FILE}, context.temp_allocator))
}

// browser_ledger_reset forgets the ledger (no path, nothing pending). Tests.
browser_ledger_reset :: proc() {
	sync.mutex_guard(&browser_mu)
	browser_ledger_reset_locked()
}

@(private = "file")
browser_ledger_reset_locked :: proc() {
	heap := runtime.heap_allocator()
	for e in browser_ledger_pending do browser_ledger_entry_free(e, heap)
	clear(&browser_ledger_pending)
	delete(browser_ledger_path, heap)
	browser_ledger_path = ""
	browser_ledger_dirty = false
}

@(private = "file")
browser_ledger_entry_clone :: proc(e: Browser_Ledger_Entry, allocator: runtime.Allocator) -> Browser_Ledger_Entry {
	c := e
	c.session_id = strings.clone(e.session_id, allocator)
	c.target = strings.clone(e.target, allocator)
	c.owner = strings.clone(e.owner, allocator)
	c.instance = strings.clone(e.instance, allocator)
	c.holder_kind = strings.clone(e.holder_kind, allocator)
	c.holder_id = strings.clone(e.holder_id, allocator)
	c.profile = strings.clone(e.profile, allocator)
	return c
}

@(private = "file")
browser_ledger_entry_free :: proc(e: Browser_Ledger_Entry, allocator: runtime.Allocator) {
	delete(e.session_id, allocator)
	delete(e.target, allocator)
	delete(e.owner, allocator)
	delete(e.instance, allocator)
	delete(e.holder_kind, allocator)
	delete(e.holder_id, allocator)
	delete(e.profile, allocator)
}

@(private = "file")
browser_ledger_pending_find_locked :: proc(session_id: string) -> int {
	for e, i in browser_ledger_pending do if e.session_id == session_id do return i
	return -1
}

// ── Questions the rest of the browser asks ──────────────────────────────────

// browser_ledger_pending_target_locked: whether target is the tab of a previous bridge's session not
// yet decided. The control gate refuses gated agent input to it.
browser_ledger_pending_target_locked :: proc(target: string) -> bool {
	if target == "" do return false
	for e in browser_ledger_pending do if e.target == target do return true
	return false
}

browser_ledger_pending_count_locked :: proc() -> int {
	return len(browser_ledger_pending)
}

browser_ledger_mark_dirty_locked :: proc() {
	browser_ledger_dirty = true
}

// browser_ledger_session_opened_locked: a session has its tab and is about to announce itself. A
// restored one is decided: its pending entry goes in the same critical section, so the gate turns from
// the entry to the session's holder with nothing in between.
browser_ledger_session_opened_locked :: proc(s: ^Browser_Session) {
	browser_ledger_dirty = true
	if !s.restored do return
	if i := browser_ledger_pending_find_locked(s.id); i >= 0 {
		browser_ledger_entry_free(browser_ledger_pending[i], runtime.heap_allocator())
		ordered_remove(&browser_ledger_pending, i)
	}
}

// browser_ledger_session_ended_locked: off the ledger at the next flush. A restored session that ended
// before it opened leaves its pending entry for the reconcile to decide again (fail closed).
browser_ledger_session_ended_locked :: proc(s: ^Browser_Session) {
	browser_ledger_dirty = true
}

// ── Writing ─────────────────────────────────────────────────────────────────

// browser_ledger_flush writes the ledger: every live session with a tab (desktop ones excepted) and
// every entry still pending. only_dirty: skip when nothing changed since the last write.
browser_ledger_flush :: proc(only_dirty := false) {
	sync.mutex_guard(&browser_ledger_write_mu)
	path: string
	entries := make([dynamic]Browser_Ledger_Entry, context.temp_allocator)
	{
		sync.mutex_guard(&browser_mu)
		if browser_ledger_path == "" || only_dirty && !browser_ledger_dirty do return
		browser_ledger_dirty = false
		path = strings.clone(browser_ledger_path, context.temp_allocator)
		for s in browser_sessions {
			if s == nil || s.desktop || s.ended || s.end_reason != "" || s.target == "" do continue
			// A restored session not open yet is still in the pending list.
			if s.restored && !s.opened do continue
			append(&entries, browser_ledger_entry_clone(Browser_Ledger_Entry {
				session_id = s.id, target = s.target, owner = s.owner, instance = s.instance, run_count = s.run_count,
				holder_kind = s.control.holder.kind, holder_id = s.control.holder.id,
				adopted = s.adopted, agent_opened = s.agent_opened, profile = s.profile, port = s.port,
			}, context.temp_allocator))
		}
		for e in browser_ledger_pending do append(&entries, browser_ledger_entry_clone(e, context.temp_allocator))
	}
	bytes, err := json.marshal(Browser_Ledger_File{1, entries[:]}, allocator = context.temp_allocator)
	if err != nil || !bridge_retry_atomic_write(path, bytes) {
		fmt.eprintln("bridge browser: could not write the session ledger:", path)
		sync.mutex_guard(&browser_mu)
		browser_ledger_dirty = true // tried again after the next drain
	}
}

// ── Reconcile ───────────────────────────────────────────────────────────────

// browser_ledger_reconcile_kick_locked starts the reconcile on a thread when tabs are pending and no
// reconcile runs.
browser_ledger_reconcile_kick_locked :: proc() {
	if len(browser_ledger_pending) == 0 do return
	if _, won := sync.atomic_compare_exchange_strong(&browser_ledger_reconciling, false, true); !won do return
	worker := thread.create_and_start(proc() {
		context.allocator = runtime.heap_allocator()
		backoff := BROWSER_LEDGER_RETRY_MIN
		for _ in 0 ..< BROWSER_LEDGER_RETRY_ATTEMPTS {
			done, pass := browser_ledger_reconcile()
			if pass != {} do fmt.eprintln("bridge browser: session ledger pass —", pass)
			free_all(context.temp_allocator)
			if done do break
			time.sleep(backoff)
			backoff = min(backoff * 2, BROWSER_LEDGER_RETRY_MAX)
		}
		sync.atomic_store(&browser_ledger_reconciling, false)
	}, self_cleanup = true)
	if worker == nil do sync.atomic_store(&browser_ledger_reconciling, false)
}

Browser_Ledger_Pass :: struct {
	restored, closed, released, gone, kept: int,
}

// browser_ledger_reconcile decides every pending tab it can (see the file comment). done: nothing is
// pending any more (a re-adopted tab counts once its session opened). Temp strings only.
browser_ledger_reconcile :: proc(start: Browser_Session_Start = browser_session_start_worker, owner := bridge_enrolled_owner_user_id) -> (done: bool, pass: Browser_Ledger_Pass) {
	entries: []Browser_Ledger_Entry
	{
		sync.mutex_guard(&browser_mu)
		list := make([dynamic]Browser_Ledger_Entry, context.temp_allocator)
		for e in browser_ledger_pending do append(&list, browser_ledger_entry_clone(e, context.temp_allocator))
		entries = list[:]
	}
	if len(entries) == 0 do return true, pass
	enrolled := owner(bridge_config.daemon_id)
	decided := make(map[string]bool, allocator = context.temp_allocator) // endpoints already read this pass
	for first in entries {
		endpoint := fmt.tprintf("%s\x00%d", first.profile, first.port)
		if decided[endpoint] do continue
		decided[endpoint] = true
		profile, port := browser_ledger_endpoint(first)
		conn, state := browser_ledger_connect(profile, port)
		switch state {
		case .Verified:
			targets, listed := stream_cdp_tabs(&conn)
			if !listed {
				httpc.websocket_close(&conn)
				for e in entries do if e.profile == first.profile && e.port == first.port do pass.kept += 1
				continue
			}
			for e in entries {
				if e.profile != first.profile || e.port != first.port do continue
				exists := false
				for tab in targets do if tab.id == e.target do exists = true
				if !exists {
					browser_ledger_resolve(e.session_id)
					pass.gone += 1
					continue
				}
				// The enrolled owner could not be read (a keystore not readable yet, an enrollment not
				// committed): that proves nothing about who owns the tab. Keep it pending, refused to
				// agents, and ask again; only a known, different owner lets a tab go below.
				if enrolled == "" {
					pass.kept += 1
					continue
				}
				if browser_ledger_restore(e, enrolled, start) {
					pass.restored += 1
					continue
				}
				// Nobody here can own it any more. A tab Heimdall opened is closed: nothing would ever
				// close it otherwise. An agent's own shared tab is the agent's: let go, left open.
				if e.adopted {
					fmt.eprintln("bridge browser: a shared agent tab of the previous bridge process is let go")
					pass.released += 1
				} else if browser_ledger_close_tab(&conn, e.target) {
					fmt.eprintln("bridge browser: closed a session tab the previous bridge process left behind")
					pass.closed += 1
				} else {
					pass.kept += 1
					continue // still pending: refused to agents, closed on a later try
				}
				browser_ledger_resolve(e.session_id)
			}
			httpc.websocket_close(&conn)
		case .Absent:
			// Nothing answers on the browser's ports. Its tabs are gone with it once the daemon says no
			// browser of this profile lives either; otherwise it may be starting: ask again later.
			alive, known := browser_hosted_alive(hosted_daemon_provider(), profile)
			gone := known && !alive
			for e in entries {
				if e.profile != first.profile || e.port != first.port do continue
				if gone {
					browser_ledger_resolve(e.session_id)
					pass.gone += 1
				} else {
					pass.kept += 1
				}
			}
		case .Foreign, .Unknown:
			for e in entries do if e.profile == first.profile && e.port == first.port do pass.kept += 1
		}
	}
	browser_ledger_flush()
	sync.mutex_guard(&browser_mu)
	return len(browser_ledger_pending) == 0, pass
}

// The browser endpoint of an entry: the session's own, or the bridge's profile and private port.
@(private = "file")
browser_ledger_endpoint :: proc(e: Browser_Ledger_Entry) -> (profile: string, port: u16) {
	if e.profile != "" do return e.profile, e.port
	profile = bridge_browser_profile_dir(bridge_config.data_dir, bridge_config.daemon_id)
	agent_port := stream_profile_port(profile, bridge_config.browser_cdp_port)
	return profile, browser_private_port(profile, agent_port)
}

// The browser on its port, or on the port its profile reports (browser_ensure uses either).
@(private = "file")
browser_ledger_connect :: proc(profile: string, port: u16) -> (httpc.WebSocket, Stream_Identity) {
	if profile == "" || port == 0 do return {}, .Absent
	conn, state := stream_cdp_verified(port, profile, BROWSER_SLOW_PROBE_MS)
	if state != .Absent do return conn, state
	if active := stream_cdp_profile_port(profile); active != 0 && active != port && active != browser_proxy_bound_port() {
		return stream_cdp_verified(active, profile, BROWSER_SLOW_PROBE_MS)
	}
	return {}, .Absent
}

@(private = "file")
browser_ledger_close_tab :: proc(conn: ^httpc.WebSocket, target: string) -> bool {
	if !stream_cdp_command(conn, 41, "", "Target.closeTarget", struct {targetId: string}{target}) do return false
	_, ok := stream_cdp_wait(conn, 41)
	return ok
}

// browser_ledger_resolve drops a pending entry: its tab is gone, closed or let go.
@(private = "file")
browser_ledger_resolve :: proc(session_id: string) {
	sync.mutex_guard(&browser_mu)
	if i := browser_ledger_pending_find_locked(session_id); i >= 0 {
		browser_ledger_entry_free(browser_ledger_pending[i], runtime.heap_allocator())
		ordered_remove(&browser_ledger_pending, i)
		browser_ledger_dirty = true
	}
}

// browser_ledger_restore re-adopts a pending tab as a session. true: a session for it runs (started
// now, or already starting); the entry stays pending until it opened. false: nobody here can own it
// (enrolled is a known owner, never "": the caller keeps entries pending while it is unknown).
@(private = "file")
browser_ledger_restore :: proc(e: Browser_Ledger_Entry, enrolled: string, start: Browser_Session_Start) -> bool {
	if e.owner != enrolled do return false
	heap := runtime.heap_allocator()
	sync.mutex_guard(&browser_mu)
	if browser_find_locked(e.session_id) != nil do return true // a restore in flight, or one ending: decided next pass
	for &slot in browser_sessions {
		if slot != nil do continue
		s := new(Browser_Session, heap)
		s.id, s.owner, s.instance = strings.clone(e.session_id, heap), strings.clone(e.owner, heap), strings.clone(e.instance, heap)
		s.commands = make([dynamic]Browser_Command, heap)
		s.results = make([dynamic]contracts.Browser_Command_Result, heap)
		s.state.session_id = s.id
		s.target = strings.clone(e.target, heap)
		s.restored, s.adopted, s.agent_opened, s.run_count = true, e.adopted, e.agent_opened, e.run_count
		if e.profile != "" do s.profile, s.port, s.endpoint_owned = strings.clone(e.profile, heap), e.port, true
		browser_control_init(&s.control)
		switch e.holder_kind {
		case contracts.BROWSER_HOLDER_VIEWER:
			_ = browser_control_set_locked(s, {contracts.BROWSER_HOLDER_VIEWER, e.holder_id})
			s.restored_viewer_until = time.tick_add(time.tick_now(), BROWSER_RESTORED_VIEWER_GRACE)
		case contracts.BROWSER_HOLDER_AGENT:
			_ = browser_control_set_locked(s, {contracts.BROWSER_HOLDER_AGENT, e.holder_id})
		}
		s.worker = start(s)
		if s.worker == nil {
			browser_session_free(s)
			return true // decided again next pass; still pending
		}
		slot = s
		fmt.eprintln("bridge browser: taking back a session tab of the previous bridge process")
		return true
	}
	return false
}
