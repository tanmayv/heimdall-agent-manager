package card

import "core:encoding/json"
import "core:fmt"
import "core:strings"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"

// app.link.create: an agent asks for a secret link to an app (docs/app-links.md). Only a person who can be
// shown the URL may accept; an agent never gets one this way.

APP_LINK_CREATE_OP :: "app.link.create"

App_Link_Hook :: struct {
	ctx:    rawptr,
	create: proc(ctx: rawptr, auth: contracts.Auth_Context, ref: string, hours: int) -> (url: string, err: domain.Domain_Error),
}

@(private = "file")
app_link_op_args :: proc(op: json.Object) -> (ref: string, hours: int, ok: bool, reason: string) {
	ref = op_arg_string(op, "app_id")
	if ref == "" do return "", 0, false, op_field_missing("app_id")
	if len(ref) > 63 do return "", 0, false, "\"app_id\" must be an app's id or name"
	for c in transmute([]byte)ref do if !(c >= 'a' && c <= 'z') && !(c >= '0' && c <= '9') && c != '-' && c != '_' do return "", 0, false, "\"app_id\" must be an app's id or name"
	if op_has_arg(op, "expires_in_hours") {
		if hours, ok = op_arg_int(op, "expires_in_hours"); !ok || hours < 1 || hours > domain.APP_LINK_HOURS_MAX do return "", 0, false, "\"expires_in_hours\" must be 1 to 8784"
	}
	return ref, hours, true, ""
}

// app_link_op_label is the label such an operation must have: what the user reads is what happens.
app_link_op_label :: proc(ref: string, hours: int) -> string {
	lasts := "until revoked" if hours == 0 else fmt.tprintf("for %d hours", hours)
	return strings.concatenate({"Create a secret link, ", lasts, ": anyone who has it can open app ", ref}, context.temp_allocator)
}

@(private)
app_link_op_valid :: proc(op: json.Object) -> (bool, string) {
	ref, hours, ok, reason := app_link_op_args(op)
	if !ok do return false, reason
	if want := app_link_op_label(ref, hours); json_obj_string(op, "label") != want do return false, fmt.tprintf("\"label\" must be %q", want)
	return true, ""
}

// accept_app_link_card makes the link and marks the card accepted together, so one card is one link.
@(private)
accept_app_link_card :: proc(s: ^Card_Service, auth: contracts.Auth_Context, card: domain.Card, op: json.Object, decision: Card_Decision) -> (accepted: domain.Card, done: bool, err: domain.Domain_Error) {
	if auth.kind != .Session && auth.kind != .OIDC do return {}, false, domain.domain_error(.Forbidden, "only the owner can accept a secret link")
	if decision.app_link_url == nil || s.app_links.create == nil || s.uow_factory == nil do return {}, false, domain.domain_error(.Conflict, "accept this card in Ninjy, where its link can be shown")
	ref, hours, ok, reason := app_link_op_args(op)
	if !ok do return {}, false, domain.domain_error(.Validation_Failed, reason)
	uow, began, begin_err := iface.unit_of_work_begin(s.uow_factory)
	if !began do return {}, false, begin_err
	defer if !done && uow.ctx != nil do iface.unit_of_work_rollback(&uow)
	fresh, found, read_err := iface.card_get(s.cards, card.card_id)
	if !found do return {}, false, read_err if read_err.code != .None else domain.domain_error(.Not_Found, "card not found")
	// It may have been accepted or changed since it was read.
	if fresh.status != domain.CARD_STATUS_PENDING || fresh.operations_json != card.operations_json do return {}, false, domain.domain_error(.Conflict, "the card changed; reload it")
	url: string
	if url, err = s.app_links.create(s.app_links.ctx, auth, ref, hours); err.code != .None do return {}, false, err
	saved: bool
	if accepted, saved, err = mark_card_accepted(s, card); !saved do return {}, false, err
	if accepted.status != domain.CARD_STATUS_ACCEPTED do return {}, false, domain.domain_error(.Conflict, "the card changed; reload it")
	committed, commit_err := iface.unit_of_work_commit(&uow)
	uow.ctx = nil
	if !committed do return {}, false, commit_err
	decision.app_link_url^ = strings.clone(url)
	return accepted, true, {}
}
