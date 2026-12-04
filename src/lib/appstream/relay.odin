package appstream

// The Hub side of app streams (contracts/app_stream.odin, docs/app-runs.md): a table of streams,
// each joining an origin end (the bridge with the remote-need listener) and a target end (the
// bridge running the service), keyed by (bridge, connection generation, that end's stream id).
// The generation keeps a reconnected bridge, whose stream ids start again, apart from what its
// previous connection left, and lets that connection's teardown end only its own streams.
//
// The relay never buffers data: each payload is forwarded to the other end at once, by the
// thread that read it (one reader per bridge connection, so each direction stays in order). It
// counts the bytes each end sent that the other has not yet credited and closes a stream that goes
// past its window, so what a misbehaving bridge can push through is bounded by the window too.
//
// Every open is authorized (same run and owner, a declared needs edge, the current generation of
// the service) before anything reaches the target bridge, and counted against the run's caps.

import "base:runtime"
import "core:strconv"
import "core:strings"
import "core:sync"
import budget "odin_test:lib/budget"
import contracts "odin_test:contracts"

// Authorize_Proc decides an open from `origin_bridge`. It returns the bridge that runs the
// service and the generation of that bridge's live connection, or a refusal (contracts
// APP_STREAM_REASON_*). It may read the database; the relay holds no lock while it runs.
Authorize_Proc :: proc(ctx: rawptr, origin_bridge, run_id, service: string, generation: i64) -> (target_bridge: string, target_connection: int, owner, refusal: string)
Send_Text_Proc :: proc(ctx: rawptr, bridge_id, text: string) -> bool
Send_Binary_Proc :: proc(ctx: rawptr, bridge_id: string, frame: []byte) -> bool

Relay_Stats :: struct {
	opened, refused, closed: int,
	window_exceeded:         int,
	max_unacked:             int, // largest count of one direction's bytes not yet credited
}

Relay :: struct {
	mu:            sync.Mutex,
	ends:          map[string]^Relay_Stream, // "<bridge>|<stream id>" of either end
	runs:          map[string]Run_Usage,
	next_id:       u64,
	ctx:           rawptr,
	authorize:     Authorize_Proc,
	send_text:     Send_Text_Proc,
	send_binary:   Send_Binary_Proc,
	window:        int, // per direction for a new stream
	run_streams:   int, // streams per run
	run_in_flight: int, // bytes a run's streams may reserve, 2 x window each
	stats:         Relay_Stats,
	bytes_budget:  ^budget.Resource,
	send_credit:   Send_Credit_Proc,
	credit:        Credit_State,
}

Run_Usage :: struct {
	streams, reserved: int,
}

@(private)
Relay_Stream :: struct {
	id:       u64,
	owner:    string,
	account:  ^budget.Account,
	withheld: [2]int, // validated credit waiting for bucket tokens
	pending:  [2]int, // granted credit waiting for the connection writer
	run_id:  string, // heap, like every string here
	bridge:  [2]string, // 0 origin, 1 target
	conn:    [2]int, // the generation of each bridge's connection
	sid:     [2]string,
	key:     [2]string,
	window:  int,
	unacked: [2]int, // bytes end i sent that the other end has not credited yet
	opened:  bool, // the target connected to the service
}

relay_init :: proc(r: ^Relay, ctx: rawptr, authorize: Authorize_Proc, send_text: Send_Text_Proc, send_binary: Send_Binary_Proc) {
	heap := runtime.heap_allocator()
	r.ends = make(map[string]^Relay_Stream, heap)
	r.runs = make(map[string]Run_Usage, heap)
	r.ctx, r.authorize, r.send_text, r.send_binary = ctx, authorize, send_text, send_binary
	r.window = contracts.APP_STREAM_WINDOW_BYTES
	r.run_streams = contracts.APP_STREAM_MAX_PER_RUN
	r.run_in_flight = contracts.APP_STREAM_RUN_IN_FLIGHT_BYTES
}

