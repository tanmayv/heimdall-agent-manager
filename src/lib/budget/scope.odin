package budget

// The budget scope (design section 1.2): a thread-local record for the request
// or frame the thread is working on. The Hub runs one thread per connection,
// so a thread-local is request-scoped. It is opened at dispatch (with the
// client IP), learns the owner in the auth helpers, and is closed at the same
// points as the DB telemetry scope. Strings are copied into fixed buffers, so
// the scope never points into a request arena.

Actor :: enum u8 {
	Unknown,
	User,    // session and OIDC principals
	Agent,   // instance tokens
	Bridge,  // bridge tokens
	Visitor, // secret-link visitors (charged to the app owner)
	System,  // Hub background work
}

// Route_Class decides which bucket a request is charged to (section 3.2).
Route_Class :: enum u8 {
	Unset,  // not dispatched through the router (pre-router paths, direct calls)
	Read,   // GET, HEAD
	Write,  // every other method
	Heavy,  // declared only; charged to http.heavy as well
	Public, // declared only; http.ip only
	Exempt, // declared only, with a reason; nothing
	// Declared only, with a reason: blocks by design (a long-poll, a slow
	// probe). Charged to the method's own rate bucket like any request, but
	// takes an http.longpoll slot instead of an http.inflight one.
	Long_Poll,
}

SCOPE_KEY_MAX :: 128

Scope :: struct {
	active:         bool,
	long_lived:     bool, // upgrade, raw and tunnel dispatches: no in-flight slot
	actor:          Actor,
	class:          Route_Class,
	route:          string, // static route pattern or dispatch label; never request memory
	owner_charged:  bool,   // an owner bucket was charged for this request
	auth_attempted: bool,   // an auth helper ran (also when it failed)
	inflight:       Lease,  // the request's concurrency slot: http.inflight, or http.longpoll for a long-poll route
	ctx:            rawptr, // the dispatching layer's budget set
	ip_len:         int,
	ip_buf:         [64]u8,
	owner_len:      int,
	owner_buf:      [SCOPE_KEY_MAX]u8,
}

@(thread_local)
current_scope: Scope

// scope_begin opens a fresh scope on this thread. A scope left open by a
// previous request on the same thread is discarded (its lease released).
scope_begin :: proc(ctx: rawptr, client_ip: string, long_lived := false) {
	if current_scope.active do release(&current_scope.inflight)
	current_scope = Scope{active = true, ctx = ctx, long_lived = long_lived}
	if len(client_ip) <= len(current_scope.ip_buf) {
		copy(current_scope.ip_buf[:], client_ip)
		current_scope.ip_len = len(client_ip)
	}
}

// scope_end releases the in-flight lease and clears the scope. It returns a
// copy of the closed scope; its strings point into that copy's buffers.
scope_end :: proc() -> Scope {
	if !current_scope.active do return {}
	release(&current_scope.inflight)
	closed := current_scope
	current_scope = {}
	return closed
}

scope :: proc() -> ^Scope {
	return &current_scope
}

scope_active :: proc() -> bool {
	return current_scope.active
}

scope_set_class :: proc(class: Route_Class, route: string) {
	if !current_scope.active do return
	current_scope.class = class
	current_scope.route = route
}

// scope_set_owner records who pays for the rest of this request. Owner ids
// longer than SCOPE_KEY_MAX are not recorded (the request stays IP-charged).
scope_set_owner :: proc(user_id: string, actor: Actor) {
	if !current_scope.active do return
	if user_id == "" || len(user_id) > SCOPE_KEY_MAX do return
	copy(current_scope.owner_buf[:], user_id)
	current_scope.owner_len = len(user_id)
	current_scope.actor = actor
}

scope_owner :: proc() -> string {
	return string(current_scope.owner_buf[:current_scope.owner_len])
}

scope_ip :: proc() -> string {
	return string(current_scope.ip_buf[:current_scope.ip_len])
}

// scope_principal is the principal a scoped charge of r goes to: the owner for
// Owner resources, the client IP for IP resources, nobody otherwise.
scope_principal :: proc(r: ^Resource) -> Principal {
	if r == nil || !current_scope.active do return {}
	switch r.scope {
	case .Owner: return owner(scope_owner())
	case .IP: return ip(scope_ip())
	case .Custom: return {}
	}
	return {}
}

// DB lock attribution can temporarily differ from HTTP rate charging:
// authentication is labelled as soon as the owner is known, and workers
// and bridge connections can carry an owner without an HTTP budget scope.
// The borrowed ID must stay live until the caller restores the previous label.
@(thread_local, private)
db_owner_override: string

db_owner_push :: proc(owner_id: string) -> string {
	previous := db_owner_override
	db_owner_override = owner_id
	return previous
}

db_owner_restore :: proc(previous: string) {
	db_owner_override = previous
}

db_owner :: proc() -> string {
	return db_owner_override if db_owner_override != "" else scope_owner()
}
