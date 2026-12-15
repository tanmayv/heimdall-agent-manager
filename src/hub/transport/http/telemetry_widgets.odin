package http

import "core:fmt"
import "core:strconv"
import "core:strings"
import "core:time"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import bridge_service "odin_test:hub/service/bridge"
import project_service "odin_test:hub/service/project"

TELEMETRY_DAY_MS :: i64(86_400_000)

Telemetry_Activity_Day :: struct { date: string, value: i64 }
Telemetry_Activity_Summary :: struct {
	total: Maybe(i64),
	avg: Maybe(f64),
	best: Telemetry_Activity_Day,
	active_days, streak_days: int,
}
Telemetry_Activity_Widget :: struct {
	metric, kind, tz, from, to, tracking_since: string,
	days: []Telemetry_Activity_Day,
	levels: [4]i64,
	summary: Telemetry_Activity_Summary,
}
Telemetry_Uptime_Day :: struct { date, state: string, down_s: i64 }
Telemetry_Uptime_Bridge :: struct {
	bridge_id, label, status, connected_since: string,
	uptime_pct: f64,
	incidents: int,
	days: []Telemetry_Uptime_Day,
}
Telemetry_Uptime_Fleet :: struct { connected, total: int, uptime_pct: f64 }
Telemetry_Uptime_Widget :: struct {
	tz: string,
	window_days: int,
	fleet: Telemetry_Uptime_Fleet,
	bridges: []Telemetry_Uptime_Bridge,
}
Telemetry_Recall_Bridge :: struct {
	bridge_id: string,
	telemetry_enabled: bool,
	windows: []iface.Telemetry_Rollup,
}
Telemetry_Recall_Widget :: struct {
	window_ms: i64,
	// "Heimdall / Recall" dashboard URL when the operator configured Grafana
	// (--grafana-url); empty otherwise. The UI adds ?var-bridge=<bridge_id>.
	grafana_dashboard_url: string,
	bridges: []Telemetry_Recall_Bridge,
}

Telemetry_Usage_Row :: struct {
	metric: string,
	provider: string,
	sum: f64,
	count: i64,
}
Telemetry_Usage_Window :: struct {
	window_start_ms: i64,
	rows: []Telemetry_Usage_Row,
}
Telemetry_Usage_Bridge :: struct {
	bridge_id: string,
	telemetry_enabled: bool,
	windows: []Telemetry_Usage_Window,
}
Telemetry_Usage_Widget :: struct {
	window_ms: i64,
	bridges: []Telemetry_Usage_Bridge,
}

// Must match "uid" in tools/telemetry/hub/grafana/dashboards/recall.json.
TELEMETRY_RECALL_DASHBOARD_UID :: "heimdall-recall"

// telemetry_grafana_base_url accepts only an absolute http(s) URL without
// query, fragment, credentials or whitespace, and drops a trailing slash.
// Anything else disables the link rather than rendering an unsafe href.
telemetry_grafana_base_url :: proc(value: string) -> string {
	v := strings.trim_space(value)
	scheme := len("https://") if strings.has_prefix(v, "https://") else len("http://") if strings.has_prefix(v, "http://") else 0
	if scheme == 0 || strings.index_any(v, "?#@ \t\r\n\"'<>`\\") >= 0 do return ""
	for len(v) > scheme && v[len(v) - 1] == '/' do v = v[:len(v) - 1]
	if len(v) == scheme || v[scheme] == '/' do return ""
	return v
}

telemetry_widget_day :: proc(ms: i64) -> string {
	y, m, d := time.date(time.unix(ms / 1000, 0))
	return fmt.tprintf("%04d-%02d-%02d", y, int(m), d)
}

telemetry_widget_day_count :: proc(req: Request, default_days, max_days: int) -> (int, bool) {
	arg := query_value(req.query, "days")
	if arg == "" do return default_days, true
	days, ok := strconv.parse_int(arg)
	return days, ok && days >= 1 && days <= max_days
}

