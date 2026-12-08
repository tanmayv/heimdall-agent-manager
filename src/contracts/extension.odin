package contracts

// ham.ext.v1 — the provider-agnostic contract a harness extension (Claude Code
// hooks, …) speaks to the bridge via `agent.extension.event`, and the bridge
// forwards verbatim (after normalisation) to the hub.
//
//   {schema:"ham.ext.v1", provider, ext_version, event, ts, session_id,
//    transcript_path?, agent:{id?,type?}, tool?:{name,use_id?,input?,response?},
//    metrics?:{input_bytes,response_bytes,est_tokens},
//    usage?:{context_tokens,output_tokens_total?,context_window?,model?,source},
//    usage_unavailable?:true,   (reader exists for provider but yielded nothing)
//    payload}
//
// compaction {payload:{phase:"pre"|"post", trigger?}} marks the provider
// compacting its context window (Claude PreCompact; Codex PreCompact and
// PostCompact). Consumers reset context accounting on it instead of guessing
// from a drop in usage.context_tokens. Bridges that predate it reject it as an
// unknown event, which is harmless: the hook never surfaces bridge errors.
//
// metrics (tool.end only) sizes the NATIVE tool input/response before any
// clipping; est_tokens = ceil((input_bytes+response_bytes)/4). usage is the
// provider's own context figure read from the session transcript tail; it is
// omitted whenever the transcript cannot be read. Both are optional, so events
// from older extensions still parse.
//
// Provider-specific translation lives in the ctl/extension layer; nothing here
// may know about a particular harness.

import json "core:encoding/json"
import "core:mem"
import "core:strings"

EXT_SCHEMA_V1 :: "ham.ext.v1"
// EXT_EVENT_MAX_BYTES caps ONE normalised event (after diff truncation).
EXT_EVENT_MAX_BYTES :: 256 * 1024
// EXT_DIFF_MAX_BYTES caps payload.diff; longer diffs are cut and marked.
EXT_DIFF_MAX_BYTES :: 64 * 1024
// EXT_BATCH_MAX_BYTES caps a whole agent.extension.event params body so a
// runaway caller cannot make the bridge parse an unbounded document.
EXT_BATCH_MAX_BYTES :: 4 * 1024 * 1024
// EXT_BATCH_MAX_EVENTS caps how many events one call may carry.
EXT_BATCH_MAX_EVENTS :: 500
EXT_TRUNCATED_MARKER :: "\n…[truncated by heimdall]"

Ext_Event_Kind :: enum {
	Hello,
	Session,
	Activity,
	Tool_Start,
	Tool_End,
	Subagent_Start,
	Subagent_Stop,
	File_Edit,
	Permission_Request,
	Notification,
	Compaction,
}

// Ext_Capability is one feature a provider extension declares in its hello
// (payload.capabilities). Adapters declare an Ext_Capabilities set and the hello
// serializer writes the names in enum order; consumers compare names through
// ext_capability_name so producer and consumer share one vocabulary.
Ext_Capability :: enum {
	Activity,
	Subagents,
	Permissions,
	File_Edits,
	Session_Id,
	Usage, // the provider emits usage.context_tokens
}
Ext_Capabilities :: bit_set[Ext_Capability]

ext_capability_name :: proc(c: Ext_Capability) -> string {
	switch c {
	case .Activity:    return "activity"
	case .Subagents:   return "subagents"
	case .Permissions: return "permissions"
	case .File_Edits:  return "file_edits"
	case .Session_Id:  return "session_id"
	case .Usage:       return "usage"
	}
	return ""
}

Ext_Error :: enum {
	None,
	Too_Large,
	Malformed_Json,
	Bad_Schema,
	Unknown_Event,
	Missing_Provider,
	Too_Many_Events,
}

// Ext_Event is the flattened, validated view of one ham.ext.v1 event. All
// strings are owned (cloned); release with ext_event_destroy.
Ext_Event :: struct {
	kind:               Ext_Event_Kind,
	provider:           string,
	ext_version:        string,
	ts:                 string,
	session_id:         string,
	transcript_path:    string,
	// subagent.stop only (payload.agent_transcript_path): the subagent's own
	// transcript, read by the bridge for consumption (never context).
	agent_transcript_path: string,
	agent_id:           string,
	agent_type:         string,
	tool_name:          string,
	tool_use_id:        string,
	file_path:          string, // file.edit only
	activity_state:     string, // activity only (payload.state)
	session_phase:      string, // session only (payload.phase)
	session_source:     string, // session only (payload.source: startup|resume|clear|compact)
	notification_type:  string, // notification only (payload.type | payload.notification_type)
	compaction_phase:   string, // compaction only (payload.phase: "pre" | "post")
	compaction_trigger: string, // compaction only (payload.trigger, e.g. "manual" | "auto")
	capabilities:       [dynamic]string, // hello only (payload.capabilities)
	has_metrics:        bool,
	metrics:            Ext_Tool_Metrics,
	has_usage:          bool,
	usage:              Ext_Usage,
	// The adapter has a transcript reader for this provider but it found no
	// usable record (event.usage_unavailable); the bridge logs it once per session.
	usage_unavailable:  bool,
}

