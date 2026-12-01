package http

import "core:strings"
import "core:testing"
import sqlite "odin_test:hub/repository/sqlite"
import card_service "odin_test:hub/service/card"

@(test)
test_attention_changes_wire :: proc(t: ^testing.T) {
	f: MQ_HTTP_Fixture
	mq_http_open(t, &f, "attention_changes_wire")
	defer mq_http_base_close(f.base)
	card_impl: sqlite.Card_Repo_SQLite
	repo := sqlite.new_card_repository(&card_impl, &f.base.conn)
	attention_impl: sqlite.Attention_Repo_SQLite
	attention := sqlite.new_attention_repository(&attention_impl, &f.base.conn)
	svc := card_service.new_card_service(cards = &repo, projects = nil, taskchains = nil, content = &f.svc, clock = &f.base.clock, ids = &f.base.ids)
	card_service.init_attention(&svc, &attention)
	svc.card_changed.version = proc(_: rawptr, _: string) -> (string, u64) { return "e1", 7 }
	source := mq_http_source(t, &f)
	projected, perr := card_service.project_message_card(&svc, source.owner_user_id, source.sender_agent_instance_id)
	if !testing.expect(t, projected, perr.message) do return
	handlers := Card_Handlers{auth = &f.base.auth_svc, cards = &svc, clock = &f.base.clock}
	get :: proc(f: ^MQ_HTTP_Fixture, h: ^Card_Handlers, path, query: string, handler: proc(rawptr, Request) -> Response) -> Response {
		req := mq_http_req(f.base, path, "")
		req.method = "GET"
		req.query = query
		return handler(h, req)
	}
	id := strings.concatenate({"crd_msg_", source.sender_agent_instance_id}, context.temp_allocator)
	res := get(&f, &handlers, "/api/v1/attention/changes", strings.concatenate({"card_ids=", id, "%2Ccrd_gone&scopes=all~~%2Call~chain_none~"}, context.temp_allocator), attention_changes_handler)
	testing.expect_value(t, res.status, 200)
	for part in ([]string{`"order":[`, strings.concatenate({`"card_ids":["`, id, `"]}`}, context.temp_allocator), `"card_ids":[]}],"revision":`, `"epoch":"e1","version":7}`}) {
		testing.expectf(t, strings.contains(res.body, part), "%s in %s", part, res.body)
	}
	testing.expect(t, !strings.contains(res.body, "crd_gone"), "a card in no scope is not listed")
	for query in ([]string{"", "card_ids=a&scopes=all", "card_ids=a%22&scopes=all~~"}) {
		testing.expect(t, get(&f, &handlers, "/api/v1/attention/changes", query, attention_changes_handler).status >= 400, query)
	}
	list := get(&f, &handlers, "/api/v1/attention", "since=all&view=light", attention_handler)
	testing.expect(t, strings.contains(list.body, `"epoch":"e1","version":7,"items":`), "lists carry the version")
	testing.expect(t, get(&f, &handlers, "/api/v1/attention", "since=all&view=light&revision=x", attention_handler).status >= 400, "bad revision refused")
	// Unwired versions: the same response an older hub gives.
	svc.card_changed.version = nil
	testing.expect(t, !strings.contains(get(&f, &handlers, "/api/v1/attention/summary", "since=all", attention_summary_handler).body, "epoch"), "no version fields")
}
