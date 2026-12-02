package main

// App streams on this bridge (docs/app-runs.md, "Streams between machines"; lib/appstream):
// connections to a remote-need listener (app_registry.odin) go to the Hub as streams, and streams
// the Hub opens toward a service of a run here are dialed on loopback to that process's own port,
// taken from its session, never from the Hub.
//
// The runtime loop hands in the Hub's frames (app_streams_hub_text, app_streams_hub_binary), sends
// the queued ones (app_streams_drain) and ends every stream when its connection ends. Between
// connections a listener's connection is reset at once instead of waiting for the Hub.

import "core:fmt"
import "core:net"
import "core:sync"
import "core:time"
import contracts "odin_test:contracts"
import appstream "odin_test:lib/appstream"
import ws "odin_test:lib/ws"

// One drain turn: well under what one loop turn reads, for the reason in the REQ-VOICE-6 note.
APP_STREAMS_DRAIN_BUDGET_BYTES :: 128 * 1024
// While streams carried bytes this recently the runtime loop keeps its busy cadence (1 ms), so a
// request and its answer do not each wait for an idle sleep. An idle connection pool does not.
APP_STREAMS_ACTIVE_WINDOW :: 2 * time.Second

@(private = "file")
app_streams_once: sync.Once
@(private = "file")
app_streams_endpoints: appstream.Endpoints
@(private = "file")
app_streams_last_active: time.Tick // under app_streams_active_mutex
@(private = "file")
app_streams_active_mutex: sync.Mutex

app_streams :: proc() -> ^appstream.Endpoints {
	sync.once_do(&app_streams_once, proc() {
		appstream.endpoints_init(&app_streams_endpoints, app_streams_dial, nil)
	})
	return &app_streams_endpoints
}

// app_streams_dial connects a stream to the running process `service` of `run_id` on this bridge,
// at the generation the Hub authorized.
@(private = "file")
app_streams_dial :: proc(ctx: rawptr, run_id, service: string, generation: i64) -> (net.TCP_Socket, string) {
	port, reason := app_local_service_port(run_id, service, generation)
	if reason != "" do return 0, reason
	socket, ok := bridge_preview_dial_loopback(port) // loopback only
	if !ok do return 0, contracts.APP_STREAM_REASON_CONNECT_FAILED
	return socket, ""
}

// Shared with the speech adapter. Only this bridge's running app session can
// supply the port, never the Hub's endpoint projection.
app_local_service_port :: proc(run_id, service: string, generation: i64) -> (int, string) {
	if run_id == "" || service == "" || generation <= 0 do return 0, contracts.APP_STREAM_REASON_SERVICE_GONE
	port := 0
	stale := false
	{
		m := &bridge_shell_session_map
		sync.mutex_guard(&m.mu)
		for _, s in m.sessions {
			if s.kind != .App || s.app.script || s.app.run_id != run_id || s.app.process != service || s.status != .Running || s.server_port <= 0 do continue
			// The Hub authorized this generation (its run_seq + 1): a process that restarted since
			// is refused, never reached in its predecessor's place.
			if i64(s.run_seq) + 1 != generation {
				stale = true
				continue
			}
			port = s.server_port
			break
		}
	}
	if port == 0 do return 0, contracts.APP_STREAM_REASON_STALE_GENERATION if stale else contracts.APP_STREAM_REASON_SERVICE_GONE
	return port, ""
}

// app_streams_open_from_listener takes a connection accepted on the listener for `service` of
// `run_id`. The generation is the one this bridge's registry holds; the Hub refuses any other.
app_streams_open_from_listener :: proc(client: net.TCP_Socket, run_id, service: string) {
	entry, found := app_registry_lookup(run_id, service)
	if !found || !entry.ready {
		fmt.printfln("bridge app: connection to %s of run %s refused: the service is not ready", service, run_id)
		appstream.reset_close(client)
		return
	}
	app_streams_touch()
	_ = appstream.endpoints_open_origin(app_streams(), client, run_id, service, entry.generation)
}

app_streams_hub_text :: proc(text: string) -> bool {
	if !appstream.endpoints_handle_text(app_streams(), text) do return false
	app_streams_touch()
	return true
}

app_streams_hub_binary :: proc(frame: []byte) -> bool {
	if !appstream.endpoints_handle_binary(app_streams(), frame) do return false
	app_streams_touch()
	return true
}

// app_streams_drain sends one budget of queued frames; it reports whether the loop should stay busy.
app_streams_drain :: proc(conn: ^ws.Connection, wake_enabled := false) -> bool {
	more := appstream.endpoints_drain(app_streams(), APP_STREAMS_DRAIN_BUDGET_BYTES, proc(ctx: rawptr, binary: bool, bytes: []byte) -> bool {
		conn := (^ws.Connection)(ctx)
		app_streams_touch()
		return ws.send_binary(conn, bytes) if binary else ws.send_text(conn, string(bytes))
	}, conn)
	if wake_enabled do return more
	sync.mutex_guard(&app_streams_active_mutex)
	return more || (app_streams_last_active != {} && time.tick_since(app_streams_last_active) < APP_STREAMS_ACTIVE_WINDOW)
}

// app_streams_connected lets listener connections become streams over the new Hub connection.
// Without one they are reset at once (docs/app-runs.md, "When the Hub is away").
app_streams_connected :: proc() {
	appstream.endpoints_hub_connected(app_streams())
}

// app_streams_disconnected ends every stream, the Hub forgot them with the connection, and resets
// new listener connections until the next one.
app_streams_disconnected :: proc() {
	appstream.endpoints_abort_all(app_streams(), contracts.APP_STREAM_REASON_HUB_DISCONNECTED)
}

@(private = "file")
app_streams_touch :: proc() {
	sync.mutex_guard(&app_streams_active_mutex)
	app_streams_last_active = time.tick_now()
}