telemetry_activity_widget_handler :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Bridge_Handlers)(ctx)
	auth, ok, auth_resp := require_auth(h.auth, req)
	if !ok do return auth_resp
	if h.telemetry.activity == nil do return telemetry_widget_unavailable(req)
	days, valid_days := telemetry_widget_day_count(req, 371, 371)
	metric := query_value(req.query, "metric")
	if metric == "" do metric = "tasks_completed"
	if !valid_days || (metric != "tasks_completed" && metric != "active_chains" &&
	                   metric != "agent_instances" && metric != "bridges_connected") {
		return respond_error(domain.domain_error(.Validation_Failed, "invalid activity metric or days"), req.request_id)
	}
	now_ms := time.to_unix_nanoseconds(time.now()) / 1_000_000
	today := now_ms - now_ms % TELEMETRY_DAY_MS
	first := today - i64(days - 1) * TELEMETRY_DAY_MS
	counts, ready := h.telemetry.activity(h.telemetry.ctx, auth.user_id, metric, first / 1000, today / 1000)
	if !ready || len(counts) != days do return telemetry_widget_unavailable(req)
	body := Telemetry_Activity_Widget{
		metric = metric, kind = "counter" if metric == "tasks_completed" else "gauge", tz = "UTC",
		from = telemetry_widget_day(first), to = telemetry_widget_day(today),
		days = make([]Telemetry_Activity_Day, len(counts), context.temp_allocator),
	}
	total: i64
	for value, i in counts {
		day := Telemetry_Activity_Day{telemetry_widget_day(first + i64(i) * TELEMETRY_DAY_MS), value}
		body.days[i] = day
		total += value
		if i == 0 || value > body.summary.best.value do body.summary.best = day
		if value > 0 {
			body.summary.active_days += 1
			body.summary.streak_days += 1
		} else {
			body.summary.streak_days = 0
		}
	}
	for i in 0 ..< len(body.levels) do body.levels[i] = max(1, (body.summary.best.value * i64(i + 1) + 3) / 4)
	if body.kind == "counter" {
		body.summary.total = total
	} else {
		body.summary.avg = f64(total) / f64(days)
	}
	return respond_success_typed(body, req.request_id, auth_ctx_server_time(req))
}

// Fill daily outages by walking the ordered, generation-safe durable status
// transitions once. Unobserved time is excluded, never mislabeled as uptime.
telemetry_uptime_days :: proc(transitions: []iface.Telemetry_Uptime_Transition, first, now_ms: i64, days: []Telemetry_Uptime_Day) -> (known, down, connected_at: i64, incidents: int) {
	index: int
	state_known, online: bool
	for &day, i in days {
		start := first + i64(i) * TELEMETRY_DAY_MS
		stop := min(start + TELEMETRY_DAY_MS, now_ms)
		day.date = telemetry_widget_day(start)
		for index < len(transitions) && transitions[index].at_ms < start {
			t := transitions[index]
			state_known, online = true, t.online
			connected_at = t.at_ms if online else 0
			index += 1
		}
		cursor := start
		observed, lost: i64
		for index < len(transitions) && transitions[index].at_ms < stop {
			t := transitions[index]
			elapsed := t.at_ms - cursor
			if state_known {
				observed += elapsed
				if !online do lost += elapsed
			}
			if state_known && online && !t.online do incidents += 1
			cursor, state_known, online = t.at_ms, true, t.online
			connected_at = t.at_ms if online else 0
			index += 1
		}
		if state_known {
			observed += stop - cursor
			if !online do lost += stop - cursor
		}
		known += observed
		down += lost
		day.down_s = lost / 1000
		day.state = "none" if observed == 0 else "up" if lost == 0 else "down" if lost == observed else "partial"
	}
	return
}

