package contracts

import "core:strings"
import "core:testing"

@(test)
test_user_ask_limits_and_references :: proc(t: ^testing.T) {
	ask := User_Ask{
		v = 1,
		headline = strings.repeat("é", 90, context.temp_allocator),
		gist = {strings.repeat("界", 120, context.temp_allocator), "Second line", "Third line"},
		options = {
			{"a", strings.repeat("é", 40, context.temp_allocator), strings.repeat("界", 80, context.temp_allocator)},
			{"b", "Second", ""}, {"c", "Third", ""}, {"d", "Fourth", ""},
		},
		recommended = "d",
		links = {{"Plan", "artifact://art_plan"}, {"Ticket", "task:task_work"}, {"Chat", "chat:conv_123"}},
		shots = {"art_first", "art_second", "art_third"},
	}
	got, why := user_ask_parse(user_ask_json(ask))
	if !testing.expect_value(t, why, "") do return
	testing.expect_value(t, got.headline, ask.headline)
	testing.expect_value(t, got.recommended, "d")
	testing.expect_value(t, got.links[0].ref, "artifact://art_plan")
	testing.expect_value(t, got.shots[2], "art_third")

	bad := ask
	bad.headline = strings.concatenate({ask.headline, "!"}, context.temp_allocator)
	testing.expect(t, strings.contains(user_ask_validate(bad), "90 characters"))
	bad = ask; bad.gist = {"A", "B", "C", "D"}
	testing.expect(t, strings.contains(user_ask_validate(bad), "1 to 3 lines"))
	bad = ask; bad.gist = {strings.repeat("界", 121, context.temp_allocator)}
	testing.expect(t, strings.contains(user_ask_validate(bad), "120 characters"))
	bad = ask; bad.options = {{"a", "A", ""}, {"b", "B", ""}, {"c", "C", ""}, {"d", "D", ""}, {"e", "E", ""}}
	testing.expect(t, strings.contains(user_ask_validate(bad), "at most 4"))
	bad = ask; bad.options = {{"a", strings.repeat("x", 41, context.temp_allocator), ""}}
	testing.expect(t, strings.contains(user_ask_validate(bad), "40 characters"))
	bad = ask; bad.options = {{"a", "A", strings.repeat("x", 81, context.temp_allocator)}}
	testing.expect(t, strings.contains(user_ask_validate(bad), "80 characters"))
	bad = ask; bad.recommended = "other"
	testing.expect(t, strings.contains(user_ask_validate(bad), "other"))
	bad = ask; bad.links = {{"A","task:a"}, {"B","task:b"}, {"C","task:c"}, {"D","task:d"}}
	testing.expect(t, strings.contains(user_ask_validate(bad), "at most 3"))
	bad = ask; bad.shots = {"art_a","art_b","art_c","art_d"}
	testing.expect(t, strings.contains(user_ask_validate(bad), "at most 3"))
	bad = ask; bad.links = {{"Unsafe", "https://example.com"}}
	testing.expect(t, strings.contains(user_ask_validate(bad), "invalid link ref"))
	bad = ask; bad.shots = {"task_blue"}
	testing.expect(t, strings.contains(user_ask_validate(bad), "invalid screenshot"))
}

@(test)
test_user_ask_rejects_internal_text :: proc(t: ^testing.T) {
	for c in ([?]struct{raw, token: string}{
		{`{"v":1,"headline":"Open (cmt_18ec906506bb63e0).","gist":["Ready"]}`, "cmt_18ec906506bb63e0"},
		{`{"v":1,"headline":"Choose","gist":["See c9d6c229."]}`, "c9d6c229"},
		{`{"v":1,"headline":"Choose","gist":["Ready"],"options":[{"id":"a","label":"Use agt_worker_tanmay"}]}`, "agt_worker_tanmay"},
		{`{"v":1,"headline":"Choose","gist":["Ready"],"options":[{"id":"a","label":"Continue","hint":"See inst_1."}]}`, "inst_1"},
		{`{"v":1,"headline":"Choose","gist":["Ready"],"links":[{"label":"art_result","ref":"task:work"}]}`, "art_result"},
	}) {
		_, why := user_ask_parse(c.raw)
		testing.expectf(t, strings.contains(why, c.token), "expected %s in %s", c.token, why)
	}
	for raw in ([?]string{
		`null`, `{"v":18446744073709551617,"headline":"Choose","gist":["Ready"]}`,
		`{"v":1,"headline":"Choose","gist":["Ready"]} {"bad":true}`,
		"{\"v\":1,\"headline\":\"Choose\",\"gist\":[\"Ready\"]}\x00bad",
		`{"v":1,"headline":"Choose","gist":["Ready"],"options":null}`,
		`{"v":1,"headline":"Choose","gist":["Ready"],"extra":true}`,
		`{"v":1,"headline":"Choose","gist":["Copied vault:v2:synthetic"]}`,
	}) {
		_, why := user_ask_parse(raw)
		testing.expectf(t, why != "", "accepted %q", raw)
	}
}

@(test)
test_user_ask_fallback_sanitizes_legacy_cards :: proc(t: ^testing.T) {
	ask := user_ask_fallback("Approve checkout cmt_18ec906506bb63e0", "The checkout is ready c9d6c229 in src/checkout.odin. Checks: odin test src/checkout.")
	testing.expect_value(t, ask.headline, "Approve checkout")
	testing.expect_value(t, ask.gist[0], "The checkout is ready in")
	testing.expect_value(t, user_ask_validate(ask), "")
	ask = user_ask_fallback("vault:v2:sealed-title", "git status --short")
	testing.expect_value(t, ask.headline, "Task needs attention")
	testing.expect_value(t, ask.gist[0], "Open the task for details.")
	ask = user_ask_fallback("Review scope", "Scope is set. Do not carry over the rest.")
	testing.expect_value(t, ask.gist[0], "Scope is set.")
	ask = user_ask_fallback("Review scope", "See `./bin/ham-ctl lease next` for details.")
	testing.expect_value(t, ask.gist[0], "See for details.")
}