// relay_handle_text takes a control frame from `bridge_id` (the authenticated connection, never a
// value from the frame). It returns false for a frame that is not an app stream frame.
relay_handle_text :: proc(r: ^Relay, bridge_id: string, connection: int, text: string) -> bool {
	if !strings.has_prefix(text, `{"type":"app_stream_`) do return false
	frame, ok := contracts.app_stream_control_decode(text)
	if !ok do return true
	switch frame.type {
	case contracts.APP_STREAM_OPEN_FRAME:
		relay_open(r, bridge_id, connection, frame)
		return true
	case contracts.APP_STREAM_CONNECT_FRAME:
		return true // only the Hub sends it
	}
	key := end_key(bridge_id, connection, frame.stream_id, context.temp_allocator)
	if frame.type == contracts.APP_STREAM_WINDOW_FRAME && r.bytes_budget != nil {
		owner: string
		{
			sync.mutex_guard(&r.mu)
			if st := r.ends[key]; st != nil do owner = strings.clone(st.owner, context.temp_allocator)
		}
		if owner != "" do budget.account_put(budget.account_get(r.bytes_budget.registry, budget.owner(owner)))
	}
	notices := make([dynamic]Notice, context.temp_allocator)
	locked: {
		sync.mutex_guard(&r.mu)
		st := r.ends[key]
		if st == nil {
			// Never known here (an open that raced a reconnect of this bridge): the target end that
			// answers is told to stop, so it does not keep its service connection; an orphaned end
			// always sends opened first. Credits are never answered: after a graceful end (done) the
			// other end keeps crediting what it still writes to its program, and a close would cut
			// that off. Nor are eof and close, which would only bounce.
			if frame.type == contracts.APP_STREAM_OPENED_FRAME do append(&notices, notice(bridge_id, {type = contracts.APP_STREAM_CLOSE_FRAME, stream_id = frame.stream_id, reason = contracts.APP_STREAM_REASON_UNAVAILABLE}))
			break locked
		}
		i := 0 if st.key[0] == key else 1
		other := 1 - i
		forward := contracts.App_Stream_Control_Wire{type = frame.type, stream_id = st.sid[other]}
		switch frame.type {
		case contracts.APP_STREAM_OPENED_FRAME:
			if i != 1 || st.opened {
				relay_detach(r, st, contracts.APP_STREAM_REASON_PROTOCOL, &notices)
				break
			}
			st.opened = true
			forward.window = st.window
			append(&notices, notice(st.bridge[other], forward))
		case contracts.APP_STREAM_WINDOW_FRAME:
			if frame.bytes > st.unacked[other] || !st.opened {
				relay_detach(r, st, contracts.APP_STREAM_REASON_PROTOCOL, &notices)
				break
			}
			st.unacked[other] -= frame.bytes
			blocked := r.credit.waiting[st.account] > 0
			granted, _ := budget.reserve_account(r.bytes_budget, st.account, frame.bytes, defer_grant = blocked)
			if granted < frame.bytes {
				if st.withheld[other] == 0 {
					append(&r.credit.waiters, Credit_End{st, other})
					r.credit.waiting[st.account] += 1
					sync.cond_signal(&r.credit.wake)
				}
				st.withheld[other] += frame.bytes - granted
			}
			if granted > 0 {
				forward.bytes = granted
				n := notice(st.bridge[other], forward)
				n.connection = st.conn[other]
				append(&notices, n)
			}
		case contracts.APP_STREAM_EOF_FRAME:
			append(&notices, notice(st.bridge[other], forward))
		case contracts.APP_STREAM_CLOSE_FRAME:
			// The closing end knows; only the other one is told.
			forward.reason = frame.reason
			append(&notices, notice(st.bridge[other], forward))
			relay_remove(r, st)
			relay_free(st)
		}
	}
	relay_flush(r, notices[:], key)
	return true
}