telemetry_uptime_widget_handler :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Bridge_Handlers)(ctx)
	auth, ok, auth_resp := require_auth(h.auth, req)
	if !ok do return auth_resp
	if h.telemetry.uptime == nil do return telemetry_widget_unavailable(req)
	days, valid_days := telemetry_widget_day_count(req, 30, 90)
	if !valid_days do return respond_error(domain.domain_error(.Validation_Failed, "invalid uptime days"), req.request_id)
	bridges, err := bridge_service.list_bridges(h.bridges, auth)
	if err.code != .None do return respond_error(err, req.request_id)
	defer {
		for &bridge in bridges do domain.bridge_destroy(&bridge)
		delete(bridges)
	}
	now_ms := time.to_unix_nanoseconds(time.now()) / 1_000_000
	first := now_ms - now_ms % TELEMETRY_DAY_MS - i64(days - 1) * TELEMETRY_DAY_MS
	rows := make([dynamic]Telemetry_Uptime_Bridge, 0, len(bridges), context.temp_allocator)
	fleet: Telemetry_Uptime_Fleet
	fleet_known, fleet_down: i64
	for bridge in bridges {
		if bridge.status == .Revoked do continue
		series, ready := h.telemetry.uptime(h.telemetry.ctx, auth.user_id, bridge.bridge_id, first)
		if !ready do return telemetry_widget_unavailable(req)
		// REQ-CONN-2: "connected now" is the predicate, never the stored status
		// alone, which can read online for a bridge the Hub lost track of.
		connected := project_service.bridge_is_connected(h.bridge_runtime_registry, bridge)
		row := Telemetry_Uptime_Bridge{
			bridge_id = bridge.bridge_id, label = bridge.label,
			status = "online" if connected else "offline",
			days = make([]Telemetry_Uptime_Day, days, context.temp_allocator),
		}
		known, down, connected_at, incidents := telemetry_uptime_days(series, first, now_ms, row.days)
		fleet.total += 1
		if connected do fleet.connected += 1
		fleet_known += known
		fleet_down += down
		if known > 0 do row.uptime_pct = 100 * f64(known - down) / f64(known)
		if connected_at > 0 do row.connected_since = fmt.tprintf("%sT%02d:%02d:%02dZ",
			telemetry_widget_day(connected_at), (connected_at / 3_600_000) % 24, (connected_at / 60_000) % 60, (connected_at / 1000) % 60)
		row.incidents = incidents
		append(&rows, row)
	}
	if fleet_known > 0 do fleet.uptime_pct = 100 * f64(fleet_known - fleet_down) / f64(fleet_known)
	return respond_success_typed(Telemetry_Uptime_Widget{"UTC", days, fleet, rows[:]}, req.request_id, auth_ctx_server_time(req))
}

telemetry_recall_widget_handler :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Bridge_Handlers)(ctx)
	auth, ok, auth_resp := require_auth(h.auth, req)
	if !ok do return auth_resp
	if h.telemetry.recall == nil do return telemetry_widget_unavailable(req)
	days, valid_days := telemetry_widget_day_count(req, 1, 7)
	if !valid_days do return respond_error(domain.domain_error(.Validation_Failed, "invalid recall days"), req.request_id)
	bridges, err := bridge_service.list_bridges(h.bridges, auth)
	if err.code != .None do return respond_error(err, req.request_id)
	defer {
		for &bridge in bridges do domain.bridge_destroy(&bridge)
		delete(bridges)
	}
	from := time.to_unix_nanoseconds(time.now()) / 1_000_000 - i64(days) * TELEMETRY_DAY_MS
	requested := query_value(req.query, "bridge_id")
	rows := make([dynamic]Telemetry_Recall_Bridge, 0, len(bridges), context.temp_allocator)
	for bridge in bridges {
		if bridge.status == .Revoked || (requested != "" && requested != bridge.bridge_id) do continue
		row := Telemetry_Recall_Bridge{bridge_id = bridge.bridge_id, telemetry_enabled = bridge_telemetry_effective(h, bridge)}
		if row.telemetry_enabled {
			windows, ready := h.telemetry.recall(h.telemetry.ctx, auth.user_id, bridge.bridge_id, from)
			if !ready do return telemetry_widget_unavailable(req)
			row.windows = windows
		}
		append(&rows, row)
	}
	if requested != "" && len(rows) == 0 do return respond_error(domain.domain_error(.Not_Found, "bridge not found"), req.request_id)
	dashboard := fmt.tprintf("%s/d/%s", h.grafana_url, TELEMETRY_RECALL_DASHBOARD_UID) if h.grafana_url != "" else ""
	return respond_success_typed(Telemetry_Recall_Widget{contracts.BRIDGE_TELEMETRY_WINDOW_MS, dashboard, rows[:]}, req.request_id, auth_ctx_server_time(req))
}

