package contracts

import "core:strings"
import "core:testing"

@(private = "file")
BODY_TEST_GIST := [1]string{"A small group gets access first."}

@(private = "file")
with_body :: proc(body: string) -> User_Ask {
	return {v = 1, headline = "Choose a rollout", gist = BODY_TEST_GIST[:], body = body}
}

@(private = "file")
body_why :: proc(body: string) -> string {
	_, why := user_ask_parse(user_ask_json(with_body(body)))
	return why
}

@(test)
test_user_ask_body_round_trips_and_is_optional :: proc(t: ^testing.T) {
	plain := with_body("")
	testing.expect(t, !strings.contains(user_ask_json(plain), "body"), "an ask without a body is stored as before")
	testing.expect_value(t, body_why(""), "")
	_, why := user_ask_parse(`{"v":1,"headline":"Choose","gist":["Ready"],"body":""}`)
	testing.expect(t, strings.contains(why, "body"), "an explicit empty body is refused")
	_, why = user_ask_parse(`{"v":1,"headline":"Choose","gist":["Ready"],"body":["x"]}`)
	testing.expect(t, strings.contains(why, "body"))
	_, why = user_ask_parse(`{"v":1,"headline":"Choose","body":"Text"}`)
	testing.expect(t, strings.contains(why, "gist"), "gist stays required")

	body := "## Rollout 🚀\n\n> \"Quoted\"\n\n| A | B |\n|---|---|\n| `x\\y` | [site](https://example.com) |\n\n```mermaid\nflowchart LR\n  A[\"Pilot {10%}\"] --> B\n```\n\n\t- done"
	ask, parse_why := user_ask_parse(user_ask_json(with_body(body)))
	testing.expect_value(t, parse_why, "")
	testing.expect_value(t, ask.body, body)
	ask, parse_why = user_ask_parse(user_ask_json(with_body("\r\n\nOne\r\nTwo\rThree\n\n")))
	testing.expect_value(t, parse_why, "")
	testing.expect_value(t, ask.body, "One\nTwo\nThree")
}

@(test)
test_user_ask_body_limits :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	text := strings.repeat("界", USER_ASK_BODY_MAX - 1) // one newline separates it from the diagram
	wrap :: "```mermaid\n" + "\n```"
	diagram := strings.concatenate({"```mermaid\n", strings.repeat("é", USER_ASK_BODY_DIAGRAM_MAX - len(wrap)), "\n```"})
	testing.expect_value(t, body_why(strings.concatenate({text, "!"})), "")
	testing.expect_value(t, body_why(diagram), "")
	testing.expect_value(t, body_why(strings.concatenate({text, "\n", diagram})), "")
	why := body_why(strings.concatenate({text, "!!"}))
	testing.expectf(t, strings.contains(why, "body text is 801 characters") && strings.contains(why, "800"), "%s", why)
	why = body_why(strings.concatenate({text, "!\n", diagram}))
	testing.expectf(t, strings.contains(why, "body text is 801"), "%s", why)
	long := strings.concatenate({"```mermaid\nx", diagram[len("```mermaid\n"):]})
	why = body_why(long)
	testing.expectf(t, strings.contains(why, "diagram is 1001 characters") && strings.contains(why, "1000"), "%s", why)
	// The fence line is part of the diagram: text after its name is not free.
	why = body_why(strings.concatenate({"```mermaid ", strings.repeat("x", 1000), "\nA\n```"}))
	testing.expectf(t, strings.contains(why, "diagram is"), "%s", why)
	// Other code is text.
	why = body_why(strings.concatenate({"```text\n", strings.repeat("x", 800), "\n```"}))
	testing.expectf(t, strings.contains(why, "body text is"), "%s", why)
}