// Ext_Tool_Metrics is the pre-clip size of one tool call (event.metrics).
Ext_Tool_Metrics :: struct {
	input_bytes:    i64,
	response_bytes: i64,
	est_tokens:     i64,
}

// Ext_Usage is the provider-reported context usage (event.usage). Zero
// output_tokens_total / context_window mean "not reported" (has_* = false).
Ext_Usage :: struct {
	context_tokens:          i64,
	output_tokens_total:     i64,
	has_output_tokens_total: bool,
	context_window:          i64,
	has_context_window:      bool,
	// Concrete model id the provider reported for this usage (Claude
	// message.model, Codex turn_context.model); "" = not reported. The bridge
	// resolves the context window from it when the configured model is an
	// alias such as `opus` (context_window.odin).
	model:                   string, // owned
	source:                  string, // owned
	// Run consumption from the instance's usage ledger (every token once;
	// see Usage_Channels). Only the bridge's runtime usage read fills these;
	// they are never parsed from or written to a ham.ext.v1 event.
	consumption:             Usage_Channels,
	has_consumption:         bool,
}

// codex_context_tokens is Codex's own "tokens in context window" for one
// request: its total tokens minus the reasoning output, which Codex does not
// keep in the window. Shared by every Codex usage reader (PTY rollout
// transcript and app-server thread/tokenUsage/updated) so they agree.
codex_context_tokens :: proc(total_tokens, reasoning_output_tokens: i64) -> i64 {
	return max(total_tokens - max(reasoning_output_tokens, 0), 0)
}

// ext_est_tokens is the byte→token heuristic shared by producer and consumers.
ext_est_tokens :: proc(input_bytes, response_bytes: i64) -> i64 {
	total := max(input_bytes, 0) + max(response_bytes, 0)
	return (total + 3) / 4
}

ext_event_kind_name :: proc(k: Ext_Event_Kind) -> string {
	switch k {
	case .Hello:              return "hello"
	case .Session:            return "session"
	case .Activity:           return "activity"
	case .Tool_Start:         return "tool.start"
	case .Tool_End:           return "tool.end"
	case .Subagent_Start:     return "subagent.start"
	case .Subagent_Stop:      return "subagent.stop"
	case .File_Edit:          return "file.edit"
	case .Permission_Request: return "permission.request"
	case .Notification:       return "notification"
	case .Compaction:         return "compaction"
	}
	return ""
}

ext_event_kind_from_string :: proc(s: string) -> (Ext_Event_Kind, bool) {
	for k in Ext_Event_Kind {
		if ext_event_kind_name(k) == s do return k, true
	}
	return .Hello, false
}

ext_error_message :: proc(e: Ext_Error) -> string {
	switch e {
	case .None:             return ""
	case .Too_Large:        return "event exceeds 256KB"
	case .Malformed_Json:   return "event is not a JSON object"
	case .Bad_Schema:       return "schema must be \"ham.ext.v1\""
	case .Unknown_Event:    return "unknown event"
	case .Missing_Provider: return "provider is required"
	case .Too_Many_Events:  return "too many events in one batch"
	}
	return "invalid event"
}

ext_event_destroy :: proc(ev: ^Ext_Event) {
	delete(ev.provider); delete(ev.ext_version); delete(ev.ts); delete(ev.session_id)
	delete(ev.transcript_path); delete(ev.agent_transcript_path); delete(ev.agent_id); delete(ev.agent_type); delete(ev.tool_name)
	delete(ev.tool_use_id); delete(ev.file_path); delete(ev.activity_state); delete(ev.notification_type)
	delete(ev.session_phase); delete(ev.session_source); delete(ev.usage.source); delete(ev.usage.model)
	delete(ev.compaction_phase); delete(ev.compaction_trigger)
	for c in ev.capabilities do delete(c)
	delete(ev.capabilities)
	ev^ = {}
}

@(private = "file")
ext_obj_string :: proc(obj: json.Object, key: string) -> string {
	if obj == nil do return ""
	v, ok := obj[key]
	if !ok do return ""
	#partial switch x in v {
	case json.String:  return strings.clone(string(x))
	case json.Integer: return strings.clone(json_int_text(i64(x)))
	case json.Float:   return strings.clone(json_int_text(i64(x)))
	}
	return ""
}

