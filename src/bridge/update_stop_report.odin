package main

// F5 fix A: report each agent a bridge update stopped as a confirmed stop.
//
// A bridge update (Hub-pushed bridge_update, or a forced auto-update) stops the
// PTY host and with it every agent it hosts, then restarts the bridge. Before
// this, the Hub never learned those processes had stopped: the restarted bridge
// had no record of them, so a later wake or start saw an unconfirmed liveness
// and refused (the 13.5 h bot outage).
//
// Now the update path:
//   1. lists the PTY host's live agents with the generation this bridge launched
//      them under (run_count, launch_epoch) BEFORE stopping it;
//   2. stops the PTY host (unchanged). If that fails the update is aborted and
//      nothing is reported: the agents may still be running;
//   3. keeps only the agents whose recorded process is verifiably gone (OS
//      identity, the same check the post-restart probe uses), and writes one
//      report per agent to a durable outbox under <data_dir>/update_stop_outbox.
//
// The Hub runtime loop drains the outbox on every tick (the update runs on a
// command worker, so the loop keeps sending while the update hands off), and a
// restarted bridge reloads it before its first connect. A file is removed only
// after its frame was written to the Hub socket: delivery is at-least-once. A
// duplicate is harmless because the Hub fences the report by run_count and
// launch_epoch and ignores one for an instance already confirmed stopped. An
// older Hub refuses the unknown frame type (protocol_error), which the bridge
// only logs; the file is still removed, so nothing is resent forever.

import json "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import contracts "odin_test:contracts"
import ws "odin_test:lib/ws"

// One agent the update stopped. Strings are owned by the containing list.
Bridge_Update_Stopped_Agent :: struct {
	agent_instance_id: string `json:"agent_instance_id"`,
	launch_epoch:      string `json:"launch_epoch"`,
	run_count:         int    `json:"run_count"`,
	pid:               i32    `json:"pid"`,
}

// Undeliverable reports (the instance was deleted, the Hub DB reset) must not
// be resent for the life of the machine.
BRIDGE_UPDATE_STOP_OUTBOX_MAX_AGE_MS :: i64(24 * 60 * 60 * 1000)

Bridge_Update_Stop_Envelope :: struct {
	enqueued_at_ms: i64    `json:"enqueued_at_ms"`,
	event:          string `json:"event"`,
}

// Set when the outbox may hold reports; the runtime loop reads it every tick
// and touches the disk only when it is set.
bridge_update_stop_outbox_pending: bool
// Serializes drains, so two threads never send the same file twice in a row.
bridge_update_stop_outbox_mu: sync.Mutex

bridge_update_stopped_agents_delete :: proc(agents: [dynamic]Bridge_Update_Stopped_Agent) {
	for a in agents {
		delete(a.agent_instance_id)
		if a.launch_epoch != "" do delete(a.launch_epoch) // "" may be a literal
	}
	delete(agents)
}

// bridge_update_stop_candidates lists the PTY host's live agents together with
// the generation this bridge recorded for each. An agent without a recorded
// generation (run_count 0) cannot be fenced on the Hub and is left out.
bridge_update_stop_candidates :: proc(
	socket: string,
	list: proc(socket: string) -> (Pty_Host_Reply, bool) = bridge_pty_host_list,
	run_count_of: proc(id: string) -> int = bridge_agent_instance_run_count,
	launch_epoch_of: proc(id: string) -> string = bridge_agent_instance_launch_epoch,
) -> [dynamic]Bridge_Update_Stopped_Agent {
	out := make([dynamic]Bridge_Update_Stopped_Agent)
	reply, ok := list(socket)
	if !ok do return out
	defer pty_host_reply_delete(reply)
	for a in reply.agents {
		if !a.alive || strings.trim_space(a.instance_id) == "" do continue
		run := run_count_of(a.instance_id)
		if run <= 0 do continue
		append(&out, Bridge_Update_Stopped_Agent{
			agent_instance_id = strings.clone(a.instance_id),
			launch_epoch      = launch_epoch_of(a.instance_id),
			run_count         = run,
			pid               = a.pid,
		})
	}
	return out
}

