package domain

// Remote bridge lifecycle (C1, REQ-CLD-1/2, migration 395). One per user. This is
// LIFECYCLE, kept apart from Bridge.status (liveness).
Remote_Bridge_State :: enum {
	Disabled,
	Sleeping,
	Starting,
	Connected,
	Draining,
	Needs_Reenroll,
}

REMOTE_BRIDGE_STATE_IDS := [Remote_Bridge_State]string{
	.Disabled       = "disabled",
	.Sleeping       = "sleeping",
	.Starting       = "starting",
	.Connected      = "connected",
	.Draining       = "draining",
	.Needs_Reenroll = "needs_reenroll",
}

remote_bridge_state_string :: proc(s: Remote_Bridge_State) -> string {
	return REMOTE_BRIDGE_STATE_IDS[s]
}

remote_bridge_state_from_string :: proc(id: string) -> (Remote_Bridge_State, bool) {
	for name, s in REMOTE_BRIDGE_STATE_IDS do if name == id do return s, true
	return .Disabled, false
}

// Who caused a transition (audited).
Remote_Bridge_Actor_Kind :: enum {
	System, // timers, reconciliation
	User,   // the owner (settings, Stop now)
	Hub,    // placement / idle decisions
	Bridge, // the bridge's own hello / disconnect
}

REMOTE_BRIDGE_ACTOR_IDS := [Remote_Bridge_Actor_Kind]string{
	.System = "system",
	.User   = "user",
	.Hub    = "hub",
	.Bridge = "bridge",
}

Remote_Bridge :: struct {
	owner_user_id: User_ID,
	bridge_id:     string, // '' until a remote bridge has enrolled
	state:         Remote_Bridge_State,
	state_version: i64,    // bumped by every transition (compare-and-set)
	last_error:    string,
	created_at:    string,
	updated_at:    string,
	// The running start (migration 397, C3.2): the Worker's start id and the hex
	// SHA-256 of that start's boot token. '' when unknown; cleared on the move to
	// disabled or needs_reenroll.
	start_id:      string,
	boot_verifier: string,
	// The Enable ceremony's enrolment marker (migration 402, C6.1): the nonce of the
	// enrol ticket minted last and when it expires (RFC 3339). '' when none is
	// pending; every transition clears both.
	enrol_nonce:      string,
	enrol_expires_at: string,
	// C5 (migration remote_bridge_008): the idle clock, the hold ('' | user_stop |
	// limit | paused; read only through admission), and the stop_unconnected marks.
	last_busy_at:      string,
	hold_reason:       string,
	stop_requested_at: string,
	stop_failed_at:    string,
}

// Remote_Bridge_Transition is one audit row (written by a trigger with the change).
Remote_Bridge_Transition :: struct {
	owner_user_id: User_ID,
	bridge_id:     string,
	from_state:    string, // '' for the creation row
	to_state:      string,
	state_version: i64,
	reason:        string,
	actor_kind:    string,
	actor_id:      string,
	at:            string,
}

// Remote_Bridge_Change asks the repository for one compare-and-set transition.
Remote_Bridge_Change :: struct {
	owner_user_id:    User_ID,
	expected_state:   Remote_Bridge_State,
	expected_version: i64,
	to_state:         Remote_Bridge_State,
	reason:           string,
	actor_kind:       Remote_Bridge_Actor_Kind,
	actor_id:         string,
	last_error:       string,
	// Set bridge_id with this transition (enrolment); '' keeps the current one.
	bridge_id:        string,
	now:              string,
}

// Remote_Bridge_Start_Guard says when a start answer may be stored (migration 397).
Remote_Bridge_Start_Guard :: enum u8 {
	// The start thread's answer: only while the record is the starting version its kick
	// wrote, or that version's direct successor in connected (the hello beat the
	// answer). A newer start (another kick) is never overwritten.
	Kick,
	// A Worker status read: only while the record is still at the version read before
	// the call and in an active state (sleeping, starting, connected, draining).
	Status_Read,
}

// Remote_Bridge_Start_Answer stores a start id and boot verifier (never the token).
Remote_Bridge_Start_Answer :: struct {
	owner_user_id: User_ID,
	start_id:      string,
	boot_verifier: string,
	guard:         Remote_Bridge_Start_Guard,
	// Kick: the state_version the kick's sleeping->starting move wrote.
	// Status_Read: the state_version read before the Worker call.
	version:       i64,
}

// Remote_Bridge_Run_Start_Kind says what opened a metered run (C5.1, plan §3.1).
Remote_Bridge_Run_Start_Kind :: enum u8 {
	Starting,       // a move into starting (a hub start)
	Reconnect,      // a move into connected from sleeping, disabled or needs_reenroll
	Status_Running, // a Worker status read answering starting, running or draining
}

REMOTE_BRIDGE_RUN_START_KIND_IDS := [Remote_Bridge_Run_Start_Kind]string{
	.Starting       = "starting",
	.Reconnect      = "reconnect",
	.Status_Running = "status_running",
}

// Remote_Bridge_Run_End_Kind says how a metered run ended.
Remote_Bridge_Run_End_Kind :: enum u8 {
	Stopped,        // a status read answered stopped
	Stop_Failed,    // the hub's stop kept failing; closed at stop_requested_at
	Status_Unknown, // status reads failed for 30 min; closed at last running + 5 min
}

REMOTE_BRIDGE_RUN_END_KIND_IDS := [Remote_Bridge_Run_End_Kind]string{
	.Stopped        = "stopped",
	.Stop_Failed    = "stop_failed",
	.Status_Unknown = "status_unknown",
}

// Remote_Bridge_Run is one metered container run. ended_at is '' while it is open.
// The unix seconds carry the same instants as the RFC 3339 strings.
Remote_Bridge_Run :: struct {
	run_id:        i64,
	owner_user_id: User_ID,
	started_at:    string,
	started_unix:  i64,
	ended_at:      string,
	ended_unix:    i64, // 0 while open
	start_kind:    string,
	end_kind:      string,
}

// Remote_Bridge_Settings are the owner's limits (C5.1; C6.5's form edits them, and C5
// enforces every one of them). alerted_month is the UTC month ('YYYY-MM') whose 80 %
// alert was raised, '' when none.
Remote_Bridge_Settings :: struct {
	idle_stop_minutes:  int,
	monthly_hour_limit: int,
	concurrency_cap:    int,
	alert_percent:      int,
	alerted_month:      string,
	updated_at:         string, // '' while the owner has no row (the defaults)
}

// The approved defaults (P-cloud2 §7, C5 plan §1).
REMOTE_BRIDGE_DEFAULT_SETTINGS :: Remote_Bridge_Settings{
	idle_stop_minutes  = 5,
	monthly_hour_limit = 10,
	concurrency_cap    = 2,
	alert_percent      = 80,
}

// Remote_Bridge_Switch is the hub operator's kill switch (C5.4, migration
// remote_bridge_009): paused as stored (the HEIMDALL_REMOTE_BRIDGES_PAUSED env force
// is applied by the service), and version, which moves on every operator write.
Remote_Bridge_Switch :: struct {
	paused:     bool,
	version:    i64,
	env_forced: bool, // the running hub was started with HEIMDALL_REMOTE_BRIDGES_PAUSED
	actor:      string,
	updated_at: string,
}