@(private = "file")
json_int_text :: proc(n: i64) -> string {
	buf: [32]u8
	i := len(buf)
	neg := n < 0
	u := u64(-n) if neg else u64(n)
	if u == 0 { i -= 1; buf[i] = '0' }
	for u > 0 { i -= 1; buf[i] = u8('0' + u % 10); u /= 10 }
	if neg { i -= 1; buf[i] = '-' }
	return strings.clone_from_bytes(buf[i:], context.temp_allocator)
}

// ext_obj_int reads a non-negative integral number; ok=false when absent,
// non-numeric, negative or fractional.
@(private = "file")
ext_obj_int :: proc(obj: json.Object, key: string) -> (i64, bool) {
	if obj == nil do return 0, false
	#partial switch x in obj[key] {
	case json.Integer:
		if i64(x) >= 0 do return i64(x), true
	case json.Float:
		if f64(x) >= 0 && f64(x) == f64(i64(x)) do return i64(x), true
	}
	return 0, false
}

@(private = "file")
ext_obj_object :: proc(obj: json.Object, key: string) -> json.Object {
	if obj == nil do return nil
	v, ok := obj[key]
	if !ok do return nil
	if o, is := v.(json.Object); is do return o
	return nil
}

// ext_parse_event validates one ham.ext.v1 event and flattens the fields the
// bridge and hub index on. raw must be a single JSON object.
ext_parse_event :: proc(raw: string) -> (ev: Ext_Event, err: Ext_Error) {
	if len(raw) > EXT_EVENT_MAX_BYTES do return {}, .Too_Large
	value, perr := json.parse_string(raw, json.DEFAULT_SPECIFICATION, true)
	if perr != .None do return {}, .Malformed_Json
	defer json.destroy_value(value)
	root, is_obj := value.(json.Object)
	if !is_obj do return {}, .Malformed_Json

	schema := ext_obj_string(root, "schema")
	defer delete(schema)
	if schema != EXT_SCHEMA_V1 do return {}, .Bad_Schema
	name := ext_obj_string(root, "event")
	defer delete(name)
	kind, known := ext_event_kind_from_string(name)
	if !known do return {}, .Unknown_Event
	provider := ext_obj_string(root, "provider")
	if strings.trim_space(provider) == "" {
		delete(provider)
		return {}, .Missing_Provider
	}

	ev.kind = kind
	ev.provider = provider
	ev.ext_version = ext_obj_string(root, "ext_version")
	ev.ts = ext_obj_string(root, "ts")
	ev.session_id = ext_obj_string(root, "session_id")
	ev.transcript_path = ext_obj_string(root, "transcript_path")
	agent := ext_obj_object(root, "agent")
	ev.agent_id = ext_obj_string(agent, "id")
	ev.agent_type = ext_obj_string(agent, "type")
	tool := ext_obj_object(root, "tool")
	ev.tool_name = ext_obj_string(tool, "name")
	ev.tool_use_id = ext_obj_string(tool, "use_id")
	payload := ext_obj_object(root, "payload")

	// Optional size/usage blocks: a malformed block is ignored, never fatal.
	if m := ext_obj_object(root, "metrics"); m != nil {
		in_b, in_ok := ext_obj_int(m, "input_bytes")
		out_b, out_ok := ext_obj_int(m, "response_bytes")
		if in_ok && out_ok {
			ev.has_metrics = true
			ev.metrics.input_bytes = in_b
			ev.metrics.response_bytes = out_b
			est, est_ok := ext_obj_int(m, "est_tokens")
			ev.metrics.est_tokens = est if est_ok else ext_est_tokens(in_b, out_b)
		}
	}
	if u := ext_obj_object(root, "usage"); u != nil {
		if ctx, ok := ext_obj_int(u, "context_tokens"); ok {
			ev.has_usage = true
			ev.usage.context_tokens = ctx
			ev.usage.output_tokens_total, ev.usage.has_output_tokens_total = ext_obj_int(u, "output_tokens_total")
			ev.usage.context_window, ev.usage.has_context_window = ext_obj_int(u, "context_window")
			ev.usage.source = ext_obj_string(u, "source")
			ev.usage.model = ext_obj_string(u, "model")
		}
	}

	if v, is := root["usage_unavailable"].(json.Boolean); is do ev.usage_unavailable = bool(v)

	if kind == .Subagent_Stop do ev.agent_transcript_path = ext_obj_string(payload, "agent_transcript_path")

	#partial switch kind {
	case .Session:
		ev.session_phase = ext_obj_string(payload, "phase")
		ev.session_source = ext_obj_string(payload, "source")
	case .File_Edit:
		ev.file_path = ext_obj_string(payload, "file_path")
		if ev.file_path == "" {
			delete(ev.file_path)
			ev.file_path = ext_obj_string(ext_obj_object(tool, "input"), "file_path")
		}
	case .Activity:
		ev.activity_state = ext_obj_string(payload, "state")
	case .Notification:
		ev.notification_type = ext_obj_string(payload, "type")
		if ev.notification_type == "" {
			delete(ev.notification_type)
			ev.notification_type = ext_obj_string(payload, "notification_type")
		}
	case .Compaction:
		ev.compaction_phase = ext_obj_string(payload, "phase")
		ev.compaction_trigger = ext_obj_string(payload, "trigger")
	case .Hello:
		if payload != nil {
			if caps, ok := payload["capabilities"].(json.Array); ok {
				for c in caps {
					if s, is := c.(json.String); is do append(&ev.capabilities, strings.clone(string(s)))
				}
			}
		}
	}
	return ev, .None
}