// bridge_update_stop_confirm keeps, in place, only the candidates whose recorded
// process is verifiably gone after the PTY host stopped, and sets each one's pid
// to that recorded process. Unknown or still-alive processes are not reported:
// the Hub must never be told a process stopped that may still run.
bridge_update_stop_confirm :: proc(
	agents: ^[dynamic]Bridge_Update_Stopped_Agent,
	observe: proc(id: string, run_count: int, reap: bool) -> (Bridge_Agent_Process_State, i32, bool) = bridge_agent_process_after_roster_loss,
) {
	i := 0
	for i < len(agents) {
		a := &agents[i]
		state, pid, _ := observe(a.agent_instance_id, a.run_count, false)
		if state == .Gone && pid > 0 {
			a.pid = pid
			i += 1
			continue
		}
		fmt.println("bridge update: not reporting", a.agent_instance_id, "as stopped: its process could not be verified gone")
		delete(a.agent_instance_id)
		if a.launch_epoch != "" do delete(a.launch_epoch)
		ordered_remove(agents, i)
	}
}

// The wire form of one report; the Hub unmarshals it as Bridge_Update_Stop_Report.
Bridge_Update_Stop_Frame :: struct {
	type:              string `json:"type"`,
	agent_instance_id: string `json:"agent_instance_id"`,
	launch_epoch:      string `json:"launch_epoch"`,
	run_count:         int    `json:"run_count"`,
	pid:               i32    `json:"pid"`,
	reason:            string `json:"reason"`,
}

// bridge_update_stop_frame_json marshals the report frame (caller owns it;
// "" if it cannot be marshalled).
bridge_update_stop_frame_json :: proc(a: Bridge_Update_Stopped_Agent) -> string {
	frame := Bridge_Update_Stop_Frame{
		type              = contracts.BRIDGE_AGENT_UPDATE_STOPPED_FRAME_TYPE,
		agent_instance_id = a.agent_instance_id,
		launch_epoch      = a.launch_epoch,
		run_count         = a.run_count,
		pid               = a.pid,
		reason            = contracts.BRIDGE_UPDATE_STOPPED_REASON,
	}
	data, err := json.marshal(frame)
	if err != nil do return ""
	return string(data)
}

// Caller owns the result.
bridge_update_stop_outbox_dir :: proc(data_dir: string) -> string {
	return strings.concatenate({strings.trim_right(data_dir, "/"), "/update_stop_outbox"})
}

// bridge_update_stop_outbox_write persists one report per agent, keyed by
// (instance, run_count) so a repeated write for the same generation overwrites.
// Returns how many were written. A failed write is logged: that report then
// lives only until the bridge restarts.
bridge_update_stop_outbox_write :: proc(data_dir: string, agents: []Bridge_Update_Stopped_Agent, now_ms: i64) -> int {
	if strings.trim_space(data_dir) == "" || len(agents) == 0 do return 0
	dir := bridge_update_stop_outbox_dir(data_dir)
	defer delete(dir)
	_ = bridge_make_directory_all(dir)
	written := 0
	for a in agents {
		frame := bridge_update_stop_frame_json(a)
		defer delete(frame)
		if frame == "" do continue
		payload, merr := json.marshal(Bridge_Update_Stop_Envelope{enqueued_at_ms = now_ms, event = frame}, allocator = context.temp_allocator)
		if merr != nil do continue
		// The shell outbox's name sanitizer: an instance id is wire data and must
		// not be able to name a file outside the outbox.
		name := bridge_shell_exited_outbox_file_name(a.agent_instance_id, a.run_count)
		defer delete(name)
		path := strings.concatenate({dir, "/", name})
		defer delete(path)
		tmp := strings.concatenate({path, ".tmp"})
		defer delete(tmp)
		if os.write_entire_file(tmp, payload) != nil || os.rename(tmp, path) != nil {
			_ = os.remove(tmp)
			fmt.eprintln("bridge update: could not persist the stop report for", a.agent_instance_id, "; it will not survive the restart")
			continue
		}
		written += 1
	}
	if written > 0 do sync.atomic_store(&bridge_update_stop_outbox_pending, true)
	return written
}

// bridge_update_stop_outbox_drain sends every persisted report and removes each
// file once its frame is on the socket. A failed send leaves the rest for the
// next connection. Expired or corrupt files are dropped.
// user is passed through to send unchanged (the runtime loop passes its conn).
bridge_update_stop_outbox_drain :: proc(data_dir: string, now_ms: i64, send: proc(frame: string, user: rawptr) -> bool, user: rawptr) -> (sent: int, ok: bool) {
	sync.mutex_lock(&bridge_update_stop_outbox_mu)
	defer sync.mutex_unlock(&bridge_update_stop_outbox_mu)
	dir := bridge_update_stop_outbox_dir(data_dir)
	defer delete(dir)
	infos, rerr := os.read_directory_by_path(dir, -1, context.allocator)
	if rerr != nil do return 0, true
	defer os.file_info_slice_delete(infos, context.allocator)
	for info in infos {
		if !strings.has_suffix(info.name, ".json") do continue
		path := strings.concatenate({dir, "/", info.name})
		defer delete(path)
		raw, ferr := os.read_entire_file(path, context.allocator)
		if ferr != nil do continue
		defer delete(raw)
		envelope: Bridge_Update_Stop_Envelope
		if json.unmarshal(raw, &envelope, allocator = context.temp_allocator) != nil || strings.trim_space(envelope.event) == "" {
			_ = os.remove(path)
			continue
		}
		if now_ms > 0 && envelope.enqueued_at_ms > 0 && now_ms - envelope.enqueued_at_ms > BRIDGE_UPDATE_STOP_OUTBOX_MAX_AGE_MS {
			_ = os.remove(path)
			continue
		}
		if !send(envelope.event, user) do return sent, false
		_ = os.remove(path)
		sent += 1
	}
	return sent, true
}