// relay_handle_binary takes a data frame from `bridge_id`. It returns false for a binary frame of
// another kind.
relay_handle_binary :: proc(r: ^Relay, bridge_id: string, connection: int, frame: []byte) -> bool {
	if len(frame) < 1 || frame[0] != contracts.APP_STREAM_WIRE_KIND_DATA do return false
	sid, payload, ok := contracts.app_stream_data_decode(frame)
	if !ok do return true
	key := end_key(bridge_id, connection, sid, context.temp_allocator)
	notices := make([dynamic]Notice, context.temp_allocator)
	out: []byte
	to_bridge: string
	locked: {
		sync.mutex_guard(&r.mu)
		st := r.ends[key]
		if st == nil {
			append(&notices, notice(bridge_id, {type = contracts.APP_STREAM_CLOSE_FRAME, stream_id = sid, reason = contracts.APP_STREAM_REASON_UNAVAILABLE})) // data never follows a graceful end, so this is an orphan or an aborted stream
			break locked
		}
		i := 0 if st.key[0] == key else 1
		switch {
		case !st.opened:
			relay_detach(r, st, contracts.APP_STREAM_REASON_PROTOCOL, &notices)
		case st.unacked[i] + len(payload) > st.window:
			r.stats.window_exceeded += 1
			relay_detach(r, st, contracts.APP_STREAM_REASON_WINDOW_EXCEEDED, &notices)
		case:
			st.unacked[i] += len(payload)
			r.stats.max_unacked = max(r.stats.max_unacked, st.unacked[i])
			out = contracts.app_stream_data_encode(st.sid[1 - i], payload, context.temp_allocator)
			to_bridge = strings.clone(st.bridge[1 - i], context.temp_allocator)
		}
	}
	if out != nil && !r.send_binary(r.ctx, to_bridge, out) do relay_close_by_key(r, key, contracts.APP_STREAM_REASON_BRIDGE_OFFLINE)
	relay_flush(r, notices[:], "")
	return true
}

// relay_bridge_gone ends every stream with an end on a connection of a bridge that closed (that
// generation or an older one), and tells the other ends.
relay_bridge_gone :: proc(r: ^Relay, bridge_id: string, connection: int) {
	notices := make([dynamic]Notice, context.temp_allocator)
	{
		sync.mutex_guard(&r.mu)
		gone := make([dynamic]^Relay_Stream, context.temp_allocator)
		for _, st in r.ends {
			if !(st.bridge[0] == bridge_id && st.conn[0] <= connection) && !(st.bridge[1] == bridge_id && st.conn[1] <= connection) do continue
			already := false
			for g in gone do already ||= g == st
			if !already do append(&gone, st)
		}
		for st in gone {
			for i in 0 ..< 2 {
				if st.bridge[i] == bridge_id && st.conn[i] <= connection do continue
				append(&notices, notice(st.bridge[i], {type = contracts.APP_STREAM_CLOSE_FRAME, stream_id = st.sid[i], reason = contracts.APP_STREAM_REASON_BRIDGE_OFFLINE}))
			}
			relay_remove(r, st)
			relay_free(st)
		}
	}
	relay_flush(r, notices[:], "")
}

relay_stats :: proc(r: ^Relay) -> Relay_Stats {
	sync.mutex_guard(&r.mu)
	return r.stats
}

relay_count :: proc(r: ^Relay) -> int {
	sync.mutex_guard(&r.mu)
	return len(r.ends) / 2
}

relay_run_usage :: proc(r: ^Relay, run_id: string) -> Run_Usage {
	sync.mutex_guard(&r.mu)
	return r.runs[run_id]
}

// ── internals ───────────────────────────────────────────────────────────────

