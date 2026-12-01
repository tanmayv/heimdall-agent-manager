package card

import "core:testing"
import contracts "odin_test:contracts"
import domain "odin_test:hub/domain"
import iface "odin_test:hub/repository/iface"
import platform "odin_test:hub/platform"
import sqlite "odin_test:hub/repository/sqlite"

@(test)
test_app_link_card :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	conn, opened, _ := sqlite.open(":memory:")
	if !testing.expect(t, opened) do return
	defer sqlite.close(&conn)
	migrated, migrate_err := sqlite.run_migrations(&conn)
	if !testing.expect(t, migrated, migrate_err.message) do return
	impl: sqlite.Card_Repo_SQLite
	repo := sqlite.new_card_repository(&impl, &conn)
	repos := iface.Repositories{cards = repo}
	uow_impl: sqlite.SQLite_Unit_Of_Work_Factory
	uow := sqlite.new_unit_of_work_factory(&uow_impl, &conn, &repos)
	clock, ids := platform.real_clock(), platform.real_id_generator()
	svc := new_card_service(cards = &repo, projects = nil, uow_factory = &uow, clock = &clock, ids = &ids)
	Made :: struct {
		n, hours: int,
		ref:      string,
		who:      contracts.Auth_Kind,
		fail:     bool,
	}
	made: Made
	svc.app_links = {&made, proc(ctx: rawptr, auth: contracts.Auth_Context, ref: string, hours: int) -> (string, domain.Domain_Error) {
		m := (^Made)(ctx)
		if m.fail do return "", domain.domain_error(.Conflict, "no")
		m.n, m.ref, m.hours, m.who = m.n + 1, ref, hours, auth.kind
		return "https://x/__ninjy/link#applink_secret", {}
	}}

	LABEL :: "Create a secret link, for 24 hours: anyone who has it can open app photos"
	OP :: `{"op":"app.link.create","label":"` + LABEL + `","args":{"app_id":"photos","expires_in_hours":24}}`
	for bad in ([]string{
		`[{"op":"app.link.create","args":{"app_id":"photos"}}]`, // a label that says something else, or nothing
		`[{"op":"app.link.create","label":"Approve memory","args":{"app_id":"photos"}}]`,
		`[{"op":"app.link.create","label":"` + LABEL + `","args":{"app_id":"photos"}}]`,
		`[{"op":"app.link.create","label":"x","args":{}}]`, `[{"op":"app.link.create","label":"x","args":{"app_id":"a b"}}]`,
		`[{"op":"app.link.create","label":"x","args":{"app_id":"photos","expires_in_hours":0}}]`,
		`[` + OP + `,` + OP + `]`, `[` + OP + `,{"op":"memory.approve","memory_id":"m"}]`,
	}) {
		ok, reason := validate_card_operations(bad)
		testing.expectf(t, !ok && reason != "", "%s", bad)
	}
	ok, reason := validate_card_operations(`[` + OP + `]`)
	testing.expect(t, ok, reason)

	agent := contracts.Auth_Context{kind = .Instance_Token, user_id = "alice", agent_instance_id = "inst"}
	owner := contracts.Auth_Context{kind = .Session, user_id = "alice"}
	card, created, create_err := create_card(&svc, agent, {title = "Link", provider = "agent", operations_json = `[` + OP + `]`})
	testing.expect(t, created, create_err.message)
	// Not the agent itself, the Hub, another user, or where the URL could not be shown.
	url: string
	for who in ([]contracts.Auth_Context{agent, {kind = .Internal_User, user_id = "alice"}, {kind = .Session, user_id = "bob"}}) {
		_, accepted, _ := accept_card(&svc, who, card.card_id, {app_link_url = &url})
		testing.expect(t, !accepted)
	}
	_, accepted, err := accept_card(&svc, owner, card.card_id)
	testing.expect(t, !accepted && err.code == .Conflict)
	// A link that cannot be made leaves the card.
	made.fail = true
	_, accepted, _ = accept_card(&svc, owner, card.card_id, {app_link_url = &url})
	made.fail = false
	still, _, _ := get_card(&svc, owner, card.card_id)
	testing.expect(t, !accepted && made.n == 0 && url == "" && still.status == domain.CARD_STATUS_PENDING)

	done: domain.Card
	done, accepted, err = accept_card(&svc, owner, card.card_id, {app_link_url = &url})
	testing.expect(t, accepted && done.status == domain.CARD_STATUS_ACCEPTED, err.message)
	testing.expect_value(t, made, Made{1, 24, "photos", .Session, false})
	testing.expect_value(t, url, "https://x/__ninjy/link#applink_secret")
	// One card is one link, and it keeps no URL.
	_, accepted, _ = accept_card(&svc, owner, card.card_id, {app_link_url = &url})
	testing.expect(t, !accepted && made.n == 1 && done.operations_json == `[` + OP + `]`)
}
