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