@(private)
relay_open :: proc(r: ^Relay, origin_bridge: string, origin_connection: int, frame: contracts.App_Stream_Control_Wire) {
	heap := runtime.heap_allocator()
	refuse :: proc(r: ^Relay, bridge, sid, reason: string) {
		{
			sync.mutex_guard(&r.mu)
			r.stats.refused += 1
		}
		_ = relay_send_control(r, bridge, {type = contracts.APP_STREAM_CLOSE_FRAME, stream_id = sid, reason = reason})
	}
	key := end_key(origin_bridge, origin_connection, frame.stream_id, context.temp_allocator)
	{
		sync.mutex_guard(&r.mu)
		if key in r.ends do return // a repeated open: the stream goes on as it is
	}
	target, target_connection, owner, refusal := r.authorize(r.ctx, origin_bridge, frame.run_id, frame.service, frame.generation)
	if refusal != "" {
		refuse(r, origin_bridge, frame.stream_id, refusal)
		return
	}
	if target == "" {
		refuse(r, origin_bridge, frame.stream_id, contracts.APP_STREAM_REASON_UNAVAILABLE)
		return
	}
	account: ^budget.Account
	if r.bytes_budget != nil do account = budget.account_get(r.bytes_budget.registry, budget.owner(owner))
	defer budget.account_put(account)
	cap_refusal := ""
	target_sid := ""
	window := 0
	{
		sync.mutex_guard(&r.mu)
		if key in r.ends do return
		usage := r.runs[frame.run_id]
		window = min(r.window, (r.run_in_flight - usage.reserved) / 2)
		// Leave a minimum window for each remaining slot when the run's byte budget can
		// support that many streams. The normal-sized windows cannot exhaust the byte
		// cap and bar smaller or latency-sensitive later transfers.
		floor := contracts.APP_STREAM_MIN_WINDOW_BYTES
		if r.run_streams > 0 && r.run_in_flight / 2 / r.run_streams >= floor {
			later := max(0, r.run_streams - usage.streams - 1) * floor
			window = min(window, (r.run_in_flight - usage.reserved) / 2 - later)
		}
		if usage.streams >= r.run_streams {
			cap_refusal = contracts.APP_STREAM_REASON_RUN_STREAMS_CAP
		} else if window < contracts.APP_STREAM_MIN_WINDOW_BYTES {
			cap_refusal = contracts.APP_STREAM_REASON_RUN_BYTES_CAP
		} else {
			r.next_id += 1
			buf: [24]byte
			st := new(Relay_Stream, heap)
			st.id = r.next_id
			st.owner = strings.clone(owner, heap)
			st.account = account
			account = nil // transferred to the live stream
			budget.debit_account(r.bytes_budget, st.account, f64(2 * window))
			st.run_id = strings.clone(frame.run_id, heap)
			st.bridge = {strings.clone(origin_bridge, heap), strings.clone(target, heap)}
			st.conn = {origin_connection, target_connection}
			st.sid = {strings.clone(frame.stream_id, heap), strings.concatenate({"h", strconv.write_uint(buf[:], r.next_id, 10)}, heap)}
			st.key = {end_key(st.bridge[0], st.conn[0], st.sid[0], heap), end_key(st.bridge[1], st.conn[1], st.sid[1], heap)}
			st.window = window
			r.ends[st.key[0]] = st
			r.ends[st.key[1]] = st
			if frame.run_id in r.runs do r.runs[frame.run_id] = {usage.streams + 1, usage.reserved + 2 * window}
			else do r.runs[strings.clone(frame.run_id, heap)] = {1, 2 * window}
			r.stats.opened += 1
			target_sid = strings.clone(st.sid[1], context.temp_allocator)
		}
	}
	if cap_refusal != "" {
		refuse(r, origin_bridge, frame.stream_id, cap_refusal)
		return
	}
	// The target dials only now; its own session decides the port.
	if !relay_send_control(r, target, {type = contracts.APP_STREAM_CONNECT_FRAME, stream_id = target_sid, run_id = frame.run_id, service = frame.service, generation = frame.generation, window = window}) {
		relay_close_by_key(r, key, contracts.APP_STREAM_REASON_BRIDGE_OFFLINE)
	}
}

// Notice is a control frame to send once r.mu is released: a send may wait on a slow
// connection, and nothing else of the relay must wait with it. Strings are temp.
@(private)
Notice :: struct {
	bridge: string,
	frame:  contracts.App_Stream_Control_Wire,
	connection: int, // nonzero for generation-bound credit
}