// The seams bridge_update_stop_pty_host_reporting uses; a nil field takes the
// real implementation. Tests inject a fake PTY host, stop and OS observation.
Bridge_Update_Stop_Report_IO :: struct {
	list:            proc(socket: string) -> (Pty_Host_Reply, bool),
	stop:            proc(socket: string) -> (bool, string),
	observe:         proc(id: string, run_count: int, reap: bool) -> (Bridge_Agent_Process_State, i32, bool),
	run_count_of:    proc(id: string) -> int,
	launch_epoch_of: proc(id: string) -> string,
	data_dir:        string, // "" = the bridge data dir
}

// bridge_update_stop_pty_host_reporting is bridge_update_stop_pty_host plus the
// stop reports, used by both update paths (Hub-pushed and forced auto-update).
// The agents are listed BEFORE the stop (afterwards the PTY host is gone); only
// a successful stop reports, and only agents verified gone.
bridge_update_stop_pty_host_reporting :: proc(socket: string, io := Bridge_Update_Stop_Report_IO{}) -> (ok: bool, detail: string) {
	io := io
	if io.list == nil do io.list = bridge_pty_host_list
	if io.stop == nil do io.stop = bridge_update_stop_pty_host
	if io.observe == nil do io.observe = bridge_agent_process_after_roster_loss
	if io.run_count_of == nil do io.run_count_of = bridge_agent_instance_run_count
	if io.launch_epoch_of == nil do io.launch_epoch_of = bridge_agent_instance_launch_epoch
	candidates := bridge_update_stop_candidates(socket, io.list, io.run_count_of, io.launch_epoch_of)
	defer bridge_update_stopped_agents_delete(candidates)
	ok, detail = io.stop(socket)
	if !ok do return // aborted: the agents may still run, nothing is reported
	bridge_update_stop_confirm(&candidates, io.observe)
	if len(candidates) == 0 do return
	data_dir := io.data_dir
	owned_dir := ""
	if data_dir == "" {
		owned_dir = bridge_shell_data_dir()
		data_dir = owned_dir
	}
	defer if owned_dir != "" do delete(owned_dir)
	n := bridge_update_stop_outbox_write(data_dir, candidates[:], bridge_now_unix_ms())
	fmt.println("bridge update: queued", n, "stopped-agent report(s) for the hub")
	return
}

// bridge_update_stop_outbox_restore: called once at start-up, so reports a
// previous bridge process persisted reach the Hub on the first connect.
bridge_update_stop_outbox_restore :: proc() {
	data_dir := bridge_shell_data_dir()
	defer delete(data_dir)
	dir := bridge_update_stop_outbox_dir(data_dir)
	defer delete(dir)
	if os.exists(dir) do sync.atomic_store(&bridge_update_stop_outbox_pending, true)
}

@(private = "file")
bridge_update_stop_send_on_conn :: proc(frame: string, user: rawptr) -> bool {
	return bridge_hub_send((^ws.Connection)(user), frame)
}

// bridge_update_stop_drain_outgoing runs on the Hub runtime loop (it owns conn).
bridge_update_stop_drain_outgoing :: proc(conn: ^ws.Connection) {
	if !sync.atomic_load(&bridge_update_stop_outbox_pending) do return
	sync.atomic_store(&bridge_update_stop_outbox_pending, false)
	data_dir := bridge_shell_data_dir()
	defer delete(data_dir)
	sent, ok := bridge_update_stop_outbox_drain(data_dir, bridge_now_unix_ms(), bridge_update_stop_send_on_conn, conn)
	if sent > 0 do fmt.println("bridge update: sent", sent, "stopped-agent report(s) to the hub")
	if !ok {
		sync.atomic_store(&bridge_update_stop_outbox_pending, true)
		conn.connected = false
	}
}