// ext_activity_for_event maps an event onto the bridge activity vocabulary.
// ok=false means the event says nothing about activity.
ext_activity_for_event :: proc(ev: Ext_Event) -> (status: string, ok: bool) {
	#partial switch ev.kind {
	case .Tool_Start, .Subagent_Start:
		return "active", true
	case .Activity:
		s := strings.to_lower(strings.trim_space(ev.activity_state), context.temp_allocator)
		if s == "active" || s == "working" || s == "busy" do return "active", true
		if s == "idle" do return "idle", true
		if s == "waiting_user" do return "waiting_user", true
	case .Notification:
		if ev.notification_type == "permission_prompt" do return "waiting_user", true
	case .Permission_Request:
		return "waiting_user", true
	}
	return "", false
}

// ext_truncate_diff caps a diff at EXT_DIFF_MAX_BYTES on a UTF-8 boundary
// and appends EXT_TRUNCATED_MARKER. If truncated is false, out borrows s and
// must not be freed separately. Otherwise the caller owns out via allocator.
ext_truncate_diff :: proc(s: string, allocator: mem.Allocator) -> (out: string, truncated: bool) {
	if len(s) <= EXT_DIFF_MAX_BYTES do return s, false
	cut := EXT_DIFF_MAX_BYTES
	for cut > 0 && (s[cut] & 0xC0) == 0x80 do cut -= 1
	return strings.concatenate({s[:cut], EXT_TRUNCATED_MARKER}, allocator), true
}

// ext_split_events accepts either one event object or {"events":[...]} and
// returns each event as normalised JSON text (payload.diff truncated, with
// payload.diff_truncated=true). Elements that are not objects are returned as
// their marshalled text so ext_parse_event rejects them individually. The
// caller owns the returned strings (ext_split_events_destroy).
ext_split_events :: proc(params: string) -> (events: [dynamic]string, err: Ext_Error) {
	if len(params) > EXT_BATCH_MAX_BYTES do return nil, .Too_Large
	value, perr := json.parse_string(params, json.DEFAULT_SPECIFICATION, true)
	if perr != .None do return nil, .Malformed_Json
	defer json.destroy_value(value)
	root, is_obj := value.(json.Object)
	if !is_obj do return nil, .Malformed_Json

	if arr_v, has := root["events"]; has {
		arr, is_arr := arr_v.(json.Array)
		if !is_arr do return nil, .Malformed_Json
		if len(arr) > EXT_BATCH_MAX_EVENTS do return nil, .Too_Many_Events
		for &item in arr do append(&events, ext_normalize_value(&item))
		return events, .None
	}
	append(&events, ext_normalize_value(&value))
	return events, .None
}

ext_split_events_destroy :: proc(events: [dynamic]string) {
	for e in events do delete(e)
	delete(events)
}

@(private = "file")
ext_normalize_value :: proc(v: ^json.Value) -> string {
	if obj, ok := v.(json.Object); ok {
		if payload, pok := obj["payload"].(json.Object); pok {
			if diff, dok := payload["diff"].(json.String); dok {
				cut, truncated := ext_truncate_diff(string(diff), context.allocator)
				if truncated {
					delete(string(diff))
					payload["diff"] = json.String(cut)
					// Update an existing owned key in place. A new key also
					// needs to be owned by the tree for json.destroy_value.
					if old, exists := payload["diff_truncated"]; exists {
						json.destroy_value(old)
						payload["diff_truncated"] = json.Boolean(true)
					} else {
						payload[strings.clone("diff_truncated")] = json.Boolean(true)
					}
					obj["payload"] = payload
				}
			}
		}
	}
	data, merr := json.marshal(v^)
	if merr != nil do return strings.clone("null")
	return string(data)
}