@(private)
notice :: proc(bridge: string, frame: contracts.App_Stream_Control_Wire) -> Notice {
	f := frame
	f.stream_id = strings.clone(frame.stream_id, context.temp_allocator)
	f.reason = strings.clone(frame.reason, context.temp_allocator)
	f.run_id = strings.clone(frame.run_id, context.temp_allocator)
	f.service = strings.clone(frame.service, context.temp_allocator)
	return {bridge = strings.clone(bridge, context.temp_allocator), frame = f}
}

// relay_detach ends a stream the relay gives up on; both ends are told why. r.mu is held.
@(private)
relay_detach :: proc(r: ^Relay, st: ^Relay_Stream, reason: string, notices: ^[dynamic]Notice) {
	for i in 0 ..< 2 do append(notices, notice(st.bridge[i], {type = contracts.APP_STREAM_CLOSE_FRAME, stream_id = st.sid[i], reason = reason}))
	relay_remove(r, st)
	relay_free(st)
}

// relay_flush sends notices in order. A forward that cannot reach its bridge ends the stream it
// belongs to (found again by `key`, the sender's end); a lost close needs nothing more.
@(private)
relay_flush :: proc(r: ^Relay, notices: []Notice, key: string) {
	for n in notices {
		sent: bool
		if n.connection != 0 && r.send_credit != nil {
			sent = r.send_credit(r.ctx, n.bridge, n.connection, contracts.app_stream_control_encode(n.frame, context.temp_allocator))
		} else {
			sent = relay_send_control(r, n.bridge, n.frame)
		}
		if sent || n.frame.type == contracts.APP_STREAM_CLOSE_FRAME || key == "" do continue
		relay_close_by_key(r, key, contracts.APP_STREAM_REASON_BRIDGE_OFFLINE)
	}
}

@(private)
relay_close_by_key :: proc(r: ^Relay, key, reason: string, stream_id: u64 = 0) {
	notices := make([dynamic]Notice, context.temp_allocator)
	{
		sync.mutex_guard(&r.mu)
		st := r.ends[key]
		if st == nil || (stream_id != 0 && st.id != stream_id) do return
		relay_detach(r, st, reason, &notices)
	}
	relay_flush(r, notices[:], "")
}

// relay_remove takes a stream out of the table and its run's usage. r.mu is held.
@(private)
relay_remove :: proc(r: ^Relay, st: ^Relay_Stream) {
	heap := runtime.heap_allocator()
	// A graceful close can beat the final credit from the other bridge, and a
	// reset need not return credit at all. Reconcile accepted payload bytes for
	// usage only, with no token debit, grant, or wire change at teardown.
	budget.record_usage_account(r.bytes_budget, st.account, st.unacked[0] + st.unacked[1])
	relay_remove_credit(r, st)
	for i in 0 ..< 2 do delete_key(&r.ends, st.key[i]) // the keys are st.key, freed with st
	if usage, found := r.runs[st.run_id]; found {
		usage.streams -= 1
		usage.reserved -= 2 * st.window
		if usage.streams <= 0 {
			k, _ := delete_key(&r.runs, st.run_id)
			delete(k, heap)
		} else {
			r.runs[st.run_id] = usage
		}
	}
	r.stats.closed += 1
}

@(private)
relay_free :: proc(st: ^Relay_Stream) {
	heap := runtime.heap_allocator()
	budget.account_put(st.account)
	delete(st.owner, heap)
	delete(st.run_id, heap)
	for i in 0 ..< 2 {
		delete(st.bridge[i], heap)
		delete(st.sid[i], heap)
		delete(st.key[i], heap)
	}
	free(st, heap)
}

@(private)
relay_send_control :: proc(r: ^Relay, bridge_id: string, frame: contracts.App_Stream_Control_Wire) -> bool {
	text := contracts.app_stream_control_encode(frame, context.temp_allocator)
	return r.send_text(r.ctx, bridge_id, text)
}

@(private)
end_key :: proc(bridge_id: string, connection: int, sid: string, allocator := context.allocator) -> string {
	buf: [24]byte
	return strings.concatenate({bridge_id, "|", strconv.write_int(buf[:], i64(connection), 10), "|", sid}, allocator)
}