// telemetry_token_usage_widget_handler serves the Home token usage widget:
// per-provider usage.* rollups of the caller's own bridges, grouped by
// window. days is 1, 7 or 30 (default 1); bridge_id narrows to one bridge.
// A bridge with telemetry off is listed with no windows.
telemetry_token_usage_widget_handler :: proc(ctx: rawptr, req: Request) -> Response {
	h := (^Bridge_Handlers)(ctx)
	auth, ok, auth_resp := require_auth(h.auth, req)
	if !ok do return auth_resp
	if h.telemetry.usage == nil do return telemetry_widget_unavailable(req)
	days, valid_days := telemetry_widget_day_count(req, 1, 30)
	if !valid_days || (days != 1 && days != 7 && days != 30) {
		return respond_error(domain.domain_error(.Validation_Failed, "days must be 1, 7 or 30"), req.request_id)
	}
	bridges, err := bridge_service.list_bridges(h.bridges, auth)
	if err.code != .None do return respond_error(err, req.request_id)
	defer {
		for &bridge in bridges do domain.bridge_destroy(&bridge)
		delete(bridges)
	}
	from := time.to_unix_nanoseconds(time.now()) / 1_000_000 - i64(days) * TELEMETRY_DAY_MS
	requested := query_value(req.query, "bridge_id")
	out := make([dynamic]Telemetry_Usage_Bridge, 0, len(bridges), context.temp_allocator)
	for bridge in bridges {
		if bridge.status == .Revoked || (requested != "" && requested != bridge.bridge_id) do continue
		entry := Telemetry_Usage_Bridge{bridge_id = bridge.bridge_id, telemetry_enabled = bridge_telemetry_effective(h, bridge)}
		if entry.telemetry_enabled {
			rollups, ready := h.telemetry.usage(h.telemetry.ctx, auth.user_id, bridge.bridge_id, from)
			if !ready do return telemetry_widget_unavailable(req)
			entry.windows = telemetry_usage_windows(rollups)
		}
		append(&out, entry)
	}
	if requested != "" && len(out) == 0 do return respond_error(domain.domain_error(.Not_Found, "bridge not found"), req.request_id)
	return respond_success_typed(Telemetry_Usage_Widget{contracts.BRIDGE_TELEMETRY_WINDOW_MS, out[:]}, req.request_id, auth_ctx_server_time(req))
}

// telemetry_usage_windows groups rollups (ordered by window) into one entry
// per window.
telemetry_usage_windows :: proc(rollups: []iface.Telemetry_Rollup) -> []Telemetry_Usage_Window {
	windows := make([dynamic]Telemetry_Usage_Window, 0, context.temp_allocator)
	rows := make([dynamic]Telemetry_Usage_Row, 0, len(rollups), context.temp_allocator)
	start := 0
	for r, i in rollups {
		append(&rows, Telemetry_Usage_Row{r.row.metric, r.row.provider, r.row.sum, r.row.count})
		if i + 1 == len(rollups) || rollups[i + 1].window_start_ms != r.window_start_ms {
			append(&windows, Telemetry_Usage_Window{r.window_start_ms, rows[start:]})
			start = len(rows)
		}
	}
	return windows[:]
}

@(private = "file")
telemetry_widget_unavailable :: proc(req: Request) -> Response {
	return respond_error(domain.domain_error(.Internal_Error, "widget data unavailable"), req.request_id)
}
