package taskchain

import "core:strings"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"

// Chain_Status_Effects: the server reap and the member notice of one chain status
// change. Both leave the database (bridge commands), so they run only once the
// outermost transaction has committed.
Chain_Status_Effects :: struct {
	service: ^Taskchain_Service,
	auth:    contracts.Auth_Context,
	chain:   domain.Task_Chain,
	next:    domain.Task_Chain_Status,
	automatic: bool,
}

// chain_status_effects_after_commit runs the effects after the outermost commit,
// or at once when no unit of work is available (bare test services). A rollback,
// or a failed COMMIT, of the caller's transaction drops them.
chain_status_effects_after_commit :: proc(service: ^Taskchain_Service, auth: contracts.Auth_Context, chain: domain.Task_Chain, next: domain.Task_Chain_Status, automatic := false) {
	v := verb_begin(service)
	if !v.has {
		chain_status_effects_apply(service, auth, chain, next, automatic)
		return
	}
	e := new(Chain_Status_Effects)
	e.service = service
	e.next = next
	e.automatic = automatic
	// Only what the effects read is kept; the request's own strings may be gone.
	e.auth = {kind = auth.kind, user_id = strings.clone(auth.user_id), agent_instance_id = strings.clone(auth.agent_instance_id)}
	e.chain = {chain_id = domain.Task_Chain_ID(strings.clone(string(chain.chain_id))), owner_user_id = domain.User_ID(strings.clone(string(chain.owner_user_id))), title = strings.clone(chain.title), updated_at = strings.clone(chain.updated_at)}
	deferred := iface.unit_of_work_after_commit(&v.tx, {ctx = e, run = chain_status_effects_run, discard = chain_status_effects_discard})
	if err := verb_end(&v, true); !deferred {
		if err.code == .None do chain_status_effects_apply(service, auth, chain, next, automatic)
		chain_status_effects_discard(e)
	}
}

chain_status_effects_discard :: proc(ctx: rawptr) {
	e := (^Chain_Status_Effects)(ctx)
	delete(e.auth.user_id); delete(e.auth.agent_instance_id)
	delete(string(e.chain.chain_id)); delete(string(e.chain.owner_user_id))
	delete(e.chain.title); delete(e.chain.updated_at)
	free(e)
}

chain_status_effects_run :: proc(ctx: rawptr) {
	defer chain_status_effects_discard(ctx)
	e := (^Chain_Status_Effects)(ctx)
	chain_status_effects_apply(e.service, e.auth, e.chain, e.next, e.automatic)
}

// The reap (REQ-SHELL-9 trigger A; a no-op on reopen) precedes the notice, so the
// servers are already dying by the time members are told the chain closed.
chain_status_effects_apply :: proc(service: ^Taskchain_Service, auth: contracts.Auth_Context, chain: domain.Task_Chain, next: domain.Task_Chain_Status, automatic: bool) {
	reap_chain_servers_on_close(service, chain, next)
	broadcast_chain_status_notice(service, auth, chain, next, automatic)
}