@(test)
test_user_ask_body_allows_one_diagram :: proc(t: ^testing.T) {
	one :: "```mermaid\nA-->B\n```"
	for body in ([]string{
		one, "Text\n" + one + "\nMore", "~~~ Mermaid\nA\n~~~", "````mermaid\nA\n```\nB\n````", "   ```mermaid\nA\n   ```",
		"```text\nplain\n```\n" + one, "Mention mermaid in text and `mermaid` in code.", "```odin\nx := 1\n```", "~~gone~~",
	}) {
		why := body_why(body)
		testing.expectf(t, why == "", "%q refused: %s", body, why)
	}
	for c in ([]struct{body, why: string}{
		{one + "\n" + one, "more than one"},
		{one + "\n~~~MERMAID\nB\n~~~", "more than one"},
		{one + "\n```mermedai\nB\n```", "more than one"},
		{one + "\n```mermaid{init}\nB\n```", "more than one"},
		{one + "\n``` mermaid\nB\n```", "more than one"},
		{one + "\n- ```mermaid\n  B\n  ```", "more than one"},
		{"```mermaid\\nA\\n```\\n```mermaid\\nB\\n```", "more than one"}, // literal \n, as the renderer reads it
		{"> ```mermaid\n> A\n> ```", "outside lists"},
		{"1. ```mermaid\n   A\n   ```", "outside lists"},
		{"    ```mermaid\n    A\n    ```", "outside lists"},
		{"````text\n```mermaid\nA\n```\n````", "outside lists"},
		{"```mermaid\nA", "not closed"},
		{"````mermaid\nA\n```", "not closed"},
		{"~~~mermaid\nA\n```", "not closed"},
	}) {
		why := body_why(c.body)
		testing.expectf(t, strings.contains(why, c.why), "%q: %q", c.body, why)
	}
}

@(test)
test_user_ask_body_refuses_internal_text :: proc(t: ^testing.T) {
	for c in ([]struct{body, why: string}{
		{"See task_18ecc1e4ce6821a5.", "task_18ecc1e4ce6821a5"},
		{"[Plan](artifact://art_plan)", "art_plan"},
		{"Built at c9d6c229.", "c9d6c229"},
		{"```mermaid\nA-->inst_hidden\n```", "inst_hidden"},
		{"See agt\\_worker\\_one.", "agt_worker_one"},
		{"See chain_**blue**.", "chain_blue"},
		{"```mermaid\nA[task#95;blue]\n```", "task_blue"},
		{"c9d6​c229", "c9d6c229"},
		{"c9d6‎c229", "c9d6c229"},
		{"c9d6؜c229", "c9d6c229"},
		{"Built at _c9d6c229_.", "c9d6c229"},
		{"Built at __c9d6c229__.", "c9d6c229"},
		{"See _task_18ecc1e4ce6821a5_ now", "task_18ecc1e4ce6821a5"},
		{"See __inst_18ecc1e4ce6821a5__ now", "inst_18ecc1e4ce6821a5"},
		{"See ___agt_worker_one___", "agt_worker_one"},
		{"At _**c9d6c229**_", "c9d6c229"},
		{"At _c9d6_**c229**", "c9d6c229"},
		{"At post-_c9d6c229_", "c9d6c229"},
		{"c9d6[c229](https://example.com/a_(b))", "c9d6c229"},
		{"c9d6[_c229_](https://example.com)", "c9d6c229"},
		{"[c9d6](https://example.com)c229", "c9d6c229"},
		{"a‮b", "control character U+202E"},
		{"a⁦b", "control character U+2066"},
		{"a\u0085b", "control character"},
		{"vault:v2:synthetic", "sealed vault token"},
		{"va**ult:v2:synthetic**", "sealed vault token"},
		{"a\x1bb", "control character"},
		{"a b", "control character"},
	}) {
		why := body_why(c.body)
		testing.expectf(t, strings.contains(why, c.why), "%q: %q", c.body, why)
	}
	testing.expect(t, !strings.contains(body_why("vault:v2:synthetic"), "synthetic"), "a sealed token is never echoed")
}

@(test)
test_user_ask_body_accepts_ordinary_underscores_links_and_emoji :: proc(t: ^testing.T) {
	for body in ([]string{
		"Use _italics_, __bold__ and snake_case_names.", "See [the docs](https://example.com/a_b) for `max_size`.",
		"```mermaid\nflowchart LR\n  db12[cafe] --> n_1(feed)\n```", "Family 👨‍👩‍👧 ❤️ ok",
	}) {
		why := body_why(body)
		testing.expectf(t, why == "", "%q refused: %s", body, why)
	}
	// The same token rule guards the headline and gist.
	_, why := user_ask_parse(`{"v":1,"headline":"Choose","gist":["Built at _c9d6c229_."]}`)
	testing.expect(t, strings.contains(why, "c9d6c229"), why)
}
