package iface

import domain "odin_test:hub/domain"

// Card_Source_Hook tells the card service that the source behind attention cards
// went away or came back. The services that own those sources (taskchain,
// content) call it INSIDE the unit of work that writes the source, so cards
// cannot outlive it and a rolled-back write keeps them. The card package imports
// those services, hence a hook rather than a call; app wiring injects it.
//
// gone returns an error when the cards could not be checked or removed: the
// caller must then roll its own write back. restored never fails the caller;
// reconciliation repairs a projection it missed.
Card_Source_Hook :: struct {
	ctx:      rawptr,
	gone:     proc(ctx: rawptr, owner_user_id: domain.User_ID, kind: Card_Source_Kind, id: string) -> domain.Domain_Error,
	restored: proc(ctx: rawptr, owner_user_id: domain.User_ID, kind: Card_Source_Kind, id: string),
}

Card_Source_Kind :: enum {
	Chain,  // archived / unarchived
	Memory, // archived (a memory's only delete path); never restored to pending
}

card_source_gone :: proc(h: Card_Source_Hook, owner: domain.User_ID, kind: Card_Source_Kind, id: string) -> domain.Domain_Error {
	if h.gone == nil do return {}
	return h.gone(h.ctx, owner, kind, id)
}

card_source_restored :: proc(h: Card_Source_Hook, owner: domain.User_ID, kind: Card_Source_Kind, id: string) {
	if h.restored != nil do h.restored(h.ctx, owner, kind, id)
}
