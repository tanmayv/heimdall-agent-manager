package taskchain

import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import taskv2 "odin_test:hub/service/taskv2"

// Every caller is inside the verb transaction, including completion.
save_chain_with_catalog :: proc(
	service: ^Taskchain_Service,
	chain: domain.Task_Chain,
) -> (
	domain.Task_Chain,
	bool,
	domain.Domain_Error,
) {
	has_catalog := service.repo.catalog.append != nil
	if !has_catalog && service.card_source.gone == nil do return iface.taskchain_save_chain(service.repo, chain)
	before, found, err := iface.taskchain_get_chain(service.repo, chain.chain_id)
	if err.code != .None && err.code != .Not_Found do return {}, false, err
	saved, ok, serr := iface.taskchain_save_chain(service.repo, chain)
	if !ok do return saved, false, serr
	if !found do return saved, true, {}
	if has_catalog {
		if cerr := taskv2.catalog_chain_state(service.repo, service.clock, before, saved); cerr.code != .None do return saved, false, cerr
	}
	// Archive and restore change which cards exist, in this same transaction: a
	// failed removal returns an error here, so the verb rolls the archive back.
	if saved.status == .Archived && before.status != .Archived {
		if cerr := iface.card_source_gone(service.card_source, saved.owner_user_id, .Chain, string(saved.chain_id)); cerr.code != .None do return saved, false, cerr
	} else if before.status == .Archived && saved.status != .Archived {
		iface.card_source_restored(service.card_source, saved.owner_user_id, .Chain, string(saved.chain_id))
	}
	return saved, true, {}
}
