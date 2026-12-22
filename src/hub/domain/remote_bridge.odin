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
